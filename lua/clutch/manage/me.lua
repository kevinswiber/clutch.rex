-- clutch.rex managing its own checkout (`Config.me`), the way lazy.nvim manages itself.
--
-- clutch.rex is an implicit entry named "clutch.rex" (see `Spec:me_plugin()` in core/spec.lua).
-- It is never loaded, installed, or cleaned like a plugin; update, check, restore, verify, status,
-- and the lockfile include it, but only when it is safe to change: a git checkout directly under
-- the plugin root (where the bootstrap clones it) with no local changes. Anything else, such as a
-- development checkout picked with REX_CLUTCH_PATH, is reported as skipped and left alone.
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Oplock = require("clutch.manage.oplock")
local Util = require("clutch.core.util")

---@class ClutchManageMe
local M = {}

--- Which plugins an operation covers.
---@class ClutchPluginSelection
---@field plugins? string[]|string names; nil selects every plugin

M.NAME = "clutch.rex"

--- Every clutch.rex module a running operation may use. `preload()` requires them all before
--- clutch.rex changes its own checkout, so a run never mixes old and new code. (types.lua is
--- annotations only and bootstrap.lua runs before clutch.rex is set up; neither is listed.)
M.MODULES = {
  "clutch",
  "clutch.actions",
  "clutch.desktop",
  "clutch.host",
  "clutch.pane",
  "clutch.report",
  "clutch.review",
  "clutch.script",
  "clutch.ui",
  "clutch.watch",
  "clutch.core.config",
  "clutch.core.explicit",
  "clutch.core.fs",
  "clutch.core.handlers",
  "clutch.core.loader",
  "clutch.core.manifest",
  "clutch.core.native",
  "clutch.core.platform",
  "clutch.core.process",
  "clutch.core.sha256",
  "clutch.core.source",
  "clutch.core.spec",
  "clutch.core.strict",
  "clutch.core.util",
  "clutch.core.win",
  "clutch.manage",
  "clutch.manage.approval",
  "clutch.manage.builds",
  "clutch.manage.git",
  "clutch.manage.job",
  "clutch.manage.lock",
  "clutch.manage.me",
  "clutch.manage.oplock",
  "clutch.manage.preview",
  "clutch.manage.progress",
  "clutch.manage.revision",
  "clutch.manage.runner",
  "clutch.manage.semver",
  "clutch.manage.shell",
  "clutch.manage.state",
}

--- Load every module in `MODULES` now, before the checkout they come from changes.
function M.preload()
  for _, name in ipairs(M.MODULES) do
    require(name)
  end
end

--- clutch.rex's own entry, or nil.
---@return table?
function M.get()
  return Config.me_plugin
end

--- clutch.rex's entry when `opts.plugins` selects it (no filter selects everything).
---@param opts? ClutchPluginSelection
---@return table?
function M.selected(opts)
  local me = Config.me_plugin
  if not me then
    return nil
  end
  local wanted = opts and opts.plugins
  if wanted == nil then
    return me
  end
  if type(wanted) == "string" then
    return wanted == M.NAME and me or nil
  end
  for _, name in ipairs(wanted) do
    if name == M.NAME then
      return me
    end
  end
  return nil
end

--- Whether clutch.rex lives where the bootstrap puts it: a git checkout directly under the
--- plugin root. Cheap; no git commands.
---@param me table
---@return boolean ok
---@return string? reason
function M.in_place(me)
  local dir = me and me.dir
  if not dir or dir == "" then
    return false, "its directory is unknown"
  end
  if Util.dirname(dir) ~= Config.options.root then
    return false,
      ("%s is not in the plugin root %s (a development checkout, e.g. REX_CLUTCH_PATH); update it with git yourself"):format(
        dir,
        Config.options.root
      )
  end
  if not Git.is_repo(dir) then
    return false, dir .. " is not a git checkout"
  end
  return true, nil
end

--- Whether clutch.rex may be changed now: in the plugin root (see `in_place`), with no local
--- changes or untracked files.
---@param me table
---@return boolean ok
---@return string? reason
---@return string? kind "location" or "dirty"
function M.manageable(me)
  if Config.options.security.require_revision_approval then
    return false, "Manage clutch.rex separately while revision approval is enabled", "location"
  end
  local ok, reason = M.in_place(me)
  if not ok then
    return false, reason, "location"
  end
  local info = Git.info(me.dir)
  if not info or not info.commit then
    return false, me.dir .. " has no commits git can read", "location"
  end
  if info.dirty then
    return false, me.dir .. " has local changes; commit or discard them to let clutch.rex update itself", "dirty"
  end
  -- An update replaces the whole directory, so untracked files would be lost too.
  local res = Git.exec({ "status", "--porcelain", "--untracked-files=normal" }, { cwd = me.dir, timeout = 10 })
  if res and res.ok and Util.trim(res.stdout) ~= "" then
    return false, me.dir .. " has untracked files; move or delete them to let clutch.rex update itself", "dirty"
  end
  return true, nil, nil
end

--- Prefix of the directory the live checkout is renamed to while a staged update moves in.
--- It starts with `.`, so update_state never treats it as a plugin.
M.OLD_PREFIX = ".old-" .. M.NAME .. "-"

--- Where the old checkout goes during a swap: a fresh sibling path under the plugin root.
---@return string
function M.aside_path()
  return Util.join(Config.options.root, ("%s%d-%d"):format(M.OLD_PREFIX, os.time(), math.random(100000, 999999)))
end

--- The checkout an `.old-clutch.rex-*` directory belongs back to: `Config.me` when it is in the
--- plugin root, else the bootstrap location `<root>/clutch.rex`.
---@return string
function M.live_dir()
  local root = Config.options.root
  if Config.me and Util.dirname(Config.me) == root then
    return Config.me
  end
  return Util.join(root, M.NAME)
end

--- Clean up after a swap that was interrupted between its two renames. If the live checkout is
--- missing, the newest `.old-clutch.rex-*` directory is renamed back into place; every other one
--- is removed. (If the live checkout exists, e.g. because the bootstrap cloned clutch.rex again
--- in that gap, all of them are removed.) Call only while holding the operation lock.
---@param entries? table[] `Fs.list_dir(root)`, if the caller already has it
---@param on_recovered? fun(live: string) called right after the rename back, to note the change
---@return string? recovered the directory that was renamed back, if any
function M.recover(entries, on_recovered)
  local root = Config.options.root
  local olds = {}
  for _, entry in ipairs(entries or Fs.list_dir(root)) do
    if entry.type == "directory" and entry.name:sub(1, #M.OLD_PREFIX) == M.OLD_PREFIX then
      local t, r = entry.name:sub(#M.OLD_PREFIX + 1):match("^(%d+)%-(%d+)$")
      olds[#olds + 1] = { path = entry.path, t = tonumber(t) or 0, r = tonumber(r) or 0 }
    end
  end
  if #olds == 0 then
    return nil
  end
  table.sort(olds, function(a, b)
    if a.t ~= b.t then
      return a.t > b.t
    end
    return a.r > b.r
  end)
  local recovered
  local live = M.live_dir()
  if not (Fs.exists(live) or Fs.is_symlink(live)) then
    Oplock.ensure()
    local ok, err = os.rename(olds[1].path, live)
    if ok then
      recovered = live
      if on_recovered then
        -- Before the next fence: clutch.rex's files changed under the running config.
        on_recovered(live)
      end
      table.remove(olds, 1)
      Util.log("warn", "Restored " .. live .. " after an interrupted clutch.rex update")
    else
      Util.log("error", "Could not restore " .. live .. " from " .. olds[1].path .. ": " .. tostring(err))
      return nil
    end
  end
  for _, old in ipairs(olds) do
    Oplock.ensure()
    Fs.rm_rf(old.path)
  end
  return recovered
end

--- The file at the root of a clutch.rex checkout that names the oldest Rex the checkout works
--- with (docs/decisions.md 44): `{ "rex": { "api_revision": 50, "version": "1.1" } }`. Only
--- `api_revision` is compared; `version` is only shown in messages.
M.REQUIRES_FILE = "requires.json"

--- The most bytes `requires.json` may have.
M.REQUIRES_MAX_BYTES = 4096

--- The most bytes of the commit's root listing that are read (`git ls-tree`): about 700 entries.
--- A longer listing can't say that `requires.json` isn't there.
M.TREE_MAX_BYTES = 65536

--- Whether this process may ask its Rex server for the API revision (`M.server_api_revision`).
--- Only `bin/clutch.lua` sets it, right before it calls `Script.main`: under `rex do` its
--- `rex.call` goes to the server the run reloads. `Script.main` doesn't, because tests and other
--- scripts call it in a Lua state that goes on after it returns. A server never runs
--- `bin/clutch.lua`: in an action `rex.call` goes to the server that owns the action's session,
--- which is another machine when `ctx.server` is set.
M.asks_server = false

--- Whether `n` is a whole number from `min` to 2^31 - 1.
---@param n any
---@param min integer
---@return boolean
local function whole(n, min)
  return type(n) == "number" and n >= min and n <= 2147483647 and n == math.floor(n)
end

--- `text` trimmed, or `fallback` when that leaves nothing: an empty reason says nothing.
---@param text any
---@param fallback string
---@return string
local function said(text, fallback)
  local s = text ~= nil and Util.trim(tostring(text)) or ""
  return s ~= "" and s or fallback
end

--- What `requires.json` says, from its bytes, or why they can't be used. The file is an object
--- with one member, `rex`, an object with `api_revision` (a positive whole number) and, if it
--- wants, `version` (a short version string). Any other member makes it invalid. Keys and
--- values never appear in the reasons.
---@param bytes string
---@return {api_revision: integer, version?: string}? requirement
---@return string? err
function M.parse_requirement(bytes)
  local kinds = {}
  local doc, err = Util.json_decode(bytes, { strict = true, max_depth = 4, max_values = 16, kinds = kinds })
  if err then
    return nil, "it is not valid JSON: " .. err
  end
  if type(doc) ~= "table" or kinds[doc] ~= "object" then
    return nil, "it must be a JSON object"
  end
  for key in pairs(doc) do
    if key ~= "rex" then
      return nil, "its only member must be rex"
    end
  end
  local need = doc.rex
  if type(need) ~= "table" or kinds[need] ~= "object" then
    return nil, "rex must be an object"
  end
  for key in pairs(need) do
    if key ~= "api_revision" and key ~= "version" then
      return nil, "rex may have only api_revision and version"
    end
  end
  if not whole(need.api_revision, 1) then
    return nil, "rex.api_revision must be a positive whole number"
  end
  local version = need.version
  if version ~= nil and (type(version) ~= "string" or #version > 32 or not version:match("^%w[%w%.%-%+]*$")) then
    return nil, "rex.version must be a short version string"
  end
  return { api_revision = need.api_revision, version = version }, nil
end

--- Why a git command that reads objects gave no answer, from what it gave. A bounded read
--- (`max_stdout`) drops git's stderr, so the status is usually all there is.
---@param res? table
---@param err? string
---@return string
local function git_failure(res, err)
  local status = "no answer"
  if res then
    status = res.timed_out and "it timed out" or ("git exited with status " .. tostring(res.code))
  end
  return said(err or (res and res.stderr), status)
end

--- The reason for a root listing that can't be taken apart entry by entry.
local UNREADABLE_LIST = "git listed the commit's files in a form clutch.rex can't read"

--- The entry named `name` in the root tree of the commit checked out at `dir`, from a listing
--- of the whole root (`git ls-tree`, offline). Nil and no error only when git answered with a
--- complete listing that parses entry by entry and has no such entry. Output that is empty,
--- missing, cut short or malformed is an error, never "not there": a failed read can look like
--- an empty one.
---@param dir string
---@param name string
---@return {mode: string, kind: string, oid: string}? entry
---@return string? err
local function root_entry(dir, name)
  local res, gerr = Git.read_objects(dir, { "ls-tree", "-z", "--full-tree", "HEAD" }, false, M.TREE_MAX_BYTES)
  if not res or not res.ok then
    return nil, "git could not list the commit's files: " .. git_failure(res, gerr)
  end
  if res.truncated then
    return nil, ("the list of the commit's files exceeds %d bytes"):format(M.TREE_MAX_BYTES)
  end
  local out = res.stdout
  if type(out) ~= "string" or out == "" then
    return nil, "git listed no files in the commit"
  end
  if out:sub(-1) ~= "\0" then
    return nil, UNREADABLE_LIST
  end
  local found
  local pos = 1
  while pos <= #out do
    local stop = out:find("\0", pos, true)
    if not stop then
      return nil, UNREADABLE_LIST
    end
    local mode, kind, oid, path = out:sub(pos, stop - 1):match("^(%d+) (%a+) (%x+)\t(.+)$")
    -- A root entry's name has no slash, and a tree never names one entry twice.
    if not path or not Git.is_full_sha(oid) or path:find("/", 1, true) or (path == name and found) then
      return nil, UNREADABLE_LIST
    end
    if path == name then
      found = { mode = mode, kind = kind, oid = oid }
    end
    pos = stop + 1
  end
  return found, nil
end

--- The bytes of blob `oid` in the repository at `dir`, at most `max` of them, read by object ID
--- and offline the way Preview Update reads blobs: a blob the clone doesn't have is never
--- fetched. Its size is asked first, so nothing larger comes into memory, and the read must
--- give exactly that many bytes. Nil and why not otherwise.
---@param dir string
---@param oid string
---@param max integer
---@return string? bytes
---@return string? err
local function read_blob(dir, oid, max)
  local stat, serr = Git.read_objects(dir, { "cat-file", "-s", oid }, false, 32)
  if not stat or not stat.ok then
    return nil, "git could not tell its size: " .. git_failure(stat, serr)
  end
  local digits = not stat.truncated and type(stat.stdout) == "string" and stat.stdout:match("^(%d+)\r?\n?$")
  local size = digits and tonumber(digits)
  if not size then
    return nil, "git could not tell its size"
  end
  if size > max then
    return nil, ("it exceeds %d bytes"):format(max)
  end
  local data, derr = Git.read_objects(dir, { "cat-file", "blob", oid }, false, max)
  if not data or not data.ok then
    return nil, "git could not read it: " .. git_failure(data, derr)
  end
  if data.truncated or type(data.stdout) ~= "string" or #data.stdout ~= size then
    return nil, "git could not read all of it"
  end
  return data.stdout, nil
end

--- What the clutch.rex checked out at `dir` says it needs (`requires.json` at the root of its
--- commit), read without running any of its code. The commit decides, never the files in the
--- checkout, which a checkout filter or attribute can make differ from it: the file must be a
--- regular file in the commit's root listing, and its bytes are that blob's, read from the
--- repository with a bound. Nil and no error: the complete listing has no such file, so nothing
--- is required. Nil and an error: the file is there but can't be used, or the listing can't
--- show that it isn't, which is never "nothing is required".
---@param dir string a checkout at the commit to read
---@return {api_revision: integer, version?: string}? requirement
---@return string? err
function M.requirement(dir)
  local entry, err = root_entry(dir, M.REQUIRES_FILE)
  if err then
    return nil, err
  end
  if not entry then
    return nil, nil
  end
  if entry.kind ~= "blob" or (entry.mode ~= "100644" and entry.mode ~= "100755") then
    return nil, "it is not a regular file"
  end
  local bytes, berr = read_blob(dir, entry.oid, M.REQUIRES_MAX_BYTES)
  if not bytes then
    return nil, berr
  end
  return M.parse_requirement(bytes)
end

--- The API revision of the Rex server that loads this installation, from `server.version`, or
--- nil and why it isn't known. Only `rex do bin/clutch.lua` asks (`M.asks_server`, which
--- `bin/clutch.lua` sets): there `rex.call` goes to the server the run reloads. In an action it
--- goes to the server that owns the action's session, which is another machine when
--- `ctx.server` is set, and an operation isn't told its action's `ctx`; at config load it
--- reaches no server. Nothing else that Rex gives a script (`rex.args`) decides it, so a Rex that
--- gives actions more can't make an action ask. Tests replace this.
---@return integer? revision
---@return string? err
function M.server_api_revision()
  if type(rex) ~= "table" or type(rex.call) ~= "function" then
    return nil, "this is not running in Rex"
  end
  if not M.asks_server then
    return nil, "only a clutch.rex run under rex do asks it, and this is not one"
  end
  local ok, res, err = pcall(rex.call, "server.version", {})
  if not ok then
    return nil, said(res, "server.version failed")
  end
  if type(res) ~= "table" then
    return nil, said(err, "server.version gave no answer")
  end
  if not whole(res.api_revision, 0) then
    return nil, "server.version gave no API revision"
  end
  return res.api_revision, nil
end

--- Whether the clutch.rex checked out at `dir` may replace the live one: true when it declares
--- no requirement (and then the server isn't asked) or this Rex server's API revision meets
--- it; false and the summary's message when it doesn't, or when either can't be learned.
---@param dir string
---@param op "update"|"restore" the operation, for the message
---@return boolean ok
---@return string? err
function M.check_requirement(dir, op)
  local need, err = M.requirement(dir)
  if err then
    return false,
      ("%s in the new version cannot be read (%s), so it is not known which Rex it needs"):format(M.REQUIRES_FILE, err)
  end
  if not need then
    return true, nil
  end
  local needs = need.version and ("needs Rex %s or later (API revision %d)"):format(need.version, need.api_revision)
    or ("needs a Rex with API revision %d or later"):format(need.api_revision)
  local have, herr = M.server_api_revision()
  if not have then
    return false,
      ("%s, and this Rex server could not be asked for its API revision: %s"):format(needs, said(herr, "no answer"))
  end
  if have >= need.api_revision then
    return true, nil
  end
  return false, ("%s; this server has API revision %d. Upgrade Rex, then %s again."):format(needs, have, op)
end

--- Record that clutch.rex was skipped, and why, in an operation summary.
---@param summary table
---@param reason string
function M.skip(summary, reason)
  summary.skipped = summary.skipped or {}
  summary.skipped[#summary.skipped + 1] = M.NAME
  summary.self_skipped = reason
end

return M
