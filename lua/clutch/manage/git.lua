local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Oplock = require("clutch.manage.oplock")
local Process = require("clutch.core.process")
local Semver = require("clutch.manage.semver")
local Util = require("clutch.core.util")

---@class ClutchManageGit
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
  -- Long operations run many git commands; keep the operation lock looking alive.
  Oplock.heartbeat()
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

---@return ClutchSemver? version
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

  local meta = M.exec({ "log", "-1", "--format=%H%x1f%s%x1f%ci%x1f%D" }, { cwd = dir, timeout = 5 })
  if meta and meta.ok then
    local parts = Util.split(Util.trim(meta.stdout), "\31", true)
    if parts[1] and parts[1] ~= "" then
      info.commit = parts[1]
      info.short_commit = parts[1]:sub(1, 7)
    end
    info.subject = parts[2]
    info.date = parts[3]
    local deco = parts[4] or ""
    local branch = deco:match("HEAD%s*%->%s*([^,]+)")
    if branch and branch ~= "" then
      info.branch = Util.trim(branch)
    end
    local tag = deco:match("tag:%s*([^,]+)")
    if tag and tag ~= "" then
      info.tag = Util.trim(tag)
    end
  end

  local status = M.exec({ "status", "--porcelain", "--untracked-files=no" }, { cwd = dir, timeout = 5 })
  if status and status.ok then
    info.dirty = Util.trim(status.stdout) ~= ""
  end

  return info
end

---@param s string?
---@return string?
local function sha_or_nil(s)
  s = s and Util.trim(s)
  if s and M.is_full_sha(s) then
    return s
  end
  return nil
end

--- The commit checked out in `dir`, read from `.git/HEAD` and the refs it points to. Unlike
--- `M.info`, this starts no process, so it is safe to call for every plugin at config load.
--- Returns nil when it can't tell (not a repo, unborn branch, a ref format it doesn't read).
---@param dir string
---@return string?
function M.head_commit(dir)
  if type(dir) ~= "string" or dir == "" then
    return nil
  end
  local gitdir = Util.join(dir, ".git")
  local head = Fs.read_file(Util.join(gitdir, "HEAD"))
  if not head then
    -- `.git` may be a file pointing elsewhere (worktrees, submodules).
    local link = Fs.read_file(gitdir)
    local target = link and link:match("^gitdir:%s*([^\r\n]+)")
    if not target then
      return nil
    end
    gitdir = target:sub(1, 1) == "/" and target or Util.join(dir, target)
    head = Fs.read_file(Util.join(gitdir, "HEAD"))
    if not head then
      return nil
    end
  end
  head = Util.trim(head)
  local direct = sha_or_nil(head)
  if direct then
    return direct
  end
  local ref = head:match("^ref:%s*(%S+)")
  if not ref or ref:find("..", 1, true) then
    return nil
  end
  -- Linked worktrees keep shared refs in the common directory.
  local common = Fs.read_file(Util.join(gitdir, "commondir"))
  common = common and Util.trim(common)
  local dirs = { gitdir }
  if common and common ~= "" then
    dirs[#dirs + 1] = common:sub(1, 1) == "/" and common or Util.join(gitdir, common)
  end
  for _, d in ipairs(dirs) do
    local loose = sha_or_nil(Fs.read_file(Util.join(d, ref)))
    if loose then
      return loose
    end
  end
  for _, d in ipairs(dirs) do
    local packed = Fs.read_file(Util.join(d, "packed-refs"))
    if packed then
      for line in packed:gmatch("[^\n]+") do
        local sha, name = line:match("^(%x+)%s+(%S+)$")
        if name == ref and M.is_full_sha(sha) then
          return sha
        end
      end
    end
  end
  return nil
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

--- Where `resolve_target` looks for remote branches and tags. The default is what `fetch`
--- updates (`origin`'s remote-tracking branches and the repo's tags); `M.CHECK_NS` is the
--- private namespace `check_fetch_argv` fetches into, so a check never touches either.
M.CHECK_NS = "refs/clutch/check/"

---@param dir string
---@param prefix string e.g. "refs/clutch/check/tags/"
---@return string[]
local function list_refs(dir, prefix)
  local res = M.exec({ "for-each-ref", "--format=%(refname)", prefix }, { cwd = dir, timeout = 10 })
  if not res or not res.ok then
    return {}
  end
  local out = {}
  for line in res.stdout:gmatch("[^\n]+") do
    local name = Util.trim(line)
    if name:sub(1, #prefix) == prefix then
      out[#out + 1] = name:sub(#prefix + 1)
    end
  end
  return out
end

--- Determine the desired git target for a plugin.
---
--- A `branch` set in the spec must exist on the remote: when it doesn't, this returns an error
--- rather than falling back to the checkout's HEAD (which reported a misspelled or deleted
--- branch as up to date). Only the inferred default branch falls back to local refs.
---@param plugin table
---@param opts? {commit?: string, ns?: string} `ns`: resolve against the refs `check_fetch_argv` fetched
---@return {kind: "commit"|"tag"|"branch", ref: string, commit?: string, branch?: string, tag?: string}?
---@return string? err
function M.resolve_target(plugin, opts)
  opts = opts or {}
  local dir = plugin.dir
  local ns = opts.ns
  local heads = ns and (ns .. "heads/") or "refs/remotes/origin/"
  local tag_prefix = ns and (ns .. "tags/") or "refs/tags/"
  if opts.commit then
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
    local sha = M.rev_parse(dir, tag_prefix .. plugin.tag) or (not ns and M.rev_parse(dir, plugin.tag)) or nil
    if not sha then
      return nil, "Specified tag not found: " .. plugin.tag
    end
    return { kind = "tag", ref = plugin.tag, tag = plugin.tag, commit = sha }, nil
  end

  if plugin.version and plugin.version ~= false then
    local spec = plugin.version == true and "*" or tostring(plugin.version)
    local tags = ns and list_refs(dir, tag_prefix) or M.list_tags(dir)
    local best = Semver.match_tags(spec, tags)
    if best then
      local sha = M.rev_parse(dir, tag_prefix .. best.tag)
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

  local explicit = type(plugin.branch) == "string" and plugin.branch ~= ""
  local branch = M.get_branch(plugin)
  local remote_sha = M.rev_parse(dir, heads .. branch)
  if remote_sha then
    return { kind = "branch", ref = ns and branch or ("origin/" .. branch), branch = branch, commit = remote_sha }, nil
  end
  if explicit then
    return nil, "Branch `" .. branch .. "` not found on the remote"
  end
  local local_sha = not ns and (M.rev_parse(dir, "refs/heads/" .. branch) or M.rev_parse(dir, "HEAD")) or nil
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

--- Clone the local repository `src` into `dst` without checking out files. Objects are
--- hardlinked where possible, so this is fast and needs little space.
---@param src string
---@param dst string
---@return boolean ok
---@return string? err
function M.clone_local(src, dst)
  local res, err = M.exec({ "clone", "--quiet", "--no-checkout", "--local", "--", src, dst })
  if not res or not res.ok then
    return false, err or (res and Util.trim(res.stderr)) or ("git clone of " .. src .. " failed")
  end
  return true, nil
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

--- git fetch argv for `check`: fetches `plugin.url` (which may differ from origin, e.g. after
--- the spec moved to a fork) into the private namespace `M.CHECK_NS`. Origin, its
--- remote-tracking branches, the repo's tags, and the git config are left alone.
---@param plugin table
---@return string[]
function M.check_fetch_argv(plugin)
  local argv = { M.bin() }
  for i = 1, #GIT_SAFE_FLAGS do
    argv[#argv + 1] = GIT_SAFE_FLAGS[i]
  end
  for _, a in ipairs({ "fetch", "--quiet", "--no-tags", "--prune", "--no-recurse-submodules", "--" }) do
    argv[#argv + 1] = a
  end
  argv[#argv + 1] = plugin.url
  argv[#argv + 1] = "+refs/heads/*:" .. M.CHECK_NS .. "heads/*"
  argv[#argv + 1] = "+refs/tags/*:" .. M.CHECK_NS .. "tags/*"
  return argv
end

--- Discard uncommitted changes to tracked files, staged or not, keeping HEAD. Untracked files
--- are left alone.
---@param dir string
---@return boolean ok
---@return string? err
function M.discard_changes(dir)
  local res, err = M.exec({ "reset", "--hard", "--quiet", "HEAD" }, { cwd = dir })
  if not res or not res.ok then
    return false, err or (res and Util.trim(res.stderr)) or ("git reset --hard failed in " .. dir)
  end
  return true, nil
end

--- Checkout the resolved target for an already-cloned plugin.
---
--- Uncommitted changes to tracked files stop the checkout unless `force` is set; then they are
--- discarded first (`discard_changes`). Untracked files are never removed or overwritten: one
--- in the way fails the checkout even with `force`. `fresh` is for a new clone with nothing to
--- lose (a staging directory) and skips the check.
---@param plugin table
---@param target {kind: string, ref: string, commit?: string, branch?: string, tag?: string}
---@param opts? {force?: boolean, fresh?: boolean}
---@return boolean ok
---@return string? err
function M.checkout(plugin, target, opts)
  opts = opts or {}
  local dir = plugin.dir
  if not opts.fresh then
    local info = M.info(dir)
    if info and info.dirty then
      if not opts.force then
        return false, "Working tree has uncommitted changes (skipping checkout)"
      end
      local ok, err = M.discard_changes(dir)
      if not ok then
        return false, err
      end
    end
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
