local Config = require("lazy.core.config")
local Fs = require("lazy.core.fs")
local Process = require("lazy.core.process")
local Semver = require("lazy.manage.semver")
local Util = require("lazy.core.util")

---@class LazyManageGit
local M = {}

local GIT_ENV = {
  GIT_TERMINAL_PROMPT = "0",
}

-- Safe git config overrides to prevent untrusted repositories or submodules
-- from executing arbitrary hooks, fsmonitor commands, or ext:: transports.
local GIT_SAFE_FLAGS = {
  "-c",
  "core.hooksPath=/dev/null",
  "-c",
  "core.fsmonitor=false",
  "-c",
  "protocol.ext.allow=never",
}

---@return string
function M.bin()
  local git = Process.find_git()
  if not git then
    error("`git` executable not found on PATH", 0)
  end
  return git
end

--- Validate a git repository URL against transport and option-injection risks.
---@param url any
---@return boolean ok
---@return string? err
function M.validate_url(url)
  if type(url) ~= "string" or url == "" then
    return false, "Missing git URL"
  end
  if url:sub(1, 1) == "-" then
    return false, "Unsafe git URL (must not start with '-'): " .. url
  end
  if url:match("^ext::") then
    return false, "Disallowed git transport `ext::`: " .. url
  end
  if url:match("^https://") or url:match("^ssh://") or url:match("^git@") or url:match("^file://") then
    return true, nil
  end
  if url:match("^http://") or url:match("^git://") then
    if Config.options.security and Config.options.security.allow_insecure_urls then
      return true, nil
    end
    return false, "Insecure git URL rejected (use https:// or ssh://, or set security.allow_insecure_urls = true): " .. url
  end
  return false, "Unsupported git URL scheme: " .. url
end

---@param sha any
---@return boolean
function M.is_full_sha(sha)
  if type(sha) ~= "string" then
    return false
  end
  return (#sha == 40 or #sha == 64) and sha:match("^[%da-f]+$") ~= nil
end

---@param args string[]
---@param opts? {cwd?: string, timeout?: number, env?: table}
---@return table? result
---@return string? err
function M.exec(args, opts)
  opts = opts or {}
  local argv = { M.bin() }
  for i = 1, #GIT_SAFE_FLAGS do
    argv[#argv + 1] = GIT_SAFE_FLAGS[i]
  end
  for i = 1, #args do
    argv[#argv + 1] = args[i]
  end
  local env = Util.tbl_deep_extend("force", GIT_ENV, opts.env or {})
  return Process.exec(argv, {
    cwd = opts.cwd,
    timeout = opts.timeout or Config.options.git.timeout or 120,
    env = env,
  })
end

--- Verify the cryptographic GPG/SSH signature on a commit or tag.
---@param dir string
---@param ref? string defaults to HEAD
---@param is_tag? boolean
---@return boolean ok
---@return string? detail
function M.verify_signature(dir, ref, is_tag)
  ref = ref or "HEAD"
  local cmd = is_tag and "verify-tag" or "verify-commit"
  local res, err = M.exec({ cmd, ref }, { cwd = dir, timeout = 15 })
  if not res or not res.ok then
    return false, err or (res and Util.trim(res.stderr ~= "" and res.stderr or res.stdout)) or (cmd .. " failed")
  end
  return true, Util.trim(res.stderr ~= "" and res.stderr or res.stdout)
end

---@return LazySemver? version
---@return string? raw
function M.version()
  local git = Process.find_git()
  if not git then
    return nil, nil
  end
  local res = Process.exec({ git, "--version" }, { timeout = 5, env = GIT_ENV })
  if not res or not res.ok then
    return nil, nil
  end
  local raw = Util.trim(res.stdout)
  local ver = raw:match("(%d+%.%d+%.?%d*)")
  return ver and Semver.version(ver) or nil, raw
end

---@param dir string
---@return boolean
function M.is_repo(dir)
  return Fs.exists(Util.join(dir, ".git"))
end

---@param dir string
---@return string?
function M.get_origin(dir)
  if not M.is_repo(dir) then
    return nil
  end
  local res = M.exec({ "remote", "get-url", "origin" }, { cwd = dir, timeout = 5 })
  if res and res.ok then
    local url = Util.trim(res.stdout)
    if url ~= "" then
      return url
    end
  end
  return nil
end

--- Ensure `origin` matches `plugin.url` (e.g. when switching from a local `file://` URL to GitHub).
---@param plugin table
---@return boolean changed
---@return string? err
function M.sync_origin(plugin)
  if not plugin.url or plugin.url == "" or not plugin.dir or not M.is_repo(plugin.dir) then
    return false, nil
  end
  local ok_url, uerr = M.validate_url(plugin.url)
  if not ok_url then
    return false, uerr
  end
  local current = M.get_origin(plugin.dir)
  if current == plugin.url then
    return false, nil
  end
  local args = current and { "remote", "set-url", "origin", plugin.url }
    or { "remote", "add", "origin", plugin.url }
  local res, err = M.exec(args, { cwd = plugin.dir, timeout = 5 })
  if not res or not res.ok then
    return false, err or (res and Util.trim(res.stderr)) or ("Failed to update git origin for " .. plugin.name)
  end
  return true, nil
end

---@param dir string
---@return {commit?: string, short_commit?: string, branch?: string, tag?: string, dirty: boolean, subject?: string, date?: string}?
function M.info(dir)
  if not M.is_repo(dir) then
    return nil
  end
  local info = { dirty = false }

  local head = M.exec({ "rev-parse", "HEAD" }, { cwd = dir, timeout = 5 })
  if head and head.ok then
    info.commit = Util.trim(head.stdout)
    info.short_commit = info.commit:sub(1, 7)
  end

  local branch = M.exec({ "symbolic-ref", "--short", "HEAD" }, { cwd = dir, timeout = 5 })
  if branch and branch.ok then
    local b = Util.trim(branch.stdout)
    if b ~= "" then
      info.branch = b
    end
  end

  local tag = M.exec({ "describe", "--tags", "--exact-match", "HEAD" }, { cwd = dir, timeout = 5 })
  if tag and tag.ok then
    local t = Util.trim(tag.stdout)
    if t ~= "" then
      info.tag = t
    end
  end

  local status = M.exec({ "status", "--porcelain", "--untracked-files=no" }, { cwd = dir, timeout = 5 })
  if status and status.ok then
    info.dirty = Util.trim(status.stdout) ~= ""
  end

  local meta = M.exec({ "log", "-1", "--format=%s%x1f%ci" }, { cwd = dir, timeout = 5 })
  if meta and meta.ok then
    local parts = Util.split(Util.trim(meta.stdout), "\31", true)
    info.subject = parts[1]
    info.date = parts[2]
  end

  return info
end

---@param dir string
---@return string?
function M.default_branch(dir)
  local sym = M.exec({ "symbolic-ref", "--short", "refs/remotes/origin/HEAD" }, { cwd = dir, timeout = 5 })
  if sym and sym.ok then
    local ref = Util.trim(sym.stdout)
    local branch = ref:gsub("^origin/", "")
    if branch ~= "" then
      return branch
    end
  end
  local head = M.exec({ "symbolic-ref", "--short", "HEAD" }, { cwd = dir, timeout = 5 })
  if head and head.ok then
    local b = Util.trim(head.stdout)
    if b ~= "" then
      return b
    end
  end
  for _, candidate in ipairs({ "main", "master" }) do
    local chk = M.exec({ "rev-parse", "--verify", "refs/remotes/origin/" .. candidate }, { cwd = dir, timeout = 5 })
    if chk and chk.ok then
      return candidate
    end
  end
  return "main"
end

---@param plugin table
---@return string
function M.get_branch(plugin)
  if type(plugin.branch) == "string" and plugin.branch ~= "" then
    return plugin.branch
  end
  if plugin.dir and M.is_repo(plugin.dir) then
    return M.default_branch(plugin.dir) or "main"
  end
  return "main"
end

---@param dir string
---@return string[]
function M.list_tags(dir)
  local res = M.exec({ "tag", "-l" }, { cwd = dir, timeout = 10 })
  if not res or not res.ok then
    return {}
  end
  local tags = {}
  for line in res.stdout:gmatch("[^\n]+") do
    local t = Util.trim(line)
    if t ~= "" then
      tags[#tags + 1] = t
    end
  end
  return tags
end

---@param dir string
---@param ref string
---@return string? commit
function M.rev_parse(dir, ref)
  local res = M.exec({ "rev-parse", "--verify", ref .. "^{commit}" }, { cwd = dir, timeout = 5 })
  if res and res.ok then
    local sha = Util.trim(res.stdout)
    if sha ~= "" then
      return sha
    end
  end
  return nil
end

--- Determine the desired git target for a plugin.
---@param plugin table
---@param opts? {commit?: string}
---@return {kind: "commit"|"tag"|"branch", ref: string, commit?: string, branch?: string, tag?: string}?
---@return string? err
function M.resolve_target(plugin, opts)
  local dir = plugin.dir
  if opts and opts.commit then
    local sha = M.rev_parse(dir, opts.commit)
    if not sha then
      return nil, "Locked commit not found in repo: " .. opts.commit
    end
    return { kind = "commit", ref = sha, commit = sha }, nil
  end

  if type(plugin.commit) == "string" and plugin.commit ~= "" then
    local sha = M.rev_parse(dir, plugin.commit)
    if not sha then
      return nil, "Specified commit not found: " .. plugin.commit
    end
    return { kind = "commit", ref = sha, commit = sha }, nil
  end

  if type(plugin.tag) == "string" and plugin.tag ~= "" then
    local sha = M.rev_parse(dir, "refs/tags/" .. plugin.tag) or M.rev_parse(dir, plugin.tag)
    if not sha then
      return nil, "Specified tag not found: " .. plugin.tag
    end
    return { kind = "tag", ref = plugin.tag, tag = plugin.tag, commit = sha }, nil
  end

  if plugin.version and plugin.version ~= false then
    local spec = plugin.version == true and "*" or tostring(plugin.version)
    local tags = M.list_tags(dir)
    local best = Semver.match_tags(spec, tags)
    if best then
      local sha = M.rev_parse(dir, "refs/tags/" .. best.tag)
      if sha then
        return { kind = "tag", ref = best.tag, tag = best.tag, commit = sha }, nil
      end
    end
    -- If version was explicitly set and no tags match, fall back to branch only for wildcard,
    -- otherwise report error.
    if spec ~= "*" then
      return nil, "No git tag matches version range `" .. spec .. "`"
    end
  end

  local branch = M.get_branch(plugin)
  local remote_sha = M.rev_parse(dir, "refs/remotes/origin/" .. branch)
  if remote_sha then
    return { kind = "branch", ref = "origin/" .. branch, branch = branch, commit = remote_sha }, nil
  end
  local local_sha = M.rev_parse(dir, "refs/heads/" .. branch) or M.rev_parse(dir, "HEAD")
  if local_sha then
    return { kind = "branch", ref = branch, branch = branch, commit = local_sha }, nil
  end
  return nil, "Could not resolve target branch `" .. branch .. "`"
end

--- Build git clone argv for a plugin (used both synchronously and by the parallel runner).
---@param plugin table
---@return string[]
function M.clone_argv(plugin)
  local argv = { M.bin() }
  for i = 1, #GIT_SAFE_FLAGS do
    argv[#argv + 1] = GIT_SAFE_FLAGS[i]
  end
  argv[#argv + 1] = "clone"
  if Config.options.git.filter ~= false then
    argv[#argv + 1] = "--filter=blob:none"
  end
  if plugin.submodules ~= false then
    argv[#argv + 1] = "--recurse-submodules"
  end
  if type(plugin.branch) == "string" and plugin.branch ~= "" then
    argv[#argv + 1] = "--branch"
    argv[#argv + 1] = plugin.branch
  end
  argv[#argv + 1] = "--"
  argv[#argv + 1] = plugin.url
  argv[#argv + 1] = plugin.dir
  return argv
end

--- Build git fetch argv for a plugin.
---@param plugin table
---@return string[]
function M.fetch_argv(plugin)
  local argv = { M.bin() }
  for i = 1, #GIT_SAFE_FLAGS do
    argv[#argv + 1] = GIT_SAFE_FLAGS[i]
  end
  argv[#argv + 1] = "fetch"
  argv[#argv + 1] = "--tags"
  argv[#argv + 1] = "--prune"
  if plugin.submodules ~= false then
    argv[#argv + 1] = "--recurse-submodules=on-demand"
  end
  argv[#argv + 1] = "origin"
  return argv
end

--- Checkout the resolved target for an already-cloned plugin.
---@param plugin table
---@param target {kind: string, ref: string, commit?: string, branch?: string, tag?: string}
---@param opts? {force?: boolean}
---@return boolean ok
---@return string? err
function M.checkout(plugin, target, opts)
  local dir = plugin.dir
  local info = M.info(dir)
  if info and info.dirty and not (opts and opts.force) then
    return false, "Working tree has uncommitted changes (skipping checkout)"
  end

  local res, err
  if target.kind == "branch" then
    local branch = target.branch or M.get_branch(plugin)
    -- Ensure local branch tracks origin/<branch> and fast-forwards/resets cleanly.
    res, err = M.exec({ "checkout", "-B", branch, target.ref }, { cwd = dir })
  else
    res, err = M.exec({ "checkout", "--detach", target.commit or target.ref }, { cwd = dir })
  end

  if not res or not res.ok then
    return false, err or (res and Util.trim(res.stderr)) or ("git checkout failed for " .. plugin.name)
  end

  if plugin.submodules ~= false and Fs.fast_file_exists(Util.join(dir, ".gitmodules")) then
    local sub = M.exec({ "submodule", "update", "--init", "--recursive" }, { cwd = dir })
    if not sub or not sub.ok then
      return false, (sub and Util.trim(sub.stderr)) or "git submodule update failed"
    end
  end

  return true, nil
end

--- Clone a single plugin synchronously (with `.cloning` guard file).
---@param plugin table
---@return boolean ok
---@return string? err
function M.clone(plugin)
  local ok_url, uerr = M.validate_url(plugin.url)
  if not ok_url then
    return false, uerr
  end
  local ok_dir, derr = Fs.mkdir_p(Util.dirname(plugin.dir))
  if not ok_dir then
    return false, derr
  end

  local marker = plugin.dir .. ".cloning"
  if Fs.exists(plugin.dir) then
    Fs.rm_rf(plugin.dir)
  end
  Fs.write_file(marker, tostring(os.time()) .. "\n")

  local res, err = Process.exec(M.clone_argv(plugin), {
    timeout = Config.options.git.timeout or 120,
    env = GIT_ENV,
  })
  if not res or not res.ok then
    Fs.rm_rf(plugin.dir)
    os.remove(marker)
    return false, err or (res and Util.trim(res.stderr)) or ("git clone failed for " .. plugin.name)
  end

  os.remove(marker)

  -- Checkout specific commit / tag / semver version if configured.
  if plugin.commit or plugin.tag or (plugin.version and plugin.version ~= false) then
    local target, terr = M.resolve_target(plugin)
    if not target then
      return false, terr
    end
    local cok, cerr = M.checkout(plugin, target, { force = true })
    if not cok then
      return false, cerr
    end
  end

  return true, nil
end

--- Fetch a single plugin synchronously.
---@param plugin table
---@return boolean ok
---@return string? err
function M.fetch(plugin)
  local res, err = Process.exec(M.fetch_argv(plugin), {
    cwd = plugin.dir,
    timeout = Config.options.git.timeout or 120,
    env = GIT_ENV,
  })
  if not res or not res.ok then
    return false, err or (res and Util.trim(res.stderr)) or ("git fetch failed for " .. plugin.name)
  end
  return true, nil
end

--- Return recent commit log entries for a repository.
---@param dir string
---@param extra_args? string[]
---@return {commit: string, short: string, date: string, author: string, subject: string}[]
function M.log(dir, extra_args)
  if not M.is_repo(dir) then
    return {}
  end
  local args = { "log", "--format=%H%x1f%h%x1f%ci%x1f%an%x1f%s" }
  local log_args = extra_args or Config.options.git.log or { "-8" }
  for _, a in ipairs(log_args) do
    args[#args + 1] = a
  end
  local res = M.exec(args, { cwd = dir, timeout = 10 })
  if not res or not res.ok then
    return {}
  end
  local entries = {}
  for line in res.stdout:gmatch("[^\n]+") do
    local parts = Util.split(line, "\31", true)
    if parts[1] and parts[1] ~= "" then
      entries[#entries + 1] = {
        commit = parts[1],
        short = parts[2] or parts[1]:sub(1, 7),
        date = parts[3] or "",
        author = parts[4] or "",
        subject = parts[5] or "",
      }
    end
  end
  return entries
end

--- Count commits between two refs (`from..to`).
---@param dir string
---@param from_ref string
---@param to_ref string
---@return integer
function M.count_between(dir, from_ref, to_ref)
  local res = M.exec({ "rev-list", "--count", from_ref .. ".." .. to_ref }, { cwd = dir, timeout = 5 })
  if res and res.ok then
    return tonumber(Util.trim(res.stdout)) or 0
  end
  return 0
end

return M
