local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Oplock = require("clutch.manage.oplock")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Semver = require("clutch.manage.semver")
local Util = require("clutch.core.util")

---@class ClutchManageGit
local M = {}

--- What a checkout goes to (`M.resolve_target`, `M.checkout`).
---@class ClutchGitTarget
---@field kind "commit"|"tag"|"branch"
---@field ref string
---@field commit? string
---@field branch? string
---@field tag? string
---@field tag_oid? string Object found at the fetched tag, before peeling it to a commit
---@field source? ClutchGitSource Private refs to adopt after the checkout succeeds

---@class ClutchGitSource
---@field ns string
---@field extra string[] Additional refs to fetch into the private namespace
---@field tracking string[] Local refspecs for publishing tracking refs

local GIT_ENV = {
  GIT_TERMINAL_PROMPT = "0",
  -- `git status` holds `.git/index.lock` while it looks, only to save what it learned about the
  -- files. On Windows, Rex 1.1 leaves that lock behind when it ends a `git status` that ran out of
  -- time, and then every checkout fails. Commands that change the index lock it all the same.
  GIT_OPTIONAL_LOCKS = "0",
}

--- A hooks directory that can hold no hook: the null device. On Windows that is `NUL`, not
--- `/dev/null`: Git for Windows reads `/dev/null` as the directory `\dev\null` of the current
--- drive, which any user of the machine can create, and it ran a `post-checkout.exe` put there
--- (measured with Git 2.55.0.windows.3; docs/decisions.md 28).
---@return string
function M.no_hooks()
  return Platform.windows and "NUL" or "/dev/null"
end

--- Git config overrides for every command. The first three keep untrusted repositories and
--- submodules from running hooks, fsmonitor commands, or ext:: transports. The last has files
--- checked out byte for byte as committed, whatever the user's or the checkout's git config
--- says (Git for Windows' installer turns `core.autocrlf` on for every repository by default):
--- shell hooks are approved by the SHA-256 of their bytes, and a shell can't run a script whose
--- lines end in CRLF (docs/decisions.md 26).
---@return string[]
function M.safe_flags()
  return {
    "-c",
    "core.hooksPath=" .. M.no_hooks(),
    "-c",
    "core.fsmonitor=false",
    "-c",
    "protocol.ext.allow=never",
    "-c",
    "core.autocrlf=false",
  }
end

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
    return false,
      "Insecure git URL rejected (use https:// or ssh://, or set security.allow_insecure_urls = true): " .. url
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

--- With `wait = false` the command is started and a `ClutchProcessPending` comes back in place
--- of the result, as from `Process.exec`: use `M.begin`, which has the type.
---@param args string[]
---@param opts? {cwd?: string, timeout?: number, env?: table, max_stdout?: integer, wait?: boolean} max_stdout limits raw stdout and drops stderr
---@return table? result
---@return string? err
function M.exec(args, opts)
  opts = opts or {}
  local argv = { M.bin() }
  Util.list_extend(argv, M.safe_flags())
  for i = 1, #args do
    argv[#argv + 1] = args[i]
  end
  local env = Util.tbl_deep_extend("force", GIT_ENV, opts.env or {})
  -- Git commands change checkouts: stop here if this operation has lost the lock.
  Oplock.ensure()
  return Process.exec(argv, {
    cwd = opts.cwd,
    timeout = opts.timeout or Config.options.git.timeout or 120,
    env = env,
    max_stdout = opts.max_stdout,
    wait = opts.wait,
  })
end

--- Start a Git command the way `M.exec` runs it, without waiting for it: `wait()` on what comes
--- back gives what `M.exec` would have returned. It goes through `M.exec`, so the flags, the
--- lock check and whatever counts or stands in for Git commands are the same. Wait for every
--- command started this way.
---@param args string[]
---@param opts? {cwd?: string, timeout?: number, env?: table, max_stdout?: integer}
---@return ClutchProcessPending? pending
---@return string? err
function M.begin(args, opts)
  local later = { wait = false }
  for k, v in pairs(opts or {}) do
    if k ~= "wait" then
      later[k] = v
    end
  end
  return Process.pending(M.exec(args, later))
end

local function offline_env(literal)
  return {
    GIT_NO_LAZY_FETCH = "1",
    GIT_ALLOW_PROTOCOL = "",
    GIT_NO_REPLACE_OBJECTS = "1",
    GIT_LITERAL_PATHSPECS = literal and "1" or nil,
  }
end

---@param dir string
---@param literal? boolean
---@param max_stdout? integer
local function read_opts(dir, literal, max_stdout)
  return {
    cwd = dir,
    timeout = 5,
    max_stdout = max_stdout,
    env = offline_env(literal),
  }
end

--- Read exactly the local objects named by a lock or preview. A partial clone may
--- lack a blob. Don't ask a remote (possibly the old origin) or substitute another blob.
---@param dir string
---@param args string[]
---@param literal? boolean
---@param max_stdout? integer
function M.read_objects(dir, args, literal, max_stdout)
  return M.exec(args, read_opts(dir, literal, max_stdout))
end

--- `M.read_objects` without the wait (`M.begin`).
---@param dir string
---@param args string[]
---@param literal? boolean
---@param max_stdout? integer
---@return ClutchProcessPending? pending
---@return string? err
function M.begin_read(dir, args, literal, max_stdout)
  return M.begin(args, read_opts(dir, literal, max_stdout))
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

---@type string|false|nil the shell `M.shell` found on Windows (false: none)
local shell_found

--- The POSIX `sh` that runs a plugin's string `build` step, and the directory to put first on
--- `PATH` for it. `/bin/sh` everywhere but Windows. There it is the one Git for Windows ships:
--- `git var GIT_SHELL_PATH` names it (`<Git>\usr\bin\sh.exe`), and for a git that doesn't
--- answer, the usual places above `git.exe` are tried. Started directly, that shell finds no
--- `ls`, `cp` or `rm`: Git's installer puts only `<Git>\cmd` on `PATH`, and they sit in the
--- shell's own directory, the second result (measured with Git 2.55.0.windows.3).
---@return string? sh nil when Windows has no `sh`
---@return string? path_dir nil everywhere but Windows
function M.shell()
  if not Platform.windows then
    return "/bin/sh", nil
  end
  if shell_found == nil then
    shell_found = false
    local res = M.exec({ "var", "GIT_SHELL_PATH" }, { timeout = 15 })
    local named = res and res.ok and Util.trim(res.stdout) or ""
    if named ~= "" and Platform.kind(named) == "file" then
      shell_found = Platform.native(named)
    else
      -- `git.exe` is in `<Git>\cmd`, `<Git>\bin` or `<Git>\mingw64\bin`.
      local above = Platform.native(Process.find_git() or "")
      for _ = 1, 3 do
        above = above:match("^(.*)\\[^\\]+$") or ""
        for _, rel in ipairs({ "\\usr\\bin\\sh.exe", "\\bin\\sh.exe" }) do
          if not shell_found and above ~= "" and Platform.kind(above .. rel) == "file" then
            shell_found = above .. rel
          end
        end
      end
    end
  end
  if not shell_found then
    return nil, nil
  end
  return shell_found, (shell_found:match("^(.*)\\[^\\]+$"))
end

---@return ClutchSemver? version
---@return string? raw
function M.version()
  local git = Process.find_git()
  if not git then
    return nil, nil
  end
  -- With the safe flags like every other git command, though this one reads no repository.
  local argv = { git }
  Util.list_extend(argv, M.safe_flags())
  argv[#argv + 1] = "--version"
  local res = Process.exec(argv, { timeout = 5, env = GIT_ENV })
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
---@param configured? boolean Read the first fetch URL as stored, before Git's URL rewrites
---@return string?
function M.get_origin(dir, configured)
  if not M.is_repo(dir) then
    return nil
  end
  local args = configured and { "config", "--null", "--get-all", "remote.origin.url" }
    or { "remote", "get-url", "origin" }
  local res = M.exec(args, { cwd = dir, timeout = 5 })
  if res and res.ok and not res.truncated then
    if configured then
      return res.stdout:match("^([^%z]+)%z")
    end
    local url = Util.trim(res.stdout)
    if url ~= "" then
      return url
    end
  end
  return nil
end

--- A user's url.*.insteadOf may expand a configured URL in `remote get-url`.
---@param plugin table
---@return boolean
function M.origin_matches(plugin)
  local origin = M.get_origin(plugin.dir)
  return origin ~= nil and (origin == plugin.url or M.get_origin(plugin.dir, true) == plugin.url)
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
  local args = current and { "remote", "set-url", "origin", plugin.url } or { "remote", "add", "origin", plugin.url }
  local res, err = M.exec(args, { cwd = plugin.dir, timeout = 5 })
  if not res or not res.ok then
    return false, err or (res and Util.trim(res.stderr)) or ("Failed to update git origin for " .. plugin.name)
  end
  return true, nil
end

---@param dir string
---@return {commit?: string, short_commit?: string, branch?: string, tag?: string, dirty?: boolean, subject?: string, date?: string}? `dirty` is nil when `git status` failed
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
  else
    -- Unknown, not clean: callers that must fail closed check for nil.
    info.dirty = nil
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
    gitdir = Platform.is_abs(target) and target or Util.join(dir, target)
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
    dirs[#dirs + 1] = Platform.is_abs(common) and common or Util.join(gitdir, common)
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

-- With a tag named origin/main, symbolic-ref --short can return
-- remotes/origin/main, which could itself be a different branch.
local function origin_branch(dir)
  local sym = M.read_objects(dir, { "symbolic-ref", "refs/remotes/origin/HEAD" })
  if sym and sym.ok then
    return Util.trim(sym.stdout):match("^refs/remotes/origin/(.+)$")
  end
end

---@param dir string
---@return string?
function M.default_branch(dir)
  local branch = origin_branch(dir)
  if branch then
    return branch
  end
  local head = M.read_objects(dir, { "symbolic-ref", "HEAD" })
  local local_branch = head and head.ok and Util.trim(head.stdout):match("^refs/heads/(.+)$")
  if local_branch then
    return local_branch
  end
  for _, candidate in ipairs({ "main", "master" }) do
    local chk = M.read_objects(dir, { "show-ref", "--verify", "--hash", "refs/remotes/origin/" .. candidate })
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

--- Resolve HEAD for management work and explicit revision checks. Ordinary startup uses `head_commit`.
--- The Git fallback is local and bounded, including in a partial clone.
---@param dir string
---@return string?
function M.current_commit(dir)
  if type(dir) ~= "string" or dir == "" then
    return nil
  end
  local head = M.head_commit(dir)
  if head then
    return head
  end
  -- Never discover an enclosing repository when this plugin has no usable .git.
  -- An explicit gitdir also accepts the gitdir: file of a linked worktree.
  -- `show-ref` reads HEAD and nothing else. `rev-parse` goes on to a tag or a branch named HEAD
  -- when the branch HEAD names has no commit.
  local res = M.read_objects(dir, { "--git-dir=.git", "show-ref", "--verify", "--hash", "HEAD" }, nil, 128)
  if res and res.ok and not res.truncated then
    return sha_or_nil(Util.trim(res.stdout))
  end
  return nil
end

--- Check and Update resolve from this fetch's own refs. Local tracking
--- branches can be remapped and tags can outlive their source.
M.CHECK_ROOT = "refs/clutch/check/"

--- A name no other run uses: `<time>-<token>`, with the token from `os.tmpname`, which is unique
--- across processes even when `math.random` isn't seeded.
---@return string
local function unique_token()
  local token
  local ok, name = pcall(os.tmpname)
  if ok and type(name) == "string" then
    os.remove(name)
    token = (name:match("[^/\\]+$") or ""):gsub("[^%w]", "")
  end
  if not token or token == "" then
    token = tostring(math.random(100000000, 999999999))
  end
  return ("%d-%s"):format(os.time(), token)
end

--- A private namespace for Check or Update: `refs/clutch/check/<time>-<token>/` (see `unique_token`).
---@return string
function M.check_ns()
  return M.CHECK_ROOT .. unique_token() .. "/"
end

local fetch_version

local function git_at_least(version)
  if not fetch_version then
    fetch_version = M.version() or Semver.version("0.0.0")
  end
  return fetch_version >= Semver.version(version)
end

--- `--no-write-fetch-head` (git 2.29) when git has it, so a fetch leaves FETCH_HEAD alone.
---@return string[]
local function fetch_head_flags()
  return git_at_least("2.29.0") and { "--no-write-fetch-head" } or {}
end

---@param dir string
---@param prefix string e.g. "refs/clutch/check/tags/"
---@return string[]?
local function list_refs(dir, prefix)
  local res = M.read_objects(dir, { "for-each-ref", "--format=%(refname)", prefix })
  if not res or not res.ok or res.truncated then
    return nil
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

-- Target resolution against private refs is offline from the first lookup.
-- In a partial clone even rev-parse can ask a previous origin for a missing object.
local function local_commit(dir, ref)
  if ref:sub(1, 1) == "-" then
    return nil
  end
  local res = M.read_objects(dir, { "rev-parse", "--verify", ref .. "^{commit}" }, false, 80)
  if res and res.ok and not res.truncated then
    return sha_or_nil(res.stdout)
  end
end

-- Verify the exact ref before peeling an annotated tag. Passing an absent
-- name to rev-parse alone can find a similarly named local ref.
local function ref_commit(dir, ref, ns)
  if not ns then
    return M.rev_parse(dir, ref)
  end
  local res = M.read_objects(dir, { "show-ref", "--verify", "--hash", ref }, false, 80)
  local oid = res and res.ok and not res.truncated and sha_or_nil(res.stdout)
  if oid then
    return local_commit(dir, oid), oid
  end
end

-- rev-parse <prefix> prefers a tag over an abbreviated object ID.
-- Enumerate objects only, before checking reachability. Even two SHA-1
-- lines exceed the limit, while one SHA-256 line fits.
local function commit_by_id(dir, prefix, allow_fetch)
  if not prefix:match("^%x+$") then
    return nil, "Expected a hexadecimal commit ID. Use branch or tag for a named ref"
  end
  if #prefix < 4 or #prefix > 64 then
    return nil, "A commit ID needs at least four hexadecimal digits and cannot exceed a full SHA"
  end
  prefix = prefix:lower()
  -- A fresh partial clone can ask its own origin for a full commit ID
  -- outside the advertised branches and tags. Accept only that exact ID.
  if allow_fetch and M.is_full_sha(prefix) and M.rev_parse(dir, prefix) == prefix then
    return prefix
  end
  local res = M.read_objects(dir, { "rev-parse", "--disambiguate=" .. prefix }, false, 80)
  if not res or not res.ok then
    return nil
  end
  if res.truncated or Util.trim(res.stdout):find("\n", 1, true) then
    return nil, "The commit prefix is ambiguous. Use a longer commit ID"
  end
  local oid = sha_or_nil(res.stdout)
  if oid and oid:sub(1, #prefix) == prefix and local_commit(dir, oid) == oid then
    return oid
  end
end

-- A commit may already be cached. Require a fetched branch or tag whose
-- history contains that commit, including when the spec uses a short SHA.
local function source_commit(dir, ref, ns)
  local sha, err = commit_by_id(dir, ref, not ns)
  if not sha or not ns then
    return sha, err
  end
  local res = M.read_objects(dir, {
    "for-each-ref",
    "--contains=" .. sha,
    "--count=1",
    "--format=%(objectname)",
    ns .. "heads/",
    ns .. "tags/",
  }, false, 80)
  if res and res.ok and not res.truncated and sha_or_nil(res.stdout) then
    return sha
  end
end

--- Determine the desired git target for a plugin.
---
--- A `branch` set in the spec must exist on the remote: when it doesn't, this returns an error
--- rather than falling back to the checkout's HEAD (which reported a misspelled or deleted
--- branch as up to date). Only Install can fall back to local refs for an inferred branch.
--- Update passes the branch name it inferred before refreshing the tracking refs.
---@param plugin table
---@param opts? {commit?: string, ns?: string, branch?: string} `ns`: resolve only against this fetch's private refs
---@return ClutchGitTarget?
---@return string? err
function M.resolve_target(plugin, opts)
  opts = opts or {}
  local dir = plugin.dir
  local ns = opts.ns
  local heads = ns and (ns .. "heads/") or "refs/remotes/origin/"
  local tag_prefix = ns and (ns .. "tags/") or "refs/tags/"
  local commit = opts.commit or plugin.commit
  if type(commit) == "string" then
    local sha, err = source_commit(dir, commit, ns)
    if not sha then
      if err then
        return nil, err
      end
      if ns then
        return nil, "Could not verify the specified commit against the fetched branches or tags"
      end
      return nil, (opts.commit and "Locked commit not found in repo: " or "Specified commit not found: ") .. commit
    end
    return { kind = "commit", ref = sha, commit = sha }, nil
  end

  if type(plugin.tag) == "string" and plugin.tag ~= "" then
    local sha, oid = ref_commit(dir, tag_prefix .. plugin.tag, ns)
    if not ns and not sha then
      sha = M.rev_parse(dir, plugin.tag)
    end
    if not sha then
      return nil, "Specified tag not found: " .. plugin.tag
    end
    return { kind = "tag", ref = plugin.tag, tag = plugin.tag, tag_oid = oid, commit = sha }, nil
  end

  if plugin.version and plugin.version ~= false then
    local spec = plugin.version == true and "*" or tostring(plugin.version)
    local tags
    if ns then
      tags = list_refs(dir, tag_prefix)
      if not tags then
        return nil, "Could not list the fetched tags"
      end
    else
      tags = M.list_tags(dir)
    end
    local best = Semver.match_tags(spec, tags)
    if best then
      local sha, oid = ref_commit(dir, tag_prefix .. best.tag, ns)
      if sha then
        return { kind = "tag", ref = best.tag, tag = best.tag, tag_oid = oid, commit = sha }, nil
      end
      if ns then
        return nil, "Could not resolve release tag: " .. best.tag
      end
    end
    -- If version was explicitly set and no tags match, fall back to branch only for wildcard,
    -- otherwise report error.
    if spec ~= "*" then
      return nil, "No git tag matches version range `" .. spec .. "`"
    end
  end

  local explicit = type(plugin.branch) == "string" and plugin.branch ~= ""
  local branch = opts.branch or M.get_branch(plugin)
  local remote_sha = ref_commit(dir, heads .. branch, ns)
  if remote_sha then
    return { kind = "branch", ref = ns and branch or ("origin/" .. branch), branch = branch, commit = remote_sha }, nil
  end
  if explicit then
    return nil, "Branch `" .. branch .. "` not found on the remote"
  end
  local local_sha = not ns and (M.rev_parse(dir, "refs/heads/" .. branch) or M.current_commit(dir)) or nil
  if local_sha then
    return { kind = "branch", ref = branch, branch = branch, commit = local_sha }, nil
  end
  return nil, "Could not resolve target branch `" .. branch .. "`"
end

--- Build git clone argv for a plugin (used both synchronously and by the parallel runner).
---@param plugin table
---@param unpopulated? boolean fetch the trees for review without running a checkout
---@return string[]
function M.clone_argv(plugin, unpopulated)
  local argv = { M.bin() }
  Util.list_extend(argv, M.safe_flags())
  argv[#argv + 1] = "clone"
  if unpopulated then
    Util.list_extend(argv, { "--no-checkout", "--no-recurse-submodules" })
  elseif Config.options.git.filter ~= false then
    argv[#argv + 1] = "--filter=blob:none"
  end
  if not unpopulated and plugin.submodules ~= false then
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
  local args = { "clone", "--quiet", "--no-checkout", "--local" }
  -- Staging copies the live config, including extensions.refStorage. Match
  -- its refs even when Git's default for new clones has changed. Older Git
  -- only has files and doesn't accept --ref-format.
  local version = M.version()
  if not version then
    return false, "Could not determine the Git version before staging clutch.rex"
  end
  if version >= Semver.version("2.44.0") then
    local res, reason = M.read_objects(src, { "rev-parse", "--show-ref-format" }, nil, 32)
    local format = res and res.ok and not res.truncated and Util.trim(res.stdout or "")
    if format ~= "files" and format ~= "reftable" then
      local message = "Could not determine the Git ref format before staging clutch.rex"
      return false, reason and (message .. " (" .. reason .. ")") or message
    end
    args[#args + 1] = "--ref-format=" .. format
  end
  Util.list_extend(args, { "--", src, dst })
  local res, err = M.exec(args)
  if not res or not res.ok then
    return false, err or (res and Util.trim(res.stderr)) or ("git clone of " .. src .. " failed")
  end
  -- The staging clone's origin is the live checkout. Its HEAD might be
  -- on a different branch from the one Check inferred from origin/HEAD.
  local branch = origin_branch(src)
  if branch then
    res, err = M.exec({ "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/" .. branch }, { cwd = dst })
    if not res or not res.ok then
      return false, err or (res and Util.trim(res.stderr)) or "Could not preserve origin/HEAD"
    end
  end
  return true, nil
end

local function fetch_refs(argv, ns)
  Util.list_extend(argv, { "+refs/heads/*:" .. ns .. "heads/*", "+refs/tags/*:" .. ns .. "tags/*" })
end

local function fetch_mappings(dir)
  local res, err = M.exec({ "config", "--null", "--get-all", "remote.origin.fetch" }, { cwd = dir, timeout = 5 })
  if not res or res.truncated or (not res.ok and res.code ~= 1) then
    return nil, err or "Could not read remote.origin.fetch"
  end
  return res.ok and res.stdout or ""
end

-- A refspec has at most one '*'. Return the text it matched, or the
-- empty string for an exact match. Ref names can contain Lua metacharacters.
local function ref_capture(pattern, ref)
  local star = pattern:find("*", 1, true)
  if not star then
    return pattern == ref and "" or nil
  end
  local last = #ref - (#pattern - star)
  if
    last >= star - 1
    and ref:sub(1, star - 1) == pattern:sub(1, star - 1)
    and ref:sub(last + 1) == pattern:sub(star + 1)
  then
    return ref:sub(star, last)
  end
end

local function mapped_ref(from, to, ref)
  local capture = ref_capture(from, ref)
  if capture then
    return (to:gsub("%*", function()
      return capture
    end))
  end
end

local DEFAULT_MAPPING = "+refs/heads/*:refs/remotes/origin/*"
local TRACKING_MAPPING = "^(%+?)([^:]+):(refs/remotes/[^:]+)$"
local MAX_REFSPEC_BYTES = 8192

-- Git can resolve "release" to a tag and "release/next" to a branch.
-- Give each exact shorthand its own ref, reused for duplicate mappings.
-- Keep wildcard captures and fully qualified sources in a separate tree.
local function stage_source(ns, from, shorthand, index)
  if from:match("^refs/") or from:find("*", 1, true) then
    return ns .. "mapped/" .. from
  end
  shorthand[from] = shorthand[from] or (ns .. "short/" .. index)
  return shorthand[from]
end

-- The heads and tags snapshot cannot tell whether a shorthand resolved in
-- another namespace. Let Git compare the actual sources of overlapping
-- mappings in the same fetch. Two different refs at the same commit still
-- conflict. These extra destinations are private and never replayed.
local function check_shorthand(plan, shorthand)
  local seen = {}
  local function mirror(from, to)
    plan.verify_prefix = plan.ns .. "verify/"
    local spec = "+" .. from .. ":" .. plan.verify_prefix .. to
    if not seen[spec] then
      seen[spec] = true
      plan.fetch[#plan.fetch + 1] = spec
    end
  end
  for _, m in ipairs(plan.mappings) do
    if shorthand[m.from] then
      for _, other in ipairs(plan.mappings) do
        local from = mapped_ref(other.to, other.from, m.to)
        if from and from ~= m.from then
          mirror(m.from, m.to)
          mirror(other.from, other.to)
          m.peers = m.peers or {}
          if not shorthand[other.from] then
            m.peers[#m.peers + 1] = mapped_ref(other.to, other.staged, m.to)
          end
        end
      end
      if m.to == "refs/tags/" .. m.from then
        mirror(m.from, m.to)
        mirror("refs/tags/*", "refs/tags/*")
      end
    end
  end
end

--- Stage ordinary fetch sources away from both their public destinations
--- and the heads and tags used for target resolution.
function M.ordinary_refspecs(dir, ns)
  local mappings, err = fetch_mappings(dir)
  if not mappings then
    return nil, err
  end
  -- The old ordinary fetch supplied explicit refspecs only for bounded,
  -- fully qualified tracking mappings. Git ignores pruneTags in that form.
  local configured_fetch = #mappings > MAX_REFSPEC_BYTES
  for spec in mappings:gmatch("[^%z]+") do
    if not spec:match("^%+?refs/") or not spec:match(TRACKING_MAPPING) then
      configured_fetch = true
    end
  end
  local prune_tags = M.read_objects(dir, { "config", "--bool", "--get", "remote.origin.pruneTags" })
  if prune_tags and prune_tags.code == 1 then
    prune_tags = M.read_objects(dir, { "config", "--bool", "--get", "fetch.pruneTags" })
  end
  if not prune_tags or prune_tags.truncated or (not prune_tags.ok and prune_tags.code ~= 1) then
    return nil, "Could not read tag pruning configuration"
  end
  if configured_fetch and Util.trim(prune_tags.stdout) == "true" then
    mappings = mappings .. "refs/tags/*:refs/tags/*\0"
  end
  if #mappings > MAX_REFSPEC_BYTES then
    return nil, "The remote.origin.fetch mappings are too long to update safely"
  end
  local plan = { ns = ns, fetch = {}, mappings = {}, exclusions = {}, extra = {}, exact = {} }
  local shorthand = {}
  for spec in mappings:gmatch("[^%z]+") do
    if spec:sub(1, 1) == "^" then
      plan.exclusions[#plan.exclusions + 1] = spec:sub(2)
      plan.fetch[#plan.fetch + 1] = spec
    else
      local force, from, to = spec:match("^(%+?)([^:]*):(.+)$")
      if not from then
        -- Spell out the empty destination. A bare "tag" on the command
        -- line makes Git import the next argument directly into refs/tags.
        plan.fetch[#plan.fetch + 1] = spec:sub(-1) == ":" and spec or (spec .. ":")
      else
        -- Git fetch treats both :dst and +:dst as mappings from the
        -- remote HEAD. Stage them like every other public destination.
        if from == "" then
          from = "HEAD"
        end
        if not to:match("^refs/") then
          if to:find("*", 1, true) then
            return nil, "Use a fully qualified wildcard destination in remote.origin.fetch before updating"
          end
          if to:match("^heads/") or to:match("^tags/") or to:match("^remotes/") then
            to = "refs/" .. to
          else
            to = "refs/heads/" .. to
          end
        end
        local staged = stage_source(ns, from, shorthand, #plan.mappings + 1)
        plan.fetch[#plan.fetch + 1] = "+" .. from .. ":" .. staged
        plan.mappings[#plan.mappings + 1] = { from = from, to = to, staged = staged, force = force }
      end
    end
  end
  for _, mapping in ipairs(plan.mappings) do
    if
      not mapping.from:find("*", 1, true)
      and not mapping.from:match("^refs/heads/")
      and not mapping.from:match("^refs/tags/")
      and not plan.exact[mapping.from]
    then
      for _, pattern in ipairs(plan.exclusions) do
        if ref_capture(pattern, mapping.from) then
          local staged = ns .. "excluded/" .. (#plan.extra + 1)
          plan.extra[#plan.extra + 1] = "+" .. mapping.from .. ":" .. staged
          plan.exact[mapping.from] = staged
          break
        end
      end
    end
  end
  check_shorthand(plan, shorthand)
  fetch_refs(plan.fetch, ns)
  if #table.concat(plan.fetch, " ") > MAX_REFSPEC_BYTES or #table.concat(plan.extra, " ") > MAX_REFSPEC_BYTES then
    return nil, "The staged fetch mappings are too long to update safely"
  end
  return plan
end

---@param res table?
---@param err string?
---@param what string
---@return string
local function exec_error(res, err, what)
  if err then
    return err
  end
  if res then
    local msg = Util.trim(res.stderr ~= "" and res.stderr or res.stdout)
    if msg ~= "" then
      return msg
    end
  end
  return what .. " failed"
end

--- Whether Git works in the checkout in `dir`, or why not. Git for Windows clones to a share and
--- then refuses the clone, since it isn't on a local drive. The path that it says to add to
--- `safe.directory` may be a staging directory's, so name all of the plugin root's. This doesn't
--- ask for HEAD: a clone has none when the remote's HEAD names a branch that is gone.
---@param dir string
---@return boolean ok
---@return string? err
function M.readable(dir)
  local res, err = M.exec({ "rev-parse", "--git-dir" }, { cwd = dir, timeout = 30 })
  if res and res.ok then
    return true, nil
  end
  local why = exec_error(res, err, "git rev-parse")
  if why:find("safe.directory", 1, true) then
    why = why:match("^[^\r\n]+")
    -- Git compares the setting with the directory's real name, which it gives here. `dir` may be in
    -- other letter case, or have a short name in it (`PROGRA~1`).
    local real = why:match("'(.+/[^/']+)'")
    if not real or Platform.fold(Util.basename(real)) ~= Platform.fold(Util.basename(dir)) then
      real = dir
    end
    why = ("%s. Add %s/* to safe.directory in your global Git config"):format(why, Util.dirname(real))
  end
  return false, why
end

--- A source change must wait for checkout before publishing tracking refs.
--- Stage mapped sources separately from the heads and tags used for selection.
--- Apply exclusions only on the local fetch, so even an excluded branch can
--- still supply the target. Use the same mappings for preflight and adoption.
---@param dir string
---@param ns string
---@return ClutchGitSource?
---@return string? err
function M.source_refspecs(dir, ns)
  local mappings, err = fetch_mappings(dir)
  if not mappings then
    return nil, err
  end
  -- "remote add" will install the default alongside any global mappings.
  -- An existing origin may deliberately have none. Confirm local absence
  -- before broadening the prune if get-url didn't give us an answer.
  if not ("\0" .. mappings):find("\0" .. DEFAULT_MAPPING .. "\0", 1, true) and not M.get_origin(dir) then
    local config, cerr = M.exec({ "config", "--local", "--includes", "--get-regexp", "^remote\\.origin\\." }, {
      cwd = dir,
      timeout = 5,
    })
    if not config or config.code ~= 1 then
      -- `git config` doesn't say why it finds no repository.
      local ok, why = M.readable(dir)
      return nil,
        "Could not tell whether the checkout has an origin: " .. (ok and exec_error(config, cerr, "git config") or why)
    end
    mappings = mappings .. DEFAULT_MAPPING .. "\0"
  end
  -- Reuse the fetched heads for a normal clone. Keep custom mappings in
  -- their own subtree so none of them can supply a branch or tag for
  -- target resolution, even on a case-insensitive filesystem.
  if mappings == DEFAULT_MAPPING .. "\0" then
    return { ns = ns, extra = {}, tracking = { "+" .. ns .. "heads/*:refs/remotes/origin/*" } }
  end
  local exclusions = ("\0" .. mappings):find("\0^", 1, true)
  local extra, tracking, shorthand = {}, {}, {}
  -- Leave other namespaces alone. In particular, never let a tag
  -- mapping force or prune tags during source adoption.
  for spec in mappings:gmatch("[^%z]+") do
    local force, name, dest = spec:match(TRACKING_MAPPING)
    local exclude = spec:match("^%^([^:]+)$")
    if exclude then
      tracking[#tracking + 1] = "^" .. ns .. "mapped/" .. exclude
    elseif name then
      -- Git applies exclusions to the expanded name. Staging "main"
      -- under that spelling would bypass an exclusion of refs/heads/main.
      if exclusions and not name:match("^refs/") then
        return nil, "Use fully qualified source refs with exclusions in remote.origin.fetch before changing sources"
      end
      local staged = stage_source(ns, name, shorthand, #extra + 1)
      extra[#extra + 1] = "+" .. name .. ":" .. staged
      tracking[#tracking + 1] = force .. staged .. ":" .. dest
    elseif spec:find(":.") and not spec:match("^[^:]+:refs/[^/*:]+/") then
      return nil, "Use a fully qualified destination in remote.origin.fetch before changing sources"
    end
  end
  if #table.concat(tracking, " ") > MAX_REFSPEC_BYTES or #table.concat(extra, " ") > MAX_REFSPEC_BYTES then
    return nil, "The remote.origin.fetch mappings are too long to change sources safely"
  end
  return { ns = ns, extra = extra, tracking = tracking }
end

--- Build git fetch argv for a plugin. Update also records the source's
--- refs, without pruning tags the user kept locally.
---@param plugin table
---@param refspecs? string[]
---@param private? boolean Stage refs without automatic public imports
---@return string[]
function M.fetch_argv(plugin, refspecs, private)
  local argv = { M.bin() }
  Util.list_extend(argv, M.safe_flags())
  argv[#argv + 1] = "fetch"
  argv[#argv + 1] = private and "--no-tags" or "--tags"
  if private then
    Util.list_extend(argv, { "--refmap=", "--no-prune-tags" })
  end
  argv[#argv + 1] = "--prune"
  if plugin.submodules ~= false then
    argv[#argv + 1] = "--recurse-submodules=on-demand"
  end
  Util.list_extend(argv, { "--", "origin" })
  if refspecs then
    Util.list_extend(argv, refspecs)
  end
  return argv
end

-- Set the URL for one command and its children. Older Git can only
-- append a value. Filters that read the last configured URL still see it.
local function origin_flags(url)
  local flags = git_at_least("2.46.0") and { "-c", "remote.origin.url=" } or {}
  return Util.list_extend(flags, { "-c", "remote.origin.url=" .. url })
end

--- git fetch argv for `check`: fetches `plugin.url` (which may differ from origin, e.g. after
--- the spec moved to a fork) into the check's own namespace `ns` (from `M.check_ns`). Origin,
--- its remote-tracking branches, the repo's tags, FETCH_HEAD (with git 2.29 or later), and the
--- git config are left alone. `M.check_cleanup` removes the namespace afterwards.
---@param plugin table
---@param ns string
---@param extra? string[] Additional private mappings for a source change
---@return string[]
function M.check_fetch_argv(plugin, ns, extra)
  local argv = { M.bin() }
  Util.list_extend(argv, M.safe_flags())
  -- Completing a thin pack can need a blob the partial clone never had.
  -- Point the promisor at the selected source just for this fetch. Older
  -- Git can't reset a URL list, so don't advertise common history to a
  -- different source there. All lookups after this fetch stay offline.
  if git_at_least("2.46.0") then
    Util.list_extend(argv, origin_flags(plugin.url))
  elseif M.get_origin(plugin.dir) ~= plugin.url then
    Util.list_extend(argv, { "-c", "fetch.negotiationAlgorithm=noop" })
  end
  Util.list_extend(argv, { "fetch", "--quiet", "--no-tags", "--prune", "--no-recurse-submodules" })
  Util.list_extend(argv, fetch_head_flags())
  Util.list_extend(argv, { "--", plugin.url })
  fetch_refs(argv, ns)
  if extra then
    Util.list_extend(argv, extra)
  end
  return argv
end

--- Remove the check namespace `ns` from `dir`, and the shared namespace older versions used
--- (`refs/clutch/check/heads/*` and `tags/*`). Other checks' namespaces are left alone however
--- old they are: a check runs without the operation lock, so nothing here can tell a check that
--- died from one that is paused or still working through a long list, and deleting refs a
--- running check still needs would make it resolve the wrong target. One local `fetch --prune`
--- from the repo itself with a source that matches nothing deletes every ref under the given
--- destinations.
---@param dir string
---@param ns string
---@return boolean ok
---@return string? err
function M.check_cleanup(dir, ns)
  local args = { "fetch", "--quiet", "--no-tags", "--prune", "--no-recurse-submodules" }
  Util.list_extend(args, fetch_head_flags())
  Util.list_extend(args, { "--", "." })
  for _, space in ipairs({ ns, M.CHECK_ROOT .. "heads/", M.CHECK_ROOT .. "tags/" }) do
    args[#args + 1] = "+refs/clutch/none/*:" .. space .. "*"
  end
  local pres, perr = M.exec(args, { cwd = dir, timeout = 30, env = { GIT_NO_LAZY_FETCH = "1" } })
  if not pres or not pres.ok then
    return false, perr or (pres and Util.trim(pres.stderr)) or "git fetch --prune failed"
  end
  return true, nil
end

---@param s string
---@return string[]
local function split_z(s)
  local out = {}
  for _, item in ipairs(Util.split(s or "", "\0", true)) do
    if item ~= "" then
      out[#out + 1] = item
    end
  end
  return out
end

--- Run a git command that prints NUL-separated paths (`-z`) and return them.
---@param dir string
---@param args string[]
---@param env? table
---@return string[]? paths
---@return string? err
local function list_z(dir, args, env)
  local res, err = M.exec(args, { cwd = dir, timeout = 30, env = env })
  if not res or not res.ok then
    return nil, err or (res and Util.trim(res.stderr)) or ("git " .. args[1] .. " failed in " .. dir)
  end
  return split_z(res.stdout), nil
end

--- Ref that keeps the tracked changes the latest forced run in a repo set out to discard.
M.DISCARDED_REF = "refs/clutch/discarded"

--- Prefix of the private git directories (inside `.git`) that `discard_changes` works in; each
--- run has its own (`clutch-discard-<token>`).
M.DISCARD_DIR = "clutch-discard"

--- Identity for the commit that holds discarded changes; it never leaves the repo.
local DISCARD_IDENTITY = {
  GIT_AUTHOR_NAME = "clutch.rex",
  GIT_AUTHOR_EMAIL = "clutch.rex@localhost",
  GIT_COMMITTER_NAME = "clutch.rex",
  GIT_COMMITTER_EMAIL = "clutch.rex@localhost",
}

--- A partial clone can have the tip of a moved repository without its
--- files. Even read-tree --dry-run can ask the old origin for those blobs.
--- Ask the selected source for just the missing objects in this tree
--- before changing the checkout or origin. Preview skips this step.
---@param plugin table
---@param commit string?
---@return boolean ok
---@return string? err
function M.fetch_checkout_objects(plugin, commit)
  if not M.is_full_sha(commit) then
    return false, "Missing or invalid commit for the proposed checkout"
  end
  ---@cast commit string
  local list =
    M.read_objects(plugin.dir, { "rev-list", "--objects", "--quiet", "--missing=print", commit .. "^{tree}" })
  if not list or not list.ok or list.truncated then
    return false, "Could not check for missing files in the proposed checkout"
  end
  local missing = {}
  for line in list.stdout:gmatch("[^\r\n]+") do
    local oid = line:match("^%?(%x+)$")
    if not M.is_full_sha(oid) then
      return false, "Invalid missing object ID in the proposed checkout"
    end
    missing[#missing + 1] = oid
  end
  return M.fetch_objects(plugin, missing)
end

--- Fetch only literal object IDs from the requested source. Never let an
--- offline comparison implicitly fetch a missing blob from another remote.
function M.fetch_objects(plugin, missing)
  for _, oid in ipairs(missing) do
    if not M.is_full_sha(oid) then
      return false, "Invalid object ID"
    end
  end
  for _, range in ipairs(M.arg_ranges(missing)) do
    local args = {
      "-c",
      "fetch.negotiationAlgorithm=noop",
      "fetch",
      "--quiet",
      "--no-tags",
      "--no-prune",
      "--no-recurse-submodules",
    }
    Util.list_extend(args, fetch_head_flags())
    Util.list_extend(args, { "--", plugin.url })
    for i = range[1], range[2] do
      args[#args + 1] = missing[i]
    end
    local result, err = M.exec(args, {
      cwd = plugin.dir,
      env = { GIT_NO_LAZY_FETCH = "1", GIT_NO_REPLACE_OBJECTS = "1" },
    })
    if not result or not result.ok then
      return false, exec_error(result, err, "Fetch of missing checkout files")
    end
  end
  return true
end

--- Check before changing files, especially before discarding local edits.
--- Git checks again at checkout, which can still lose a race with another worktree.
---@param dir string
---@param branch string
---@return boolean ok
---@return string? err
function M.branch_available(dir, branch)
  local list, err = M.read_objects(dir, { "worktree", "list", "--porcelain" })
  if not list or not list.ok then
    return false, exec_error(list, err, "git worktree list")
  end
  if list.truncated or not list.stdout:match("^worktree ") then
    return false, "Could not read the list of Git worktrees"
  end
  local ref = "refs/heads/" .. branch
  local count = 0
  for line in list.stdout:gmatch("[^\r\n]+") do
    if line == "branch " .. ref then
      count = count + 1
    end
  end
  if count == 0 then
    return true
  end
  local head = M.read_objects(dir, { "symbolic-ref", "--quiet", "HEAD" })
  if count == 1 and head and head.ok and not head.truncated and Util.trim(head.stdout) == ref then
    return true
  end
  return false, ("Branch %s is already checked out in another worktree"):format(branch)
end

-- for-each-ref silently omits symbolic refs whose targets disappeared.
-- Git's replacement-ref iterator includes broken refs, even on reftable.
-- Point only this read-only listing at refs/ and keep replacements off.
-- Check that Git honored the base by looking for our freshly fetched refs.
local function raw_ref_names(dir, ns)
  local env = offline_env()
  env.GIT_REPLACE_REF_BASE = "refs/"
  local res = M.exec({ "replace", "--list", "--format=short" }, { cwd = dir, env = env, timeout = 5 })
  if not res or not res.ok or res.truncated then
    return nil
  end
  local names = { tags = {}, tracking = {} }
  local found = false
  for name in res.stdout:gmatch("[^\r\n]+") do
    local ref = "refs/" .. name
    local tag = name:match("^tags/(.+)$")
    if ref:sub(1, #ns) == ns then
      found = true
    elseif tag then
      names.tags[tag] = true
    elseif name:match("^remotes/") then
      names.tracking[ref] = true
    end
  end
  return found and names or nil
end

-- Lua's lowercasing doesn't describe filesystem aliases (e.g. Greek final
-- sigma). On the refs volume, give ambiguous components a marker, then
-- look up all spellings, including ASCII ones that can alias those names.
-- Compare components so the same check covers a ref and its ancestors.
local function ref_components(dir, writes, ignore_case)
  local keys, probes, ascii = {}, {}, {}
  local check_backend = false
  for name in pairs(writes) do
    for part in name:gmatch("[^/]+") do
      if not keys[part] then
        if part:find("[\\:%z]") then
          return nil, "Invalid Git ref component"
        end
        if part:find("[\128-\255]") then
          probes[part] = true
          keys[part] = part
        else
          local folded = part:lower()
          -- A checkout can move to a different volume without a change
          -- to core.ignorecase. Check competing ASCII spellings there too.
          if ascii[folded] then
            if ignore_case then
              -- Keep both spellings folded for files, even on a sensitive
              -- volume. Only reftable can ignore this setting entirely.
              check_backend = true
            else
              probes[part] = true
            end
          end
          ascii[folded] = true
          keys[part] = ignore_case and folded or part
        end
      end
    end
  end
  if not check_backend and not next(probes) then
    return keys
  end

  -- Reftable names don't occupy individual paths. Older Git has only
  -- the files backend. Ask Git for the shared refs path of a worktree.
  local args = { "rev-parse", "--git-path", "refs" }
  if git_at_least("2.44.0") then
    args[#args + 1] = "--show-ref-format"
  end
  local res = M.read_objects(dir, args)
  local root, backend
  if res and res.ok and not res.truncated then
    root, backend = res.stdout:match("^([^\r\n]+)\r?\n([^\r\n]*)[\r\n]*$")
  end
  if backend == "reftable" then
    for part in pairs(keys) do
      keys[part] = part
    end
    return keys
  end
  if not root or (backend ~= "" and backend ~= "files") then
    return nil, "Could not locate the Git ref store"
  end
  if not next(probes) then
    return keys
  end
  root = Platform.is_abs(root) and root or Util.join(dir, root)
  local scratch = Util.join(root, ".clutch-paths-" .. unique_token())
  Oplock.ensure()
  local made, reason = Fs.mkdir(scratch, { parents = false })
  if not made then
    return nil, "Could not check Git ref spellings: " .. tostring(reason)
  end
  local files = {}
  local pending = Util.join(scratch, "pending")
  local function measure()
    for part in pairs(probes) do
      local path = Util.join(scratch, "p-" .. part)
      if not Fs.present(path) then
        -- Write under a short name. Appending a temporary suffix to the
        -- component itself can exceed the filesystem's name limit.
        local saved, err = Fs.write_in_dir(pending, part, Oplock.ensure)
        if not saved then
          return false, err
        end
        Oplock.ensure()
        local moved, why = Fs.rename(pending, path, Oplock.ensure)
        if not moved then
          return false, why
        end
        files[#files + 1] = path
      end
    end
    for part in pairs(keys) do
      local spelling, err, missing = Fs.read_all(Util.join(scratch, "p-" .. part), 4096)
      if spelling and probes[spelling] then
        keys[part] = spelling
      elseif probes[part] or not missing then
        return false, err or "Unexpected ref spelling"
      end
    end
    return true
  end
  local ran, ok, err = pcall(measure)
  os.remove(pending)
  for _, path in ipairs(files) do
    os.remove(path)
  end
  local removed, why = Fs.rmdir(scratch)
  if not ran then
    error(ok, 0)
  end
  if not ok or not removed then
    return nil, "Could not check Git ref spellings: " .. tostring(err or why)
  end
  return keys
end

-- A dry-run fetch detects a moved tag and two sources for one destination,
-- but never tries to create a ref under another ref. Each surviving name
-- maps to whether the import will write it. A pair of case variants can
-- already coexist in packed-refs without either needing a loose file.
local function check_ref_paths(dir, writes, kind, ignore_case, unresolved)
  -- These names survived only in the raw listing. They still occupy
  -- their paths, and Git won't prune a dangling symbolic ref.
  for name in pairs(unresolved) do
    if writes[name] then
      return false, ("Cannot update unresolved %s %s. Repair the ref before updating"):format(kind, name)
    end
    writes[name] = false
  end
  local function conflict(a, b)
    return false, ("Conflicting %s names %s and %s. Resolve the conflict before updating"):format(kind, a, b)
  end
  local keys, err = ref_components(dir, writes, ignore_case)
  if not keys then
    return false, err
  end
  local paths = {}
  for name, changed in pairs(writes) do
    local path = name:gsub("[^/]+", keys)
    local other = paths[path]
    if other and (changed or writes[other]) then
      return conflict(other, name)
    end
    paths[path] = name
  end
  for path, name in pairs(paths) do
    for slash in path:gmatch("()/") do
      local parent = paths[path:sub(1, slash - 1)]
      if parent and (writes[parent] or writes[name]) then
        return conflict(parent, name)
      end
    end
  end
  return true
end

local function check_tag_paths(dir, ns, ignore_case, unresolved)
  local incoming = list_refs(dir, ns .. "tags/")
  if not incoming then
    return false, "Could not list the fetched tags"
  end
  if #incoming == 0 then
    return true
  end
  local existing = list_refs(dir, "refs/tags/")
  if not existing then
    return false, "Could not list the local tags"
  end
  local writes = {}
  for _, tag in ipairs(incoming) do
    writes[tag] = true
  end
  -- The non-forcing tag fetch refuses moved tags in its dry run.
  for _, tag in ipairs(existing) do
    if not unresolved[tag] then
      return false, "Git's tag listings disagree. Retry the update"
    end
    writes[tag] = false
    unresolved[tag] = nil
  end
  return check_ref_paths(dir, writes, "tag", ignore_case, unresolved)
end

-- Project the local fetch into refs/remotes/ without publishing anything.
-- A stale mapped ref may make room for a child (or vice versa). Git keeps
-- symbolic refs and refs outside the mapping, including excluded sources.
local function check_tracking_paths(dir, source, ignore_case, unresolved)
  if #source.tracking == 0 then
    return true
  end
  local mappings, exclusions = {}, {}
  for _, spec in ipairs(source.tracking) do
    local _, from, to = spec:match(TRACKING_MAPPING)
    if from then
      mappings[#mappings + 1] = { from = from, to = to }
    else
      exclusions[#exclusions + 1] = spec:sub(2)
    end
  end
  local function excluded(ref)
    for _, pattern in ipairs(exclusions) do
      if ref_capture(pattern, ref) then
        return true
      end
    end
    return false
  end

  local function prunable(ref)
    local mapped = false
    for _, m in ipairs(mappings) do
      local from = mapped_ref(m.to, m.from, ref)
      if from then
        if excluded(from) then
          return false
        end
        mapped = true
      end
    end
    return mapped
  end

  local format = "--format=%(refname)%09%(objectname)%09%(symref)"
  local args = { "for-each-ref", format, "refs/remotes/" }
  if #source.extra == 0 then
    args[#args + 1] = source.ns .. "heads/"
  else
    Util.list_extend(args, { source.ns .. "mapped/", source.ns .. "short/" })
  end
  local refs = M.read_objects(dir, args)
  if not refs or not refs.ok or refs.truncated then
    return false, "Could not list tracking refs before changing sources"
  end
  local incoming, existing, writes = {}, {}, {}
  for line in refs.stdout:gmatch("[^\r\n]+") do
    local ref, oid, target = line:match("^([^\t]+)\t(%x+)\t(.*)$")
    if not ref or not M.is_full_sha(oid) then
      return false, "Could not read a tracking ref before changing sources"
    end
    if ref:sub(1, #source.ns) == source.ns then
      if not excluded(ref) then
        for _, m in ipairs(mappings) do
          local dest = mapped_ref(m.from, m.to, ref)
          if dest then
            incoming[dest] = oid
          end
        end
      end
    else
      if not unresolved[ref] then
        return false, "Git's tracking ref listings disagree. Retry the update"
      end
      existing[ref] = oid
      unresolved[ref] = nil
      if target ~= "" or not prunable(ref) then
        writes[ref] = false
      end
    end
  end
  for dest, oid in pairs(incoming) do
    writes[dest] = existing[dest] ~= oid
  end
  return check_ref_paths(dir, writes, "tracking ref", ignore_case, unresolved)
end

--- Replay an ordinary fetch from its snapshot. Exclusions are projected
--- onto each staged mapping, including absent sources that pruning considers.
function M.publish_ordinary(plugin, plan)
  local dir, ns = plugin.dir, plan.ns
  local result, reason = M.read_objects(dir, { "for-each-ref", "--format=%(refname)%09%(objectname)%09%(symref)" })
  if not result or not result.ok or result.truncated then
    return false, reason or "Could not list Git refs before updating"
  end
  local refs, symbolic = {}, {}
  for line in result.stdout:gmatch("[^\r\n]+") do
    local ref, oid, sym = line:match("^([^\t]+)\t(%x+)\t(.*)$")
    if not ref then
      return false, "Could not parse Git refs before updating"
    end
    refs[ref], symbolic[ref] = oid, sym ~= ""
  end
  local function source_name(from)
    if from ~= "HEAD" and not from:match("^refs/") then
      -- Git tries refs/<name> before refs/tags/<name>. Limit that lookup
      -- to heads and tags so it cannot pick a private staging path.
      if (from:match("^heads/") or from:match("^tags/")) and refs[ns .. from] then
        return "refs/" .. from
      end
      for _, prefix in ipairs({ "refs/tags/", "refs/heads/", "refs/remotes/" }) do
        local full = prefix .. from
        if refs[ns .. full:sub(6)] then
          return full
        end
      end
    end
    return from
  end
  local function excluded(from)
    for _, pattern in ipairs(plan.exclusions) do
      if ref_capture(pattern, from) then
        return true
      end
      if ref_capture(pattern, source_name(from)) then
        return true
      end
    end
    return false
  end
  local specs, incoming, prunable, aliases = {}, {}, {}, {}
  for _, pattern in ipairs(plan.exclusions) do
    specs[#specs + 1] = "^" .. ns .. "mapped/" .. pattern
  end
  for _, mapping in ipairs(plan.mappings) do
    local staged = mapping.staged
    if not mapping.from:find("*", 1, true) and excluded(mapping.from) then
      -- The first fetch excluded this source. Heads and tags are still
      -- present in the selector snapshot. Let Git apply the exact negative
      -- mapping itself, including its existing pruning behavior.
      local canonical = source_name(mapping.from)
      if canonical:match("^refs/heads/") or canonical:match("^refs/tags/") then
        staged = ns .. canonical:sub(6)
      elseif plan.exact[mapping.from] then
        staged = plan.exact[mapping.from]
      end
      specs[#specs + 1] = "^" .. staged
    elseif mapping.peers and refs[staged] then
      -- Git already checked the sources for this destination. Reuse a
      -- matching full mapping or the first shorthand for the same target
      -- so the local fetch sees one source name too.
      local shared = aliases[mapping.to]
      if shared and refs[shared] == refs[staged] then
        staged = shared
      else
        for _, peer in ipairs(mapping.peers) do
          if refs[peer] == refs[staged] then
            staged = peer
            break
          end
        end
        aliases[mapping.to] = staged
      end
    end
    specs[#specs + 1] = mapping.force .. staged .. ":" .. mapping.to
    for ref in pairs(refs) do
      local from = mapped_ref(mapping.to, mapping.from, ref)
      -- Git prunes an excluded exact destination but retains exclusions
      -- under wildcard mappings. Keep that distinction in the projection.
      if from and (not excluded(from) or not mapping.from:find("*", 1, true)) then
        prunable[ref] = true
      end
      local dest = mapped_ref(mapping.staged, mapping.to, ref)
      if dest and not excluded(mapped_ref(mapping.to, mapping.from, dest)) then
        incoming[dest] = refs[ref]
      end
    end
  end
  local will_prune = {}
  for ref in pairs(prunable) do
    will_prune[ref] = not incoming[ref] and not symbolic[ref]
  end
  -- --tags imports tags without pruning local-only tags. Preserve that
  -- separately from the user's explicit mappings, which do prune.
  local tags = { ns .. "tags/*:refs/tags/*" }
  local other = {}
  for _, pattern in ipairs(plan.exclusions) do
    -- The wildcard can span the tags/ prefix. Translate the whole
    -- pattern so publication omits everything preflight left out.
    if pattern:match("^refs/") then
      tags[#tags + 1] = "^" .. ns .. pattern:sub(6)
    else
      other[#other + 1] = pattern
    end
  end
  for _, mapping in ipairs(plan.mappings) do
    if source_name(mapping.from) == mapping.to and mapping.to:match("^refs/tags/") then
      tags[#tags + 1] = "^" .. ns .. "tags/" .. mapping.to:sub(11)
    end
  end
  local import_tags = false
  for ref, oid in pairs(refs) do
    local tag = ref:match("^" .. ns:gsub("([^%w])", "%%%1") .. "tags/(.+)$")
    local dest = tag and "refs/tags/" .. tag
    if dest and excluded(dest) then
      -- The selector fetch includes excluded tags. Omit their automatic
      -- imports without reserving the destination against other sources.
      for _, pattern in ipairs(other) do
        if ref_capture(pattern, dest) then
          tags[#tags + 1] = "^" .. ref
          break
        end
      end
    elseif dest then
      local mapped = false
      for _, mapping in ipairs(plan.mappings) do
        local from = mapped_ref(mapping.to, mapping.from, dest)
        local fetched = from and refs[mapped_ref(mapping.from, mapping.staged, from)]
        if from and fetched and not excluded(from) then
          if source_name(from) ~= dest or fetched ~= oid then
            return false, "Conflicting fetch mappings for " .. dest
          end
          mapped = true
          if source_name(mapping.from) ~= mapping.to then
            -- Only unusual patterns whose expansion happens to be the
            -- same name need an individual exclusion.
            tags[#tags + 1] = "^" .. ref
          end
        end
      end
      if not mapped then
        incoming[dest] = oid
        import_tags = true
      end
    end
  end
  if not import_tags then
    tags = {}
  end
  local raw = raw_ref_names(dir, ns)
  if not raw then
    return false, "Could not check for dangling Git refs before updating"
  end
  local writes, unresolved = {}, {}
  for ref in pairs(refs) do
    if ref:sub(1, #ns) ~= ns and (not prunable[ref] or incoming[ref] or symbolic[ref]) then
      writes[ref] = false
    end
  end
  for tag in pairs(raw.tags) do
    local ref = "refs/tags/" .. tag
    if not refs[ref] then
      unresolved[ref] = true
    end
  end
  for ref, oid in pairs(incoming) do
    writes[ref] = refs[ref] ~= oid or will_prune[ref] == true
  end
  local config = M.read_objects(dir, { "config", "--bool", "--get", "core.ignorecase" })
  if not config or config.truncated or (not config.ok and config.code ~= 1) then
    return false, "Could not read core.ignorecase before updating"
  end
  local ok, err = check_ref_paths(dir, writes, "ref", Util.trim(config.stdout) == "true", unresolved)
  if not ok then
    return false, err
  end
  if #table.concat(specs, " ") > MAX_REFSPEC_BYTES or #table.concat(tags, " ") > MAX_REFSPEC_BYTES then
    return false, "The fetched ref mappings are too long to publish safely"
  end
  local function copy(mappings, prune, dry)
    if #mappings == 0 then
      return true
    end
    local args = {
      "fetch",
      "--no-tags",
      "--no-prune-tags",
      prune and "--prune" or "--no-prune",
      "--no-recurse-submodules",
      "--refmap=",
    }
    if dry then
      args[#args + 1] = "--dry-run"
    end
    Util.list_extend(args, { "--", "." })
    Util.list_extend(args, mappings)
    Oplock.ensure()
    local res, why = M.exec(args, {
      cwd = dir,
      env = { GIT_NO_LAZY_FETCH = "1", GIT_NO_REPLACE_OBJECTS = "1", GIT_ALLOW_PROTOCOL = "file" },
    })
    if not res or not res.ok then
      return false, exec_error(res, why, "Import of fetched refs")
    end
    return true
  end
  for _, dry in ipairs({ true, false }) do
    local copied, why = copy(specs, true, dry)
    if copied then
      copied, why = copy(tags, false, dry)
    end
    if not copied then
      return false, why
    end
  end
  return true
end

--- Check for conflicting refs before checkout. Publish only after success.
--- Prune branches separately so a tag deleted upstream stays in the checkout.
---@param plugin table
---@param source ClutchGitSource
---@param dry_run? boolean
---@return boolean ok
---@return string? err
function M.adopt_source(plugin, source, dry_run)
  if dry_run then
    local config = M.read_objects(plugin.dir, { "config", "--bool", "--get", "core.ignorecase" })
    if not config or config.truncated or (not config.ok and config.code ~= 1) then
      return false, "Could not read core.ignorecase before changing sources"
    end
    local ignore_case = Util.trim(config.stdout) == "true"
    local raw = raw_ref_names(plugin.dir, source.ns)
    if not raw then
      return false, "Could not check for dangling Git refs before changing sources"
    end
    local ok, err = check_tag_paths(plugin.dir, source.ns, ignore_case, raw.tags)
    if not ok then
      return false, err
    end
    ok, err = check_tracking_paths(plugin.dir, source, ignore_case, raw.tracking)
    if not ok then
      return false, err
    end
  end
  local function copy(refspecs, prune)
    if #refspecs == 0 then
      return true, nil
    end
    local args = { "fetch", "--no-recurse-submodules", "--no-tags", prune and "--prune" or "--no-prune" }
    if dry_run then
      args[#args + 1] = "--dry-run"
    end
    if not prune and git_at_least("2.31.0") then
      args[#args + 1] = "--atomic"
    end
    Util.list_extend(args, { "--", "." })
    Util.list_extend(args, refspecs)
    local res, err = M.exec(args, { cwd = plugin.dir, env = { GIT_NO_LAZY_FETCH = "1" } })
    if not res or not res.ok then
      return false, exec_error(res, err, "Import of fetched refs")
    end
    return true, nil
  end
  local ok, err = copy({ source.ns .. "tags/*:refs/tags/*" }, false)
  if not ok then
    return false, err
  end
  ok, err = copy(source.tracking, true)
  if not ok and err then
    -- Git names the private refs in a destination conflict. Mapped refs keep
    -- their source name after this run's prefix, even for wildcard matches.
    local prefix = source.ns:gsub("([^%w])", "%%%1")
    err = err:gsub(prefix .. "mapped/", "")
    -- Each shorthand's number is the position of its first refspec in source.extra.
    err = err:gsub(prefix .. "short/(%d+)", function(index)
      local spec = source.extra[tonumber(index)]
      return spec and spec:match("^%+([^:]+):")
    end)
  end
  if not ok or dry_run then
    return ok, err
  end
  local _, reason = M.sync_origin(plugin)
  return reason == nil, reason
end

--- Name of the file in `.git` that records a forced discard that hasn't finished: written before
--- `discard_changes` changes any file, removed once HEAD, the index, and the files agree again.
--- While it is there the plugin is held back (`M.submodules_incomplete`), and only a forced
--- update or restore may change its checkout.
---
--- One line per fact: `target <commit>` for each commit a run set out to put the files at,
--- `saved <commit>` for each snapshot of the user's changes, and `new <mode> <blob> <hex path>`
--- for each path a run's checkout could create: one the target adds where, before that
--- checkout, nothing untracked or ignored was at or below the path. Written once per run,
--- before its checkout. Only those paths, and only while their raw bytes are that blob (a
--- symlink: its target), may a later forced run take back (see `discard_changes`). Records
--- written by ea57b19 add a raw hash to `new` lines; it is ignored.
--- The record lives only in a `.git` directory: a checkout whose `.git` is a `gitdir:` file
--- has none, since a forced discard refuses it.
M.DISCARD_RECORD = "clutch-discard-record"

--- Why a plugin with an unfinished forced discard is held back.
M.DISCARD_INCOMPLETE = "a forced update or restore didn't finish, so its files may be half changed"
  .. " (run it again with force=true)"

--- An error raised (the operation lock was lost, say) after an operation changed checkouts, or
--- after files in one may have changed. It reads as the original message plus a note per
--- checkout, and carries them in `changes`, so whoever catches it can still report the
--- changes and reload (which holds a half-changed plugin back).
local Partial = {}
Partial.__tostring = function(e)
  return e.message
end
Partial.__concat = function(a, b)
  return tostring(a) .. tostring(b)
end

--- `err` as an error that says the checkout in `dir` changed (see `Partial`): with `partial`
--- (the default), its files may be half changed and it is held back; otherwise the operation
--- finished changing it (`list`: "installed", "updated", or "restored") before the error.
---@param err any
---@param dir string
---@param name? string
---@param opts? {partial?: boolean, list?: string, what?: string}
---@return table
function M.partial_error(err, dir, name, opts)
  opts = opts or {}
  local partial = opts.partial ~= false
  local function recovery_hint()
    if M.discard_pending(dir) then
      return "held back until an update or restore with force=true finishes recovery"
    end
    return "held back until an update or restore finishes recovery"
  end
  local e = err
  if getmetatable(e) ~= Partial then
    e = setmetatable({ message = tostring(err), changes = {} }, Partial)
  end
  -- "attempted" and "state" entries (see `clutch.manage`) stand apart: they never absorb, or
  -- are absorbed into, an entry that says what the checkout became.
  local apart = { attempted = true, state = true }
  local entry
  for _, c in ipairs(e.changes) do
    local same = c.list == opts.list
      or (not apart[c.list] and not apart[opts.list] and (c.list == nil or opts.list == nil))
    if c.dir == dir and same then
      entry = c
    end
  end
  if not entry then
    entry = { dir = dir, partial = false }
    e.changes[#e.changes + 1] = entry
    if opts.list == "removed" then
      e.message = e.message .. (" (%s was %sremoved before the error)"):format(name or dir, partial and "partly " or "")
    elseif opts.list == "marked" then
      e.message = e.message .. (" (%s: %s)"):format(name or dir, M.MARK_LEFT)
    elseif opts.list == "attempted" then
      e.message = e.message
        .. (" (%s: its files may have changed in the %s)"):format(name or dir, tostring(opts.what or "step"))
    elseif opts.list == "state" then
      if opts.what then
        e.message = e.message .. (" (%s: %s)"):format(name or dir, opts.what)
      end
    else
      e.message = e.message
        .. (" (%s changed before the error"):format(name or dir)
        .. (partial and ", its files may be half changed and it is " .. recovery_hint() .. ")" or ")")
    end
  elseif
    partial
    and not entry.partial
    and opts.list ~= "removed"
    and opts.list ~= "marked"
    and opts.list ~= "attempted"
  then
    e.message = e.message .. (" (%s may be half changed and is %s)"):format(name or dir, recovery_hint())
  end
  entry.partial = entry.partial or partial
  entry.name = name or entry.name
  entry.list = opts.list or entry.list
  entry.what = opts.what or entry.what
  return e
end

--- The checkouts that changed before `err` was raised, as a list of `{dir, name?, partial,
--- list?}`, or nil when `err` isn't such an error (see `M.partial_error`).
---@param err any
---@return {dir: string, name?: string, partial: boolean, list?: string}[]?
function M.partially_changed(err)
  if type(err) ~= "table" or getmetatable(err) ~= Partial then
    return nil
  end
  local out = {}
  for _, c in ipairs(err.changes) do
    out[#out + 1] = { dir = c.dir, name = c.name, partial = c.partial, list = c.list, what = c.what }
  end
  return out
end

--- What `dir/.git` is, with file opens only (no process), so the config load can ask:
--- "dir" for a git directory whose HEAD can be read; "gitfile" for a `gitdir: ...` file
--- (a linked worktree or separate git dir: no discard record or submodule mark lives there,
--- since a forced discard refuses such a checkout); "none" when nothing is there; and
--- "broken", with the reason, when something is there that can't be read or isn't either.
---@param dir string
---
--- `.git/HEAD` is probed first: a git directory that can be searched but not listed (mode 300)
--- can't be opened itself, yet git works in it. Only when HEAD can't be read is `.git` opened, to
--- tell a gitdir file from nothing there from something unreadable.
---@return "dir"|"gitfile"|"none"|"broken" kind
---@return string? why
function M.git_kind(dir)
  local git = Util.join(dir, ".git")
  local head_present, head_err = Fs.present(Util.join(git, "HEAD"))
  if head_present and not head_err then
    return "dir", nil
  end
  local f, err, code = io.open(git, "rb")
  if not f then
    if Fs.is_missing(err, code) then
      return "none", nil
    end
    return "broken", "can't read " .. git .. ": " .. tostring(err)
  end
  local data, rerr = f:read(8)
  f:close()
  if data == nil and rerr ~= nil then
    if not tostring(rerr):lower():find("is a directory", 1, true) then
      return "broken", "can't read " .. git .. ": " .. tostring(rerr)
    end
    local head = Util.join(git, "HEAD")
    local present, herr = Fs.present(head)
    if present and not herr then
      return "dir", nil
    end
    return "broken", present and ("can't read " .. tostring(herr)) or (head .. " is missing")
  end
  if data == "gitdir: " then
    return "gitfile", nil
  end
  return "broken", git .. " is neither a git directory nor a `gitdir:` file"
end

---@param dir string
---@return string
local function discard_record(dir)
  return Util.join(dir, ".git", M.DISCARD_RECORD)
end

---@param s string
---@return string
local function to_hex(s)
  return (s:gsub(".", function(c)
    return ("%02x"):format(c:byte())
  end))
end

---@param h string
---@return string
local function from_hex(h)
  return (h:gsub("%x%x", function(x)
    return string.char(tonumber(x, 16))
  end))
end

---@class ClutchDiscardRecord
---@field raw string
---@field targets string[]
---@field saved string[]
---@field new {mode: string, blob: string, path: string}[]

--- The unfinished forced discard in `dir`, or nil when there is none. Only complete lines count,
--- so a record cut short can only list fewer paths to take back. A record that is there but
--- can't be read in full returns nil and the error: it still holds the plugin back.
---@param dir string
---@return ClutchDiscardRecord?
---@return string? err set when the record is there but unreadable
local function read_record(dir)
  local kind, why = M.git_kind(dir)
  if kind == "broken" then
    return nil, why
  elseif kind ~= "dir" then
    return nil, nil
  end
  local data, err, missing = Fs.read_all(discard_record(dir))
  if not data then
    if missing then
      return nil, nil
    end
    return nil, err
  end
  local rec = { raw = data, targets = {}, saved = {}, new = {} }
  for line in data:gmatch("([^\n]*)\n") do
    local word, sha = line:match("^(%a+) (%x+)$")
    if word == "target" then
      rec.targets[#rec.targets + 1] = sha
    elseif word == "saved" then
      rec.saved[#rec.saved + 1] = sha
    else
      -- A trailing raw hash (records written by ea57b19) is no longer used: ignored.
      local mode, blob, path, rest = line:match("^new (%d+) (%x+) (%x+)(.*)$")
      if mode and #path % 2 == 0 and (rest == "" or rest:match("^ %x+$")) then
        rec.new[#rec.new + 1] = { mode = mode, blob = blob, path = from_hex(path) }
      end
    end
  end
  return rec
end

--- The commits an unfinished forced discard in `dir` was putting the files at, or nil when there
--- is none. A record that is there but can't be read gives an empty list and the error: it is
--- unfinished all the same. Reads one file, so the config load can use it.
---@param dir string
---@return string[]?
---@return string? err
function M.discard_pending(dir)
  local rec, err = read_record(dir)
  if err then
    return {}, err
  end
  return rec and rec.targets or nil, nil
end

--- Remove the file at `path`; succeeds when it is already gone.
---@param path string
---@return boolean ok
---@return string? err
local function remove_file(path)
  local ok, err = os.remove(path)
  if ok or not Fs.present(path) then
    return true, nil
  end
  return false, "Could not remove " .. path .. ": " .. tostring(err)
end

--- Whether this process still holds the operation lock (or runs outside any operation). Hold-back
--- state (the discard record, the submodule mark) is removed only while it does: once the lock is
--- lost, what is there may be the current owner's, and leaving it only holds the plugin back.
---@return boolean
local function still_owner()
  return (pcall(Oplock.ensure))
end

--- What a failed run says when the discard record it should have removed is still there.
M.RECORD_LEFT =
  "the record of the unfinished forced update could not be removed, so the plugin stays held back until a forced update or restore finishes"

--- Forget the unfinished forced discard in `dir` (see `M.DISCARD_RECORD`), once HEAD, the index,
--- and the files agree. Raises (`Oplock.ensure`) when the operation lock is lost: the record is
--- then left for the current owner.
---@param dir string
---@return boolean ok
---@return string? err
function M.finish_discard(dir)
  local kind = M.git_kind(dir)
  if kind == "gitfile" or kind == "none" then
    return true, nil
  end
  Oplock.ensure()
  local ok, err = remove_file(discard_record(dir))
  if not ok then
    return false, tostring(err) .. "; " .. M.RECORD_LEFT
  end
  return true, nil
end

--- What `.git/index.lock` holds while a `discard_changes` run owns it: a line no git command
--- writes, with the run's token, so cleanup removes the lock only while it is still this run's.
---@param token string
---@return string
local function lock_claim(token)
  return "clutch.rex discard " .. token .. "\n"
end

--- Take the repo's index lock (`.git/index.lock`) as git does: create it, failing when it is
--- there already. The new file is a hard link to a file of ours holding `lock_claim(token)`,
--- since `link` (`mklink /h` on Windows) refuses an existing name and plain Lua can't open a file
--- exclusively.
---@param gitdir string
---@param private string
---@param token string
---@return boolean ok
---@return string? err
local function lock_index(gitdir, private, token)
  local lock = Util.join(gitdir, "index.lock")
  local claim = Util.join(private, "index.claim")
  local ok, err = Fs.write_in_dir(claim, lock_claim(token))
  if not ok then
    return false, "Can't discard local changes: " .. tostring(err)
  end
  Oplock.ensure()
  local linked = Fs.hardlink(claim, lock)
  os.remove(claim)
  if not linked then
    return false,
      ("Can't discard local changes: %s exists, so another git process is using the repository or one stopped without removing it (nothing changed; if no git process is running, remove the file and retry)"):format(
        lock
      )
  end
  return true, nil
end

--- Remove private directories that other runs left in `gitdir` (runs that were killed). Called
--- only while holding the index lock, which a run takes before it puts anything in its own.
---@param gitdir string
---@param own string
local function sweep_private(gitdir, own)
  for _, entry in ipairs(Fs.list_dir(gitdir)) do
    if
      entry.type == "directory"
      and entry.path ~= own
      and (entry.name == M.DISCARD_DIR or entry.name:sub(1, #M.DISCARD_DIR + 1) == M.DISCARD_DIR .. "-")
    then
      Fs.rm_rf(entry.path)
    end
  end
end

--- How many paths, and how many bytes of them, go on one command line. The byte budget keeps
--- each command far below the system's limits whatever the path lengths: 1 MiB of arguments
--- and environment on macOS, and, outside Rex, where the command runs as one `sh -c` string,
--- Linux's 128 KiB for a single argument. Windows starts git directly. Keep path
--- bytes near half of CreateProcessW's 32,767 UTF-16 units, leaving room for
--- the executable, fixed arguments and quoting (UTF-8 bytes bound UTF-16 units).
local PATH_BATCH = 200

--- Split `items` (strings, with optional additional argument bytes per item) into runs that each fit one command
--- line: at most `PATH_BATCH` items and 16 KiB on Windows or 64 KiB elsewhere. Returns `{first, last}` index pairs.
---@param items any[]
---@param extra_bytes? integer quoted bytes for a per-item flag
---@return integer[][]
function M.arg_ranges(items, extra_bytes)
  local budget = Platform.windows and 16 * 1024 or 64 * 1024
  local ranges, first, bytes = {}, 1, 0
  for i = 1, #items do
    -- The plain-Lua backend wraps each argument in single quotes. An embedded
    -- quote becomes four bytes, even when Git receives just one.
    local item = items[i]
    local _, quotes = item:gsub("'", "")
    local n = #item + 3 * quotes + 3 + (extra_bytes or 0)
    if i > first and (i - first >= PATH_BATCH or bytes + n > budget) then
      ranges[#ranges + 1] = { first, i - 1 }
      first, bytes = i, 0
    end
    bytes = bytes + n
  end
  if #items >= first then
    ranges[#ranges + 1] = { first, #items }
  end
  return ranges
end

--- The work of `discard_changes` (see there) once this run's private directory is named. `st`
--- tracks what the run owns, so the caller can clean up after a return or an error: `st.lock` is
--- "claim" once this run has taken `.git/index.lock` (cleanup removes it only while it still
--- holds this run's claim), and `st.changing` is set once files may change.
---@param dir string
---@param gitdir string
---@param head string
---@param target string
---@param opts {keep_record?: boolean, source_url?: string}
---@param st {private: string, token: string, lock?: string, changing?: boolean, made_private?: boolean}
---@return boolean ok
---@return string? err
---@return boolean? changed
local function discard_locked(dir, gitdir, head, target, opts, st)
  local private = st.private
  local lock = Util.join(gitdir, "index.lock")
  local function fs_fail(e)
    return false, "Can't discard local changes: " .. tostring(e)
  end
  -- Nothing under `.git` is written with its parent directories created: if another process
  -- removed the checkout, every write fails and nothing is recreated.
  local ok, err = Fs.mkdir(private, { parents = false })
  if not ok then
    return fs_fail(err)
  end
  -- Only a directory this run created is this run's to remove.
  st.made_private = true
  for _, item in ipairs({ { "commondir", "..\n" }, { "HEAD", head .. "\n" } }) do
    ok, err = Fs.write_in_dir(Util.join(private, item[1]), item[2])
    if not ok then
      return fs_fail(err)
    end
  end
  -- Reftable keeps each worktree's HEAD in its own table. Make that storage before
  -- invoking Git so a private HEAD can never use the common directory's table.
  -- File refs ignore this empty directory, including on older Git versions.
  ok, err = Fs.mkdir(Util.join(private, "reftable"), { parents = false })
  if not ok then
    return fs_fail(err)
  end
  ok, err = lock_index(gitdir, private, st.token)
  if not ok then
    return false, err
  end
  st.lock = "claim"
  sweep_private(gitdir, private)
  -- Read under the lock, so no other forced run changes it in between. A record that is there
  -- but can't be read can't be added to, and must not be lost: stop.
  local pending, perr = read_record(dir)
  if perr then
    return false,
      "Can't discard local changes: can't read the record of an unfinished forced update (nothing changed): " .. perr
  end
  -- Both snapshots are taken from the copy, so it must be the whole index: no index file means
  -- an empty one, but one that is there and can't be read (or copied) in full stops the run.
  local private_index = Util.join(private, "index")
  local index, ierr, missing = Fs.read_all(Util.join(gitdir, "index"))
  if not index and not missing then
    return false, "Can't discard local changes: can't read the index (nothing changed): " .. tostring(ierr)
  end
  if index then
    ok, err = Fs.write_in_dir(private_index, index)
    if not ok then
      return fs_fail(err)
    end
    local copy, cerr = Fs.read_all(private_index)
    if copy ~= index then
      return false,
        "Can't discard local changes: the copy of the index doesn't match it (nothing changed)"
          .. (cerr and (": " .. cerr) or "")
    end
  end
  local env = { GIT_DIR = private, GIT_WORK_TREE = dir, GIT_INDEX_FILE = private_index }
  local function run(args, extra)
    local res, rerr = M.exec(args, { cwd = dir, env = extra and Util.tbl_deep_extend("force", env, extra) or env })
    if not res or not res.ok then
      return nil, exec_error(res, rerr, "git " .. args[1])
    end
    return Util.trim(res.stdout), nil
  end

  -- The plain HEAD above makes the directory recognizable to Git. Git must write
  -- the actual private HEAD using the configured ref backend.
  local initialized
  initialized, err = run({ "update-ref", "--no-deref", "HEAD", head })
  if not initialized then
    return false, err
  end

  --- Run `prefix` followed by `paths`, a batch of paths at a time.
  local function batched(prefix, paths, extra)
    for _, r in ipairs(M.arg_ranges(paths)) do
      local args = {}
      Util.list_extend(args, prefix)
      for i = r[1], r[2] do
        args[#args + 1] = paths[i]
      end
      local out, berr = run(args, extra)
      if not out then
        return nil, berr
      end
    end
    return true, nil
  end

  --- Untracked and ignored files at or below `paths` (no exclude rules; a nested repo is listed
  --- as `dir/`), as a set.
  local function others(paths)
    local listed = {}
    for _, r in ipairs(M.arg_ranges(paths)) do
      local args = { "--literal-pathspecs", "ls-files", "--others", "-z", "--" }
      for i = r[1], r[2] do
        args[#args + 1] = paths[i]
      end
      local out, lerr = list_z(dir, args, env)
      if not out then
        return nil, lerr
      end
      for _, p in ipairs(out) do
        listed[p] = true
      end
    end
    return listed, nil
  end

  --- The raw hashes of `files` (`hash-object --no-filters`: the bytes as they are, with no
  --- conversion), in order. With `write`, the objects are written too (`-w`).
  local function raw_hashes(files, write)
    local hashes = {}
    for _, r in ipairs(M.arg_ranges(files)) do
      local first, last = r[1], r[2]
      local args = { "hash-object", "--no-filters", "--" }
      if write then
        table.insert(args, 2, "-w")
      end
      for i = first, last do
        args[#args + 1] = files[i]
      end
      local out, herr = run(args)
      if not out then
        return nil, herr
      end
      local n = #hashes
      for h in out:gmatch("%x+") do
        hashes[#hashes + 1] = h
      end
      if #hashes - n ~= last - first + 1 then
        return nil, "git hash-object gave " .. (#hashes - n) .. " hashes for " .. (last - first + 1) .. " files"
      end
    end
    return hashes, nil
  end

  --- Take back what an unfinished run's checkout created: each recorded path (see
  --- `M.DISCARD_RECORD`) that is untracked here and holds exactly the recorded blob is tracked
  --- again, so it goes into the snapshot and git may replace or remove it. "Exactly" means the
  --- bytes are the blob itself, the only evidence of a checkout's output that doesn't depend
  --- on when or how it was rendered: for a symlink, its target hashes to the blob; for a file,
  --- its raw bytes (`hash-object --no-filters`) do. Then nothing can be lost, since git already
  --- has those exact bytes. A file the checkout converted (eol, `ident`, a smudge filter,
  --- `working-tree-encoding`) never matches, nor does a half-written one or one edited since:
  --- which is the run's and which the user's only the user can tell, so the run fails, naming
  --- it, with nothing changed. The executable bit is not content and isn't compared; the entry
  --- gets the recorded mode. A file enters the index with no conversion: its object is written
  --- from the raw bytes (`hash-object -w --no-filters`, which must give the blob again) and
  --- staged by id (`update-index --cacheinfo`), so no clean filter runs on it.
  --- Returns the set of paths taken back.
  local function take_back(entries)
    local taken = {}
    if #entries == 0 then
      return taken, nil
    end
    local want, paths = {}, {}
    for _, e in ipairs(entries) do
      if not want[e.path] then
        want[e.path] = {}
        paths[#paths + 1] = e.path
      end
      want[e.path][#want[e.path] + 1] = e
    end
    local listed, lerr = others(paths)
    if not listed then
      return nil, lerr
    end
    local present = {}
    for _, p in ipairs(paths) do
      if listed[p] then
        present[#present + 1] = p
      end
    end
    if #present == 0 then
      return taken, nil
    end
    -- What kind each is, and a symlink's target as a blob: hashed as `git add` would (with
    -- lstat), in an index of their own.
    local probe = { GIT_INDEX_FILE = Util.join(private, "probe") }
    local hok, herr = batched({ "update-index", "--add", "--" }, present, probe)
    if not hok then
      return nil, herr
    end
    local staged, serr = list_z(dir, { "ls-files", "--stage", "-z" }, Util.tbl_deep_extend("force", env, probe))
    if not staged then
      return nil, serr
    end
    local own, files, own_files = {}, {}, {}
    for _, item in ipairs(staged) do
      local mode, blob, path = item:match("^(%d+) (%x+) %d+\t(.*)$")
      if mode == "120000" then
        for _, e in ipairs(want[path] or {}) do
          if e.mode == "120000" and e.blob == blob and not taken[path] then
            taken[path] = true
            own[#own + 1] = path
          end
        end
      elseif mode then
        files[#files + 1] = path
      end
    end
    if #files > 0 then
      local hashes, rerr = raw_hashes(files)
      if not hashes then
        return nil, rerr
      end
      for i, path in ipairs(files) do
        for _, e in ipairs(want[path]) do
          if e.mode ~= "120000" and e.blob == hashes[i] and not taken[path] then
            taken[path] = true
            own_files[#own_files + 1] = e
          end
        end
      end
    end
    local unproven = {}
    for _, p in ipairs(present) do
      if not taken[p] then
        unproven[#unproven + 1] = p
      end
    end
    if #unproven > 0 then
      return nil,
        ("Can't finish the unfinished forced update in %s: %s %s where it wrote, but it can't be shown to hold what it wrote (changed since?); move %s out of the plugin and retry (nothing changed)"):format(
          dir,
          table.concat(unproven, ", "),
          #unproven == 1 and "is a file" or "are files",
          #unproven == 1 and "it" or "them"
        )
    end
    if #own > 0 then
      -- A symlink's target goes in as it is: no conversion applies to it.
      local ok2, aerr = batched({ "update-index", "--add", "--" }, own)
      if not ok2 then
        return nil, aerr
      end
    end
    if #own_files > 0 then
      local fpaths = {}
      for i, e in ipairs(own_files) do
        fpaths[i] = e.path
      end
      local written, werr = raw_hashes(fpaths, true)
      if not written then
        return nil, werr
      end
      local infos = {}
      for i, e in ipairs(own_files) do
        if written[i] ~= e.blob then
          return nil,
            ("Can't finish the unfinished forced update in %s: %s changed while it was being taken back; retry (nothing changed)"):format(
              dir,
              e.path
            )
        end
        infos[i] = e.mode .. "," .. e.blob .. "," .. e.path
      end
      -- Batched like the paths: one `--cacheinfo` per entry.
      for _, r in ipairs(M.arg_ranges(infos, #"--cacheinfo" + 3)) do
        local args = { "update-index", "--add" }
        for i = r[1], r[2] do
          args[#args + 1] = "--cacheinfo"
          args[#args + 1] = infos[i]
        end
        local ok3, uerr = run(args)
        if not ok3 then
          return nil, uerr
        end
      end
    end
    return taken, nil
  end

  -- What was staged, kept as the second parent of the saved commit (as `git stash` does), so a
  -- file staged one way and edited another way keeps both versions. An index with unmerged
  -- entries (a merge, rebase, or `stash pop` stopped at a conflict) has no tree to keep, and
  -- discarding it would throw away the conflict and its resolution so far: refuse.
  local staged, serr = run({ "write-tree" })
  if not staged then
    local unmerged = run({ "ls-files", "--unmerged" })
    if unmerged and unmerged ~= "" then
      return false,
        "Can't discard local changes: the index has unresolved conflicts (finish or abort the merge in "
          .. dir
          .. "; nothing changed)"
    end
    return false, "Can't discard local changes: could not save what was staged (nothing changed): " .. tostring(serr)
  end
  -- Unstage files HEAD doesn't track (staged as new, or intent-to-add), so that below they are
  -- untracked and git protects them like any other untracked file.
  -- (`--ita-visible-in-index` lists `git add -N` entries, which a plain `diff --cached` hides.)
  local added, lerr = list_z(dir, {
    "diff-index",
    "--cached",
    "--name-only",
    "-z",
    "--no-renames",
    "--ita-visible-in-index",
    "--diff-filter=A",
    head,
    "--",
  }, env)
  if not added then
    return false, lerr
  end
  local out
  if #added > 0 then
    out, err = batched({ "--literal-pathspecs", "rm", "--cached", "--quiet", "--force", "--" }, added)
    if not out then
      return false, err
    end
  end
  -- Stage every tracked change and commit the result. From that commit, git sees the move to
  -- `target` as a clean switch, which it refuses when an untracked or ignored file is in the way.
  out, err = run({ "add", "--update" })
  if not out then
    return false, err
  end
  local taken_back
  taken_back, err = take_back(pending and pending.new or {})
  if not taken_back then
    return false, err
  end
  local tree
  tree, err = run({ "write-tree" })
  if not tree then
    return false, err
  end
  local index_commit
  index_commit, err = run({
    "commit-tree",
    "--no-gpg-sign",
    "-p",
    head,
    "-m",
    "clutch.rex: staged changes discarded by force",
    staged,
  }, DISCARD_IDENTITY)
  if not index_commit then
    return false, "Can't discard local changes: could not save what was staged (nothing changed): " .. tostring(err)
  end
  local saved
  saved, err = run({
    "commit-tree",
    "--no-gpg-sign",
    "-p",
    head,
    "-p",
    index_commit,
    "-m",
    "clutch.rex: local changes discarded by force",
    tree,
  }, DISCARD_IDENTITY)
  if not saved then
    return false, err
  end
  local saved_head
  saved_head, err = run({ "update-ref", "--no-deref", "HEAD", saved })
  if not saved_head then
    return false, err
  end
  local res, rerr = M.exec(
    { "update-ref", "--create-reflog", "-m", "clutch.rex: discard", M.DISCARDED_REF, saved },
    { cwd = dir }
  )
  if not res or not res.ok then
    return false, exec_error(res, rerr, "git update-ref")
  end

  -- The paths the checkout may create, and which of them it could create from nothing: those
  -- with nothing untracked or ignored at or below them now. Git refuses the checkout when
  -- anything is in the way, so afterwards a file at one of those is the checkout's. A path
  -- taken back above was created from nothing by an earlier run (the real index still doesn't
  -- track it), so what this checkout writes there counts too, also where it changes the file.
  local raw
  raw, err = list_z(dir, { "diff-tree", "-r", "-z", "--no-renames", "--diff-filter=AMT", saved, target }, env)
  if not raw then
    return false, err
  end
  local adds, add_paths = {}, {}
  for i = 1, #raw - 1, 2 do
    local mode, blob, status = raw[i]:match("^:%d+ (%d+) %x+ (%x+) (%u)$")
    local path = raw[i + 1]
    if mode and mode ~= "160000" and (status == "A" or taken_back[path]) then
      adds[#adds + 1] = { mode = mode, blob = blob, path = path }
      add_paths[#add_paths + 1] = path
    end
  end
  local taken
  taken, err = others(add_paths)
  if not taken then
    return false, err
  end
  local occupied = {}
  for p in pairs(taken) do
    local cur = p:gsub("/$", "")
    while cur ~= "" do
      occupied[cur] = true
      cur = cur:match("^(.*)/[^/]*$") or ""
    end
  end
  local fresh, fresh_paths = {}, {}
  for _, e in ipairs(adds) do
    if not occupied[e.path] then
      fresh[#fresh + 1] = e
      fresh_paths[#fresh_paths + 1] = e.path
    end
  end

  -- From here files may change: record that first, keeping what an earlier run recorded.
  local lines, seen = {}, {}
  local function line(l)
    if not seen[l] then
      seen[l] = true
      lines[#lines + 1] = l
    end
  end
  for _, t in ipairs(pending and pending.targets or {}) do
    line("target " .. t)
  end
  line("target " .. target)
  for _, s in ipairs(pending and pending.saved or {}) do
    line("saved " .. s)
  end
  line("saved " .. saved)
  for _, list in ipairs({ pending and pending.new or {}, fresh }) do
    for _, e in ipairs(list) do
      line(("new %s %s %s"):format(e.mode, e.blob, to_hex(e.path)))
    end
  end
  -- From the record on, files may have changed: an error raised after this says so. Written
  -- into `.git` as it is (no directory created), so a checkout another process removed in the
  -- meantime stays removed.
  Oplock.ensure()
  st.changing = true
  ok, err = Fs.write_in_dir(discard_record(dir), table.concat(lines, "\n") .. "\n", Oplock.ensure)
  if not ok then
    return fs_fail(err)
  end
  -- Git objects are local. A smudge filter such as Git LFS can still
  -- need the selected URL before we change the checkout's own origin.
  local checkout = { "checkout", "--quiet", "--no-overwrite-ignore", "--no-recurse-submodules", "--detach", target }
  if opts.source_url then
    checkout = Util.list_extend(origin_flags(opts.source_url), checkout)
  end
  out, err = run(checkout, opts.source_url and offline_env() or nil)
  if not out then
    -- Git checks everything before it writes a file, so a refusal changes nothing. Any other
    -- failure may have changed tracked files, or created some of the paths it could create
    -- from nothing. A file that was already at such a path made the checkout refuse instead,
    -- so it can't be mistaken for one the checkout wrote.
    -- (A checkout stopped after it wrote its index leaves the files matching that index.)
    local same = run({ "diff", "--quiet", "--no-ext-diff", "--no-textconv", "--ignore-submodules" })
    local same_index = run({ "diff-index", "--cached", "--quiet", "--ignore-submodules", saved, "--" })
    local written = others(fresh_paths)
    local any = written == nil
    for _, p in ipairs(written and fresh_paths or {}) do
      -- Only reached when `written` isn't nil.
      ---@cast written -?
      any = any or written[p] == true
    end
    if same == nil and same_index ~= nil and not any then
      -- Files this run took back hold the recorded blobs' bytes, but a clean filter maps those
      -- bytes to something else, so git sees them as changed and refuses (nothing changed).
      local differ =
        list_z(dir, { "diff", "--name-only", "-z", "--no-ext-diff", "--no-textconv", "--ignore-submodules" }, env)
      local only_taken = differ ~= nil and #differ > 0
      for _, p in ipairs(differ or {}) do
        only_taken = only_taken and taken_back[p] == true
      end
      if only_taken then
        ---@cast differ -?
        return false,
          ("Can't finish the unfinished forced update in %s: %s %s exactly what an earlier run checked out, but %s clean filter changes %s, so git won't replace %s; move %s out of the plugin and retry (still held back)"):format(
            dir,
            table.concat(differ, ", "),
            #differ == 1 and "holds" or "hold",
            #differ == 1 and "its" or "their",
            #differ == 1 and "it" or "them",
            #differ == 1 and "it" or "them",
            #differ == 1 and "it" or "them"
          ),
          true
      end
    end
    if same == nil or same_index == nil or any then
      return false,
        "The checkout stopped partway ("
          .. tostring(err)
          .. "); the plugin is held back until a forced update or restore finishes it",
        true
    end
    -- Nothing changed: put the record back as it was.
    local rok, rerr2
    Oplock.ensure()
    if pending then
      rok, rerr2 = Fs.write_in_dir(discard_record(dir), pending.raw, Oplock.ensure)
    else
      rok, rerr2 = M.finish_discard(dir)
    end
    if not rok then
      -- The user's files are untouched, but the record is still there and holds the plugin back.
      local left = Fs.present(discard_record(dir))
      return false,
        "Local files are in the way (nothing changed; move them and retry): " .. tostring(err) .. "; " .. tostring(
          rerr2
        ) .. ((left and not tostring(rerr2):find(M.RECORD_LEFT, 1, true)) and ("; " .. M.RECORD_LEFT) or "")
    end
    return false, "Local files are in the way (nothing changed; move them and retry): " .. tostring(err)
  end
  -- Publish the new index while the lock still holds this run's claim. Git publishes its own
  -- through the lock file (it holds the new index); here the claim stays in `index.lock` and the
  -- new index is renamed straight onto `index`, which is just as atomic for a reader, and no
  -- writer gets in while the claim is there. So `index.lock` is this run's claim until cleanup
  -- removes it, and cleanup never removes one that isn't (a lock someone else put there after
  -- ours was removed). An operation that lost the operation lock stops here (`Oplock.ensure`
  -- raises): the record stays, so the plugin is held back until a forced run finishes.
  Oplock.ensure()
  if Fs.read_file(lock) ~= lock_claim(st.token) then
    return false,
      "Can't update "
        .. Util.join(gitdir, "index")
        .. ": "
        .. lock
        .. " is no longer this run's (another git process took it)",
      true
  end
  local rok, rename_err = os.rename(private_index, Util.join(gitdir, "index"))
  if not rok then
    return false, "Can't update " .. Util.join(gitdir, "index") .. ": " .. tostring(rename_err), true
  end
  if not opts.keep_record then
    ok, err = M.finish_discard(dir)
    if not ok then
      return false, err, true
    end
  end
  return true, nil, true
end

--- Discard uncommitted changes to tracked files, staged or not, and put the working tree at
--- `commit` (HEAD by default). HEAD itself doesn't move: the caller's checkout does that next
--- and finds nothing left to change. Untracked and ignored files, and files staged as new
--- (also with `git add -N`), are never deleted or overwritten: staged new files become
--- untracked, and when any such file is in the way, git refuses and nothing changes at all.
--- An index with unresolved conflicts is refused too, with nothing changed.
---
--- Git does the protecting, so it covers everything git knows about, including what a
--- path-by-path comparison misses (names that differ only by case where `core.ignorecase` is
--- set, files below a path that becomes a file). The work happens in a private git directory
--- in `.git` (one per run) that shares the repo's objects and refs through `commondir`, as a
--- linked worktree does. Its index starts as a copy of the repo's and its HEAD is a commit of
--- the tracked changes, so a normal `checkout --no-overwrite-ignore` from there to `commit` is
--- the discard. The commit of the changes is kept in `M.DISCARDED_REF`, with what was staged as
--- its second parent; both are saved before any file changes, or nothing changes.
---
--- It is a transaction around the repo's index; docs/decisions.md 19 lists the invariants it
--- keeps at each step. The index is read in full (or the run stops with nothing changed)
--- under the index lock (`.git/index.lock`), which is taken before the index is copied and
--- holds this run's claim until the end: the new index is renamed straight onto `index`, so a
--- running git command (or a lock one left behind) stops this before any file changes, and no
--- git command changes the index in between. Whatever happens, an error raised because the
--- operation lock was lost included, the index lock is released only while it still holds this
--- run's claim, and this run's private directory is removed; such an error raised after files
--- may have changed is a `M.partial_error`. `M.DISCARD_RECORD` is written before the files
--- change and stays when anything after that fails, holding the plugin back. The next forced
--- run finishes the job: it takes back only paths a recorded checkout could have created from
--- nothing, and only when their raw bytes are the recorded blob, so git can replace them and
--- nothing is lost; a recorded path holding anything else (a file the checkout converted, too)
--- stops it with nothing changed, naming the path. Nothing it writes under `.git` creates a
--- missing directory, so a run whose checkout was removed meanwhile recreates nothing.
--- A checkout git refuses changes nothing, and then the record is put back as it was.
---
--- With `keep_record`, the record stays after success too: the caller's checkout moves HEAD
--- next and calls `M.finish_discard` when it has.
---@param dir string
---@param commit? string the commit the caller checks out next; defaults to HEAD
---@param opts? {keep_record?: boolean, source_url?: string}
---@return boolean ok
---@return string? err
---@return boolean? changed true when files may have changed (also on failure)
function M.discard_changes(dir, commit, opts)
  opts = opts or {}
  local gitdir = Util.join(dir, ".git")
  if not Fs.fast_file_exists(Util.join(gitdir, "HEAD")) then
    return false, "Can't discard local changes: " .. gitdir .. " is not a git directory"
  end
  local head = M.current_commit(dir)
  local target = commit and (M.is_full_sha(commit) and commit or M.rev_parse(dir, commit)) or head
  if not head or not target then
    return false, "Can't discard local changes: could not resolve " .. (head and tostring(commit) or "HEAD")
  end
  local token = unique_token()
  local st = { private = Util.join(gitdir, M.DISCARD_DIR .. "-" .. token), token = token }
  local ok, a, b, c = pcall(discard_locked, dir, gitdir, head, target, opts, st)
  -- Release only what this run owns: the index lock while it still holds this run's claim, and
  -- this run's private directory.
  local lock = Util.join(gitdir, "index.lock")
  if st.lock == "claim" and Fs.read_file(lock) == lock_claim(token) then
    os.remove(lock)
  end
  if st.made_private then
    Fs.rm_rf(st.private)
  end
  if not ok then
    if st.changing then
      error(M.partial_error(a, dir), 0)
    end
    error(a, 0)
  end
  return a, b, c
end

--- Name of the file in `.git` that marks a checkout whose submodules aren't set up for HEAD.
M.SUBMODULE_MARK = "clutch-submodules-incomplete"

--- Why a plugin with the mark is held back and not built.
M.SUBMODULES_INCOMPLETE = "its submodules are not set up for the checked-out commit"

---@param dir string
---@return string? path nil when `.git` isn't a directory
local function submodule_mark(dir)
  if M.git_kind(dir) == "dir" then
    return Util.join(dir, ".git", M.SUBMODULE_MARK)
  end
  return nil
end

--- Why a plugin whose ordinary checkout stopped partway is held back (the mark holds
--- `PARTIAL_MARK`): HEAD didn't move, but files or the index may have.
M.CHECKOUT_INCOMPLETE = "an update or restore stopped partway through its checkout, so its files may be half changed"
  .. " (run it again; if its files no longer match the target, with force=true)"

--- What the mark holds when an ordinary checkout stopped partway, as opposed to one whose
--- submodules aren't set up yet.
local PARTIAL_MARK = "checkout stopped partway"

--- Why a managed checkout whose `.git` can't be read is held back: whether a run left it half
--- changed can't be told.
M.GIT_UNREADABLE = "its git metadata can't be read, so whether an update left it half changed is unknown"

--- Why `plugin`'s checkout isn't complete, or nil when it is: a checkout may have moved HEAD
--- without setting up the plugin's submodules for it (it failed to set them up, or the run
--- stopped before it got that far, and no later `update_submodules` has finished the job), or a
--- forced discard didn't finish (`M.DISCARD_RECORD`). A mark or record that is there but can't
--- be read counts as there, and so does a `.git` that is there but can't be read (or isn't a
--- git directory or `gitdir:` file, `M.GIT_UNREADABLE`); the second result says why. A
--- `gitdir:` file has neither record nor mark, and no `.git` at all is not a checkout. Opens a
--- few files and starts no process, so the config load can use it.
---@param plugin table
---@return string? reason
---@return string? detail an I/O error reading `.git`, the record, or the mark
function M.incomplete_reason(plugin)
  if not plugin.dir then
    return nil
  end
  local kind, why = M.git_kind(plugin.dir)
  if kind == "broken" then
    return M.GIT_UNREADABLE, why
  elseif kind ~= "dir" then
    return nil
  end
  local present, err = Fs.present(discard_record(plugin.dir))
  if present then
    return M.DISCARD_INCOMPLETE, err and ("can't read the record: " .. err) or nil
  end
  local mark = Util.join(plugin.dir, ".git", M.SUBMODULE_MARK)
  present, err = Fs.present(mark)
  if present then
    if not err and (Fs.read_file(mark) or ""):sub(1, #PARTIAL_MARK) == PARTIAL_MARK then
      return M.CHECKOUT_INCOMPLETE, nil
    end
    return M.SUBMODULES_INCOMPLETE, err and ("can't read the mark: " .. err) or nil
  end
  return nil
end

--- Whether `plugin` must be held back and not built because its checkout isn't complete (see
--- `M.incomplete_reason`).
---@param plugin table
---@return boolean
function M.submodules_incomplete(plugin)
  return M.incomplete_reason(plugin) ~= nil
end

--- What a refused checkout says when the submodule mark it wrote couldn't be removed.
M.MARK_LEFT =
  "the submodule mark could not be removed, so the plugin stays held back until an update or restore finishes its submodules"

--- Remove the mark a refused checkout wrote. Returns false when it is still there afterwards
--- (the removal failed), which holds the plugin back at the next config load. Never removes it
--- once the operation lock is lost (second result true): the mark may be the current owner's.
---@param mark string
---@return boolean gone
---@return boolean? lost
local function drop_mark(mark)
  if not still_owner() then
    return false, true
  end
  os.remove(mark)
  return not Fs.present(mark), nil
end

--- Write the mark (see `M.submodules_incomplete`) unless it is there already.
---@param mark string
---@return boolean ok
---@return string? err
local function write_mark(mark)
  if Fs.present(mark) then
    return true, nil
  end
  Oplock.ensure()
  local ok, err = Fs.write_in_dir(mark, "HEAD may have moved; submodules not set up yet\n", Oplock.ensure)
  if not ok then
    return false, "Could not write " .. mark .. " (nothing changed): " .. tostring(err)
  end
  return true, nil
end

-- Only set origin/<branch> as the upstream if every mapping to that
-- destination names the selected branch. Unrelated mappings don't matter.
local function tracks_branch(dir, branch, upstream)
  local mappings, err = fetch_mappings(dir)
  if not mappings then
    return nil, err
  end
  local wanted = "refs/heads/" .. branch
  local found = false
  for spec in mappings:gmatch("[^%z]+") do
    if spec:sub(1, 1) == "^" and ref_capture(spec:sub(2), wanted) then
      return false
    end
    local src, dst = spec:match("^%+?([^:]+):(.+)$")
    local source = dst and mapped_ref(dst, src, upstream)
    if source then
      if source ~= wanted then
        return false
      end
      found = true
    end
  end
  return found
end

--- Make local `branch` track `ref` (`origin/<branch>`) when it doesn't already, as
--- `checkout -B <branch> origin/<branch>` does. A `ref` that is the branch itself (a local
--- branch with no remote one) needs nothing. With `missing_only`, a branch that already tracks
--- anything (`branch.<name>.merge` is set) is left alone: an update that changes nothing must
--- not rewrite tracking the user chose.
---@param dir string
---@param branch string
---@param ref string
---@param missing_only? boolean
---@return boolean ok
---@return string? err
function M.ensure_upstream(dir, branch, ref, missing_only)
  if ref == branch then
    return true, nil
  end
  if missing_only then
    local cfg, cerr = M.exec({ "config", "--get", "branch." .. branch .. ".merge" }, { cwd = dir })
    if cfg and cfg.ok and Util.trim(cfg.stdout) ~= "" then
      return true, nil
    end
    -- `git config --get` exits 1 when the key is unset; anything else is a failure to read.
    if not cfg or (not cfg.ok and cfg.code ~= 1) then
      return false, exec_error(cfg, cerr, "git config --get branch." .. branch .. ".merge")
    end
  end
  local upstream = "refs/remotes/" .. ref
  local res = M.exec({ "rev-parse", "--symbolic-full-name", branch .. "@{upstream}" }, { cwd = dir })
  if res and res.ok and Util.trim(res.stdout) == upstream then
    return true, nil
  end
  -- With a custom mapping, --set-upstream-to=origin/release could set
  -- branch.release.merge to refs/heads/other or fail after HEAD moved.
  local tracks, err = tracks_branch(dir, branch, upstream)
  if tracks == nil then
    return false, err
  end
  if not tracks then
    return true, nil
  end
  res, err = M.exec({ "branch", "--quiet", "--set-upstream-to=" .. upstream, branch }, { cwd = dir })
  if not res or not res.ok then
    return false, exec_error(res, err, "git branch --set-upstream-to")
  end
  return true, nil
end

--- Whether the index and the working tree of `dir` already hold commit `sha` (tracked files only;
--- submodules ignored), so a checkout to it would change no file.
---@param dir string
---@param sha string
---@return boolean
function M.at_commit(dir, sha)
  local idx = M.exec({ "diff-index", "--cached", "--quiet", "--ignore-submodules=none", sha, "--" }, { cwd = dir })
  if not idx or not idx.ok then
    return false
  end
  local wt = M.exec({ "diff", "--quiet", "--no-ext-diff", "--no-textconv", "--ignore-submodules" }, { cwd = dir })
  return wt ~= nil and wt.ok == true
end

-- On a sparse checkout, ask Git which added/type-changed paths it will
-- materialize. Both commands are read-only. The SHA and Git arguments stay
-- separate from the shell program, and paths pass directly through a NUL pipe.
-- Windows has no shell to pipe with: there the first command's output is handed to the
-- second as its standard input.
local function sparse_targets(dir, sha)
  local res
  Oplock.ensure()
  if Platform.windows then
    local list, check = { M.bin() }, { M.bin() }
    Util.list_extend(list, M.safe_flags())
    Util.list_extend(
      list,
      { "diff-index", "--cached", "-R", "--name-only", "--no-renames", "--diff-filter=AT", "-z", sha, "--" }
    )
    Util.list_extend(check, M.safe_flags())
    Util.list_extend(check, { "sparse-checkout", "check-rules", "-z" })
    local listed = Process.exec(list, { cwd = dir, env = GIT_ENV, timeout = 30 })
    if listed and listed.ok then
      res = Process.exec(check, { cwd = dir, env = GIT_ENV, timeout = 30, stdin = listed.stdout })
    end
  else
    local pipe = [[
      "$@" diff-index --cached -R --name-only --no-renames --diff-filter=AT -z "$0" -- |
        "$@" sparse-checkout check-rules -z
    ]]
    local argv = { "/bin/sh", "-c", pipe, sha, M.bin() }
    Util.list_extend(argv, M.safe_flags())
    res = Process.exec(argv, { cwd = dir, env = GIT_ENV, timeout = 30 })
  end
  local selected = {}
  if res and res.ok then
    for _, path in ipairs(split_z(res.stdout)) do
      selected[path] = true
    end
  end
  -- Git versions without check-rules leave the decision to the real, marked
  -- checkout. Guessing sparse membership could block an otherwise valid update.
  return selected
end

-- read-tree's dry run permits overwriting ignored files. Compare the target with
-- the current index (which can already be at the target on a retry). Look under
-- the affected roots so an ignored file in a leading directory is visible too.
local function ignored_obstruction(dir, sha)
  local raw, err =
    list_z(dir, { "diff-index", "--cached", "-R", "--raw", "--no-renames", "--diff-filter=AT", "-z", sha, "--" })
  if not raw or #raw == 0 then
    return nil, err
  end
  local config = M.exec({ "config", "--bool", "--get-regexp", "^core\\.(ignorecase|sparsecheckout)$" }, { cwd = dir })
  if not config or (not config.ok and config.code ~= 1) then
    return nil, "Could not read checkout settings in " .. dir
  end
  local icase = config.stdout:find("core.ignorecase true", 1, true)
  local sparse = config.stdout:find("core.sparsecheckout true", 1, true) and sparse_targets(dir, sha)
  local function key(path)
    return icase and path:lower() or path
  end
  local files, dirs, roots, seen = {}, {}, {}, {}
  for i = 1, #raw, 2 do
    local path = raw[i + 1]
    if not sparse or sparse[path] then
      local mode = raw[i]:match("^:%d+ (%d+)")
      local root = path:match("^[^/]+")
      if not seen[key(root)] then
        seen[key(root)] = true
        roots[#roots + 1] = (icase and ":(icase,literal)" or ":(literal)") .. root
      end
      path = key(path)
      if mode == "160000" then
        dirs[path] = true -- Git leaves an existing submodule directory in place.
      else
        files[path] = true
      end
      for parent in path:gmatch("()/") do
        dirs[path:sub(1, parent - 1)] = true
      end
    end
  end
  for _, range in ipairs(M.arg_ranges(roots)) do
    local args = { "ls-files", "--others", "--ignored", "--exclude-standard", "-z", "--" }
    for i = range[1], range[2] do
      args[#args + 1] = roots[i]
    end
    local paths, why = list_z(dir, args)
    if not paths then
      return nil, why
    end
    for _, path in ipairs(paths) do
      local name = key(path)
      if dirs[name] or files[name] then
        return path
      end
      for slash in name:gmatch("()/") do
        if files[name:sub(1, slash - 1)] then
          return path
        end
      end
    end
  end
end

-- Record every ordinary target until the checkout is reconciled. A failed checkout
-- can create even ignored files before Git writes its index.
local function begin_checkout(mark, sha)
  local previous, err = Fs.read_all(mark)
  if not previous then
    return false, err
  end
  local content = PARTIAL_MARK .. "\n"
  if previous:sub(1, #PARTIAL_MARK) == PARTIAL_MARK then
    content = previous
    if content == PARTIAL_MARK or content == PARTIAL_MARK .. "\n" then
      content = PARTIAL_MARK .. "\nunknown\n" -- Older mark without a recorded target.
    end
    if content:find("\n" .. sha .. "\n", 1, true) then
      return true
    end
  end
  Oplock.ensure()
  return Fs.write_in_dir(mark, content .. sha .. "\n", Oplock.ensure)
end

-- If a retry goes to a different revision, files from an abandoned target may
-- now be untracked, including ignored plugin/*.lua. Let the user preserve them
-- elsewhere before admitting the checkout. Git supplies the paths as NUL records.
local function check_abandoned_files(dir, mark, content, head)
  local function check(paths, use_glob)
    local args = { "ls-files", "--others", "-z", "--" }
    if not use_glob then
      table.insert(args, 1, "--literal-pathspecs")
    end
    Util.list_extend(args, paths)
    local others, why = list_z(dir, args)
    if not others then
      return false, why
    end
    if others[1] then
      return false,
        ("Held back: move %s out of %s and retry; it may be left by the unfinished checkout"):format(others[1], dir)
    end
    return true
  end
  local targets = content:sub(#PARTIAL_MARK + 2)
  if targets == "" then
    targets = "unknown\n"
  end
  for target in targets:gmatch("[^\n]+") do
    if target == "unknown" then
      -- Without a recorded revision, protect all untracked Lua, including ignored
      -- startup and metadata files. Other build products can stay.
      local ok, why = check({ ":(glob,icase)**/*.lua" }, true)
      if not ok then
        return false, why
      end
    elseif not M.is_full_sha(target) then
      return false, "Invalid checkout target in " .. mark
    elseif target ~= head then
      local paths, why = list_z(
        dir,
        { "diff-tree", "--no-commit-id", "--no-renames", "--diff-filter=DT", "--name-only", "-r", "-z", target, head }
      )
      if not paths then
        return false,
          (
            "Could not compare unfinished checkout %s with HEAD in %s. Restore access to that commit "
            .. "or move the checkout aside and reinstall. Git reported %s"
          ):format(target, dir, tostring(why))
      end
      for _, range in ipairs(M.arg_ranges(paths)) do
        local batch = {}
        for i = range[1], range[2] do
          batch[#batch + 1] = paths[i]
        end
        local ok, problem = check(batch)
        if not ok then
          return false, problem
        end
      end
    end
  end
  return true
end

--- Checkout the resolved target for an already-cloned plugin.
---
--- Uncommitted changes to tracked files stop the checkout unless `force` is set; then they are
--- discarded first (`discard_changes`). Untracked and ignored files are never removed or
--- overwritten: git refuses a checkout with one in the way, and with `force` it refuses the
--- discard itself, so nothing changes. `fresh` is for a new clone with nothing to lose (a
--- staging directory) and skips the checks.
---
--- Before changing files in a checkout with a .git directory, persist its hold-back marker.
--- Ordinary checkouts record their target even when submodules are disabled. It stays until
--- `update_submodules` succeeds, so a run that dies after the checkout leaves the plugin held
--- back and a later update or restore finishes the job. Only a refusal before dispatch can
--- remove this run's mark.
---
--- While a forced discard is unfinished (`M.DISCARD_RECORD`), only a forced checkout runs: the
--- files may hold some of the discard's changes, which only a forced run takes back.
---
--- The target is resolved to a commit once, before anything changes, and every step uses that
--- commit (a branch is put at it with `checkout -B <branch> <commit>`, then set to track the
--- remote branch), so a fetch in between can't move the checkout past what the caller checked.
--- HEAD must be at that commit before the discard record is removed.
---
--- When the checkout itself succeeds but setting up submodules fails, this returns false with
--- `moved` true: HEAD is at the target and the caller must report a change as well as the
--- failure. A forced checkout that fails after its discard started changing files returns
--- false with `changed` true (HEAD didn't move, but the plugin is held back); the caller must
--- report that too. An error raised (the operation lock was lost) after files may have changed
--- is raised as `M.partial_error`, naming the plugin.
---@param plugin table
---@param target ClutchGitTarget
---@param opts? {force?: boolean, fresh?: boolean, before_write?: fun()}
---@return boolean ok
---@return string? err
---@return boolean? moved
---@return boolean? changed true when files may have changed (always when `moved`), or when
--- only the submodule mark this run wrote is left (see the fifth result)
---@return boolean? mark_only true when nothing changed but the mark this run wrote couldn't be
--- removed: the plugin is held back at the next load, so the caller must report a change, but
--- no file changed (review 9)
function M.checkout(plugin, target, opts)
  opts = opts or {}
  local dir = plugin.dir
  local discard = false
  local sha
  if not opts.fresh then
    local pending, perr = M.discard_pending(dir)
    if pending and not opts.force then
      return false, "Held back: " .. M.DISCARD_INCOMPLETE .. (perr and ("; can't read the record: " .. perr) or "")
    end
    local info = M.info(dir)
    if info and (info.dirty or pending) then
      if opts.force then
        discard = true
      else
        -- An ordinary checkout that stopped after writing the index and the files (a ref it
        -- couldn't move, say) leaves them at the target with HEAD behind. Then the checkout
        -- changes no file, so it may finish without force; any other change stops it.
        sha = target.commit or M.rev_parse(dir, target.ref)
        local held = M.incomplete_reason(plugin) == M.CHECKOUT_INCOMPLETE
        if not (held and sha and M.at_commit(dir, sha)) then
          return false,
            "Working tree has uncommitted changes (skipping checkout)"
              .. (held and ("; held back: " .. M.CHECKOUT_INCOMPLETE) or "")
        end
      end
    end
  end
  sha = sha or target.commit or M.rev_parse(dir, target.ref)
  if not sha then
    return false, "Could not resolve " .. tostring(target.ref) .. " (nothing changed)"
  end

  -- The mark holds the plugin back while the checkout is unfinished, whether or not the plugin
  -- sets `submodules = false` (`update_submodules` removes it at the end either way).
  local mark = submodule_mark(dir)
  -- If changing origin fails after HEAD moves, the lockfile writer and
  -- the loader must still be able to recognize an unfinished checkout.
  if target.source and not mark then
    return false, "Changing sources while moving HEAD requires a checkout with a .git directory"
  end
  local new_mark = mark ~= nil and not Fs.present(mark)
  if new_mark then
    ---@cast mark -?
    local ok, err = write_mark(mark)
    if not ok then
      return false, err
    end
  end
  -- HEAD before anything changes, to tell whether a failed checkout moved it.
  local info_head = M.current_commit(dir)
  -- `changed`: files may have changed; then a failure keeps the mark, and is reported as a
  -- change. `moved`: HEAD has moved.
  local st = { changed = false, moved = false }
  local function refused(err)
    if new_mark and not st.changed then
      ---@cast mark -?
      -- Only while this run still owns the operation: otherwise the error path leaves it.
      Oplock.ensure()
      if not drop_mark(mark) then
        return false, tostring(err) .. "; " .. M.MARK_LEFT, nil, true, true
      end
    end
    return false, err, nil, st.changed or nil
  end

  local function body()
    if discard then
      -- Its record stays until HEAD has moved too, holding the plugin back if this run stops.
      if opts.before_write then
        opts.before_write()
      end
      local ok, err, dchanged = M.discard_changes(dir, sha, {
        keep_record = true,
        source_url = target.source and plugin.url or nil,
      })
      st.changed = dchanged == true
      if not ok then
        return refused(err)
      end
      -- The index and the files are at the target now, but HEAD isn't. A checkout from there
      -- isn't reliable: where a directory at HEAD became a file, git with `core.ignorecase`
      -- unset (Linux, case-sensitive macOS volumes) calls the target's file untracked and
      -- refuses. So detach HEAD at the target first, touching nothing else; the checkout below
      -- then only sets up the branch. If the run stops in between, the record still holds the
      -- plugin back, and the next forced run comes back here (see apply_update).
      local res, rerr = M.exec({ "update-ref", "--no-deref", "-m", "clutch.rex: discard", "HEAD", sha }, { cwd = dir })
      if not res or not res.ok then
        return refused(exec_error(res, rerr, "git update-ref HEAD"))
      end
      st.moved = true
    end

    -- `checkout` refuses to overwrite untracked files but by default overwrites ignored ones.
    local args = { "checkout", "--no-overwrite-ignore", "--no-recurse-submodules" }
    local branch
    if target.kind == "branch" then
      branch = target.branch or M.get_branch(plugin)
      -- Put the local branch at the commit resolved above; it tracks the remote branch below.
      Util.list_extend(args, { "-B", branch, sha })
    else
      Util.list_extend(args, { "--detach", sha })
    end
    if not discard then
      -- A failed dry run cannot have written files. Once we dispatch checkout,
      -- leave its durable marker on every failure, including timeout or lock loss.
      -- A fresh clone has no HEAD to move from when the remote's names a branch that is gone.
      local trees = (opts.fresh and not info_head) and { sha } or { "HEAD", sha }
      local probe, why = M.exec(Util.list_extend({ "read-tree", "--dry-run", "-u", "-m" }, trees), {
        cwd = dir,
        env = target.source and offline_env() or nil,
      })
      if not probe or not probe.ok then
        return refused(exec_error(probe, why, "git read-tree"))
      end
      local blocker, problem = ignored_obstruction(dir, sha)
      if blocker or problem then
        return refused(problem or ("An ignored file would be overwritten by checkout: " .. blocker))
      end
      if mark then
        local ok, merr = begin_checkout(mark, sha)
        if not ok then
          return refused("Could not record checkout target: " .. tostring(merr))
        end
      end
      if opts.before_write then
        opts.before_write()
      end
      st.changed = true
    end
    if target.source then
      -- Let filters see the selected source without changing origin on disk.
      args = Util.list_extend(origin_flags(plugin.url), args)
    end
    local res, err = M.exec(args, { cwd = dir, env = target.source and offline_env() or nil })
    if not res or not res.ok then
      err = exec_error(res, err, "git checkout")
      local now = M.current_commit(dir)
      return false, "The checkout stopped partway: " .. err, st.moved or (now and info_head and now ~= info_head), true
    end
    -- HEAD has moved: from here on a failure is reported with `moved`.
    st.moved = true
    local now = M.current_commit(dir)
    if now ~= sha then
      return false,
        ("The checkout left HEAD at %s instead of %s. The plugin is held back until recovery finishes"):format(
          tostring(now),
          sha
        ),
        true,
        true
    end
    if target.source then
      local ok, source_err = M.adopt_source(plugin, target.source)
      if not ok then
        return false, source_err, true, true
      end
    end
    if branch then
      -- What `checkout -B <branch> origin/<branch>` would have set up. Before the record goes:
      -- a run that stops here leaves the plugin held back, and the forced retry comes back
      -- through this checkout (see apply_update), which sets it up.
      local uok, uerr = M.ensure_upstream(dir, branch, target.ref)
      if not uok then
        return false, uerr, true, true
      end
    end
    -- HEAD, the index, and the files agree, so an unfinished discard is done.
    local fok, ferr = M.finish_discard(dir)
    if not fok then
      return false, ferr, true, true
    end
    local sok, serr = M.update_submodules(plugin, sha)
    if not sok then
      return false, serr, true, true
    end
    return true, nil
  end

  local done, a, b, c, d, e = pcall(body)
  if not done then
    -- An error (the operation lock was lost). When files may have changed, say so, so the
    -- caller still reports the change and reloads; otherwise, without a record, no file
    -- changed, and the mark this run wrote goes.
    if st.changed or st.moved or M.partially_changed(a) then
      error(M.partial_error(a, dir, plugin.name), 0)
    end
    if new_mark and not Fs.present(discard_record(dir)) then
      ---@cast mark -?
      local gone, lost = drop_mark(mark)
      if lost then
        -- No longer this operation's: the mark may be the current owner's. Left as it is, it
        -- holds the plugin back until an update or restore finishes.
        error(tostring(a) .. " (the submodule mark was left for the operation's current owner)", 0)
      elseif not gone then
        -- The mark stays and holds the plugin back: a change the caller must report.
        error(M.partial_error(a, dir, plugin.name, { partial = false, list = "marked" }), 0)
      end
    end
    error(a, 0)
  end
  return a, b, c, d, e
end

--- Set up the submodules HEAD records (`submodule update --init --recursive`), when the plugin
--- has any and `submodules` isn't false. The mark in `.git` (`M.SUBMODULE_MARK`) is written
--- first, if it isn't there yet, and removed only when this succeeds, so an update or restore
--- that finds HEAD already at its target still finishes the job. A mark that can't be written
--- fails this before anything runs, and one that can't be removed fails it after.
---@param plugin table
---@param checked_out? string commit this call to Git.checkout just successfully checked out and verified
---@return boolean ok
---@return string? err
function M.update_submodules(plugin, checked_out)
  local dir = plugin.dir
  if M.discard_pending(dir) then
    return false, "Not setting up submodules: " .. M.DISCARD_INCOMPLETE
  end
  local mark = submodule_mark(dir)
  local content
  if mark then
    local err, missing
    content, err, missing = Fs.read_all(mark)
    if not content and not missing then
      return false, err
    end
  end
  if content and content:sub(1, #PARTIAL_MARK) == PARTIAL_MARK then
    -- `content` is only read from the mark.
    ---@cast mark -?
    -- An ordinary checkout stopped partway: the mark goes only once the files and the index
    -- are at HEAD again (a later checkout, or a forced discard, puts them there).
    local head = M.current_commit(dir)
    if not head or (checked_out ~= head and not M.at_commit(dir, head)) then
      return false, "Held back: " .. M.CHECKOUT_INCOMPLETE
    end
    local ok, err = check_abandoned_files(dir, mark, content, head)
    if not ok then
      return false, err
    end
    -- Checkout is complete. A later failure now concerns submodule setup only.
    if plugin.submodules ~= false and Fs.fast_file_exists(Util.join(dir, ".gitmodules")) then
      Oplock.ensure()
      ok, err = Fs.write_in_dir(mark, "HEAD may have moved; submodules not set up yet\n", Oplock.ensure)
      if not ok then
        return false, err
      end
    end
  end
  if plugin.submodules == false or not Fs.fast_file_exists(Util.join(dir, ".gitmodules")) then
    if mark then
      Oplock.ensure()
      return remove_file(mark)
    end
    return true, nil
  end
  if mark then
    local ok, err = write_mark(mark)
    if not ok then
      return false, err
    end
  end
  local res, err = M.exec({ "submodule", "update", "--init", "--recursive" }, { cwd = dir })
  if not res or not res.ok then
    return false, err or (res and Util.trim(res.stderr)) or "git submodule update failed"
  end
  if mark then
    -- A mark that stays holds the plugin back, so this hasn't finished until it is gone.
    Oplock.ensure()
    return remove_file(mark)
  end
  return true, nil
end

--- Fetch a single plugin synchronously.
---@param plugin table
---@param refspecs? string[]
---@param private? boolean Stage refs without automatic public imports
---@return boolean ok
---@return string? err
function M.fetch(plugin, refspecs, private)
  local res, err = Process.exec(M.fetch_argv(plugin, refspecs, private), {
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
---@return string? error
function M.log(dir, extra_args)
  if not M.is_repo(dir) then
    return {}, "checkout no longer available"
  end
  -- A history listing has no need to run a signature verifier chosen by the repository.
  local args = { "-c", "log.showSignature=false", "log", "--format=%H%x1f%h%x1f%ci%x1f%an%x1f%s" }
  local log_args = extra_args or Config.options.git.log or { "-8" }
  for _, a in ipairs(log_args) do
    args[#args + 1] = a
  end
  -- The Windows pane can inherit a different Git environment from the server.
  local env
  if Platform.windows then
    env = {
      GIT_DIR = false,
      GIT_WORK_TREE = false,
      GIT_COMMON_DIR = false,
      GIT_CONFIG_COUNT = false,
      GIT_CONFIG_PARAMETERS = false,
    }
  end
  local res, err = M.exec(args, { cwd = dir, timeout = 10, env = env })
  if not res or not res.ok then
    return {}, exec_error(res, err, "git log")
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
  return entries, nil
end

--- The action returns only the commits. The local viewer can also show per-checkout errors.
---@param repos {name: string, dir: string}[]
---@param limit? number
---@return table<string, table[]> logs
---@return table<string, string> errors
function M.logs(repos, limit)
  local extra = limit and { "-" .. tostring(limit) } or nil
  local logs, errors = {}, {}
  for _, repo in ipairs(repos) do
    logs[repo.name], errors[repo.name] = M.log(repo.dir, extra)
  end
  return logs, errors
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
