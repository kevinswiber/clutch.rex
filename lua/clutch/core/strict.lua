-- The spec reader and loader share the same lockfile, checkout and blob checks.
local Approval = require("clutch.manage.approval")
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Lock = require("clutch.manage.lock")
local Platform = require("clutch.core.platform")
local Util = require("clutch.core.util")

local M = {}

local git = Git.read_objects
local begin = Git.begin_read

---@return boolean
function M.enabled()
  return Config.options.security ~= nil and Config.options.security.strict_lockfile == true
end

function M.label(plugin)
  return Approval.required(plugin) and "Revision approval" or "strict_lockfile"
end

local function commit_label(plugin)
  return Approval.required(plugin) and "approved commit" or "locked commit"
end

--- The commit checked out in `dir`: read from `.git` without a process, or from git when the
--- ref layout is one `Git.head_commit` doesn't read.
---@param dir string
---@return string?
local function head_of(dir)
  local head = Git.head_commit(dir)
  if head == nil then
    local res = git(dir, { "rev-parse", "--verify", "-q", "HEAD" })
    head = res and res.ok and Util.trim(res.stdout) or nil
  end
  return head
end

--- Check the pin before trusting a tree listing, even one with no metadata.
---@param plugin table
---@return string? commit
---@return string? error
local function locked_head(plugin)
  local approved
  if Approval.required(plugin) then
    local err
    approved, err = Approval.active(plugin)
    if not approved then
      plugin._.revision_hold = err
      return nil, err
    end
    if plugin._.revision_verified and plugin._.revision_verified ~= approved then
      return nil, "The approved checkout moved after setup. Reload before using it"
    end
    plugin._.revision_verified = approved
    if not M.enabled() then
      return approved
    end
  end
  local locked = Lock.get(plugin)
  if not locked or not Lock.check_entry(plugin.name, locked) then
    return nil, "strict_lockfile: plugin `" .. plugin.name .. "` has no valid locked commit in clutch-lock.json"
  end
  local head = approved or (Platform.kind(Util.join(plugin.dir, ".git")) and head_of(plugin.dir) or nil)
  if not head then
    return nil, "strict_lockfile: plugin `" .. plugin.name .. "` is not a valid git repository"
  end
  if head ~= locked.commit then
    return nil,
      "strict_lockfile: plugin `"
        .. plugin.name
        .. "` HEAD ("
        .. head:sub(1, 7)
        .. ") does not match lockfile ("
        .. locked.commit:sub(1, 7)
        .. ")"
  end
  return head, nil
end

--- Wait for the commands `clean_begin` started without judging any of them. For an error on
--- its way out: it leaves no command running behind it.
---@param started table
local function drain(started)
  for _, key in ipairs({ "tracked", "index", "lua" }) do
    local pending = started[key]
    if pending then
      pcall(pending.wait, pending)
    end
  end
end

--- Run `fn`. When it raises, `drain(started)` and raise the same error.
---@param started table
---@param fn fun()
local function or_drain(started, fn)
  local ok, err = pcall(fn)
  if not ok then
    drain(started)
    error(err, 0)
  end
end

--- Start the commands `M.clean` asks, all of them before any answer is read. They read the same
--- checkout and index one after another or side by side, and nothing else runs between them.
---@param plugin table
---@return {approval: boolean, tracked: ClutchProcessPending?, index: ClutchProcessPending?, lua: ClutchProcessPending?}
local function clean_begin(plugin)
  local started = { approval = Approval.required(plugin) == true }
  -- A start can raise (`Git.exec` does when the operation lock is lost).
  or_drain(started, function()
    started.tracked = begin(plugin.dir, { "status", "--porcelain", "--untracked-files=no" })
    if started.approval then
      -- Git status can omit changed build inputs marked assume-unchanged
      -- (lower-case indicator) or skip-worktree (S). Only H is an ordinary
      -- cached file. Use NUL delimiters so a filename cannot hide a flag.
      started.index = begin(plugin.dir, { "ls-files", "--cached", "-v", "-z" }, false, 1024 * 1024)
    end
    started.lua = begin(
      plugin.dir,
      { "status", "--porcelain", "--untracked-files=all", "--ignored", "--", ":(glob,icase)**/*.lua" }
    )
  end)
  return started
end

--- The answer of a started command. One that did not start has none.
---@param pending ClutchProcessPending?
---@return ClutchProcessResult?
local function answer(pending)
  if not pending then
    return nil
  end
  local result = pending:wait()
  -- A clean status has an empty string. Without stdout, trim would give the same answer.
  if not result or type(result.stdout) ~= "string" then
    return nil
  end
  return result
end

--- Read the answers of `clean_begin` and judge them in the order the commands were asked.
---@param plugin table
---@param started table
---@return boolean ok
---@return string? err
local function clean_end(plugin, started)
  local label = M.label(plugin)
  -- Wait for all of them before judging the first, so that none is left running.
  local tracked, index, lua
  or_drain(started, function()
    tracked, index, lua = answer(started.tracked), answer(started.index), answer(started.lua)
  end)
  -- `git status` failing says nothing about the working tree: refuse rather than call it clean.
  -- Rex gives a command that ran out of time `ok = false`. `timed_out` is asked as well, so
  -- that an answer which says both is no answer.
  if not tracked or not tracked.ok or tracked.timed_out or tracked.truncated then
    return false, label .. ": could not check the working tree of plugin `" .. plugin.name .. "`"
  end
  if Util.trim(tracked.stdout) ~= "" then
    return false, label .. ": plugin `" .. plugin.name .. "` has uncommitted modifications"
  end
  if started.approval then
    if
      not index
      or not index.ok
      or index.timed_out
      or index.truncated
      or (index.stdout ~= "" and index.stdout:sub(-1) ~= "\0")
    then
      return false, label .. ": could not check the Git index of plugin `" .. plugin.name .. "`"
    end
    for entry in index.stdout:gmatch("[^%z]+") do
      if entry:sub(1, 2) ~= "H " then
        return false, label .. ": check for assume-unchanged or skip-worktree entries in plugin `" .. plugin.name .. "`"
      end
    end
  end
  if not lua or not lua.ok or lua.timed_out or lua.truncated then
    return false, label .. ": could not check the working tree of plugin `" .. plugin.name .. "`"
  end
  if Util.trim(lua.stdout) ~= "" then
    return false, label .. ": plugin `" .. plugin.name .. "` has Lua files that are not in the " .. commit_label(plugin)
  end
  return true, nil
end

--- Check tracked files and the additional Lua that Git reports in this repository.
--- This also verifies the result of a build before recording it as successful.
function M.clean(plugin)
  return clean_end(plugin, clean_begin(plugin))
end

--- The part of `M.check` that comes before its commands' answers: everything read from files,
--- and the commands started. On success, `check_end` records the verified commit in
--- `plugin._.lock_verified` for `Strict.read`.
---
--- Verify lockfile integrity before loading when `security.strict_lockfile = true`: HEAD is the
--- locked commit and Git reports no tracked changes or untracked or ignored Lua files.
--- `Strict.read` checks the path of each file the loader selects.
---@param plugin table
---@return {ok?: boolean, err?: string, kept?: boolean, head?: string, clean?: table}
local function check_begin(plugin)
  if plugin._.lock_rejected then
    -- A rejection is remembered for the rest of this config load, so a rejected plugin stays
    -- rejected and git runs once for it.
    return { ok = false, err = plugin._.lock_rejected, kept = true }
  end
  if not M.enabled() and not Approval.required(plugin) then
    return { ok = true }
  end
  if plugin._.is_local or plugin.virtual or not plugin.dir then
    return { ok = true }
  end
  local head, err = locked_head(plugin)
  if not head then
    return { ok = false, err = err }
  end
  return { head = head, clean = clean_begin(plugin) }
end

--- Remember a strict_lockfile rejection for the rest of this config load.
---@param plugin table
---@param err string
---@return boolean ok always false
---@return string err
local function reject(plugin, err)
  plugin._.lock_rejected = err
  plugin._.lock_verified = nil
  if plugin._.revision_hold == err then
    return false, err
  end
  plugin._.error = err
  Util.log("error", err)
  return false, err
end

-- A module or entry can fail its own check after activation began. Stop the
-- rest of the load and keep the rejection for later callers in either mode.
---@param plugin table
---@return string?
function M.hold_reason(plugin)
  if plugin._.lock_rejected then
    plugin._.held_back = plugin._.lock_rejected
  end
  return plugin._.held_back
end

--- The rest of `M.check`: read the answers `check_begin` asked for and keep the verdict.
---@param plugin table
---@param state table what `check_begin` returned for this plugin
---@return boolean ok
---@return string? err
local function check_end(plugin, state)
  if state.clean then
    local clean, why = clean_end(plugin, state.clean)
    if not clean then
      ---@cast why string
      return reject(plugin, why)
    end
    plugin._.lock_verified = state.head
    return true, nil
  end
  if state.ok or state.kept then
    return state.ok == true, state.err
  end
  return reject(plugin, state.err)
end

local function check(plugin)
  return check_end(plugin, check_begin(plugin))
end

--- Check a plugin before it loads (`check_begin`), remembering a rejection (with the plugin's
--- error) for the rest of this config load.
---@param plugin table
---@return boolean ok
---@return string? err
function M.check(plugin)
  return Config.time_checkout(check, plugin)
end

--- How many plugins `M.check_all` has commands running for at a time, three commands each.
--- More gains little on a machine with few cores and starts a crowd of processes on any.
M.TOGETHER = 4

--- `M.check` for each of `plugins`, in order. The commands of the next few are started before
--- the answers of the first are read, which is what makes it quicker than a loop: the commands,
--- their arguments and the order of the verdicts are the loop's.
---
--- Only for a place where nothing but clutch.rex's own code runs from the first plugin's check
--- to the last one's: no `init`, no plugin's module, no metadata. A check that is started
--- before such code runs says nothing about what the code did. `each` gets every verdict and
--- has to keep to the same rule.
---@param plugins table[]
---@param each fun(plugin: table, ok: boolean, err: string?)
function M.check_all(plugins, each)
  local states, done = {}, 0
  -- Fewer than one would read an answer before its commands start.
  local together = math.max(1, M.TOGETHER)
  local function finish()
    local nth = done + 1
    local plugin = plugins[nth]
    local ok, err = check_end(plugin, states[nth])
    states[nth] = nil
    done = nth
    each(plugin, ok, err)
  end
  local fine, raised = pcall(function()
    for i, plugin in ipairs(plugins) do
      if i - 1 - done >= together then
        finish()
      end
      states[i] = check_begin(plugin)
    end
    while done < #plugins do
      finish()
    end
  end)
  if not fine then
    -- No more verdicts, and no command left running behind the error.
    for _, state in pairs(states) do
      if state.clean then
        drain(state.clean)
      end
    end
    error(raised, 0)
  end
end

--- Limit metadata lookups to literal configured names. Listing a whole repository
--- for each lazy plugin at config load would be needlessly expensive.
---@param dir string
---@param commit string
---@param files? string[]
---@return table<string, {mode: string, oid: string}>?
local function tree_entries(dir, commit, files)
  local args = { "ls-tree", "-z", "--full-tree" }
  if not files then
    args[#args + 1] = "-r"
  end
  args[#args + 1] = commit
  if files then
    args[#args + 1] = "--"
    Util.list_extend(args, files)
  end
  local res = git(dir, args, files ~= nil)
  if not res or not res.ok then
    return nil
  end
  local entries = {}
  local out, pos = res.stdout, 1
  while pos <= #out do
    local stop = out:find("\0", pos, true)
    if not stop then
      return nil
    end
    local mode, kind, oid, path = out:sub(pos, stop - 1):match("^(%d+) (%a+) (%x+)\t(.*)$")
    if not path or not Git.is_full_sha(oid) then
      return nil
    end
    if files or kind == "blob" then
      entries[path] = { mode = mode, oid = oid }
    end
    pos = stop + 1
  end
  return entries
end

--- Cache the entire verified tree only when module reads need it.
local function locked_tree(plugin)
  local commit = plugin._.lock_verified
  local cached = plugin._.lock_tree
  if cached and cached.commit == commit then
    return cached.entries
  end
  local entries = tree_entries(plugin.dir, commit)
  if entries then
    plugin._.lock_tree = { commit = commit, entries = entries }
  end
  return entries
end

-- The plugin's Git checks cover one repository. Start below its own root.
-- A submodule can have a .git file where a standalone checkout has a directory.
---@param dir string
---@param rel string
---@return boolean
local function in_checkout(dir, rel)
  if not Platform.is_plain_rel(rel) then
    return false
  end
  for part in rel:gmatch("([^/]+)/") do
    if part == ".." or part:lower() == ".git" then
      return false
    end
    dir = dir .. "/" .. part
    local present, err = Fs.present(dir .. "/.git")
    if present ~= false or err then
      return false
    end
  end
  return true
end

--- With a strict pin or revision approval, check a file the plugin is about to read for the first time
--- (a module from `require()`, or a `plugin/*.lua` file): its checkout may have changed since
--- `Strict.check`. HEAD is compared with the verified commit on every such read (read
--- from `.git`, no process). Outside the config load, the file is also read
--- once and compared with its blob in the verified commit, where it must be a regular file, and
--- the bytes are returned for the caller to compile instead of opening the file again. So a
--- modified file (staged or not), an untracked or ignored one, a tracked symlink, a file reached
--- through a directory link, and a change made after the check are all refused or never run.
--- During synchronous config load, module reads check HEAD and the directories leading
--- to the file. Metadata always compares bytes. See docs/decisions.md 24 and 49.
---@param plugin table
---@param file string
---@param in_config_load? fun():boolean skip only the config-load module blob check
---@param metadata? table tree entries for the configured metadata filenames
---@param max_bytes? integer limit both the checkout read and the Git blob
---@return boolean ok
---@return string? err
---@return string? bytes the checked contents of `file`, when it was read
function M.read(plugin, file, in_config_load, metadata, max_bytes)
  if (not M.enabled() and not Approval.required(plugin)) or plugin._.is_local or plugin.virtual or not plugin.dir then
    return true, nil
  end
  if plugin._.lock_rejected then
    return false, plugin._.lock_rejected
  end
  if not plugin._.lock_verified then
    local ok, err = M.check(plugin)
    if not ok then
      return false, err
    end
  end
  local label = M.label(plugin) .. ": "
  local verified = plugin._.lock_verified
  local head = head_of(plugin.dir)
  if head ~= verified then
    return reject(
      plugin,
      (label .. "plugin `%s` moved from %s to %s after it was verified"):format(
        plugin.name,
        tostring(verified):sub(1, 7),
        tostring(head):sub(1, 7)
      )
    )
  end
  local prefix = plugin.dir .. "/"
  if file:sub(1, #prefix) ~= prefix then
    return reject(plugin, label .. file .. " is outside plugin `" .. plugin.name .. "`")
  end
  local rel = file:sub(#prefix + 1)
  if in_config_load and in_config_load() then
    if not in_checkout(plugin.dir, rel) then
      local why = "cannot load %s from plugin `%s`. Check for a nested repository or an unreadable path"
      return reject(plugin, label .. why:format(rel, plugin.name))
    end
    return true, nil
  end
  local commit = commit_label(plugin)
  local tree = metadata or locked_tree(plugin)
  if not tree then
    return reject(plugin, label .. "could not list the " .. commit .. " of plugin `" .. plugin.name .. "`")
  end
  local entry = tree[rel]
  if not entry then
    return reject(plugin, label .. rel .. " in plugin `" .. plugin.name .. "` is not in the " .. commit)
  end
  if entry.mode ~= "100644" and entry.mode ~= "100755" then
    return reject(plugin, label .. rel .. " in plugin `" .. plugin.name .. "` is not a regular file in the " .. commit)
  end
  -- Read the file once; the caller compiles these bytes, so a change after this check can't run.
  if max_bytes then
    -- The blob can be larger than the working copy. Ask for its size before
    -- letting rex.exec bring any of its contents into memory.
    local result = git(plugin.dir, { "cat-file", "-s", entry.oid })
    local size = result and result.ok and tonumber(result.stdout)
    if not size or size < 0 then
      return reject(plugin, label .. "could not check the size of " .. file)
    end
    if size > max_bytes then
      return reject(plugin, label .. ("%s exceeds %d bytes in the %s"):format(file, max_bytes, commit))
    end
  end
  local bytes, err = Fs.read_all(file, max_bytes)
  if max_bytes and not bytes then
    return reject(plugin, label .. tostring(err))
  end
  local blob = bytes and git(plugin.dir, { "cat-file", "blob", entry.oid })
  if not blob or not blob.ok then
    return reject(plugin, label .. "could not check " .. rel .. " in plugin `" .. plugin.name .. "`")
  end
  if blob.stdout ~= bytes then
    return reject(plugin, label .. rel .. " in plugin `" .. plugin.name .. "` differs from the " .. commit)
  end
  return true, nil, bytes
end

--- Consult the locked tree even when nothing is on disk. A deleted first
--- choice must never silently select another file or orphan dependencies.
---@param plugin table a managed checkout
---@param files string[] validated literal paths in priority order
---@param policy? fun(name: string): integer?, string? byte limit or refusal for the first choice
---@return string? path
---@return string? bytes
---@return string? error
---@return string? head the checked commit, even when it has no metadata
function M.metadata(plugin, files, policy)
  local head, reason = locked_head(plugin)
  local entries = head and tree_entries(plugin.dir, head, files)
  if not entries then
    local _, err = reject(
      plugin,
      reason
        or (
          M.label(plugin)
          .. ": could not list metadata in the "
          .. commit_label(plugin)
          .. " of `"
          .. plugin.name
          .. "`"
        )
    )
    return nil, nil, err
  end
  for _, name in ipairs(files) do
    local path = Util.join(plugin.dir, name)
    if entries[name] or Fs.present(path) then
      local max_bytes, why
      if policy then
        max_bytes, why = policy(name)
        if why then
          return path, nil, why
        end
      end
      local ok, err = M.check(plugin)
      if not ok then
        return path, nil, err
      end
      local _, read_err, bytes = M.read(plugin, path, nil, entries, max_bytes)
      return path, bytes, read_err, head
    end
  end
  return nil, nil, nil, head
end

--- A worker can take the operation lock after a different worker changed the checkout.
--- Check the same pin again before discarding any information about dependencies.
---@param plugin table
---@param commit string
---@return boolean
function M.still_locked(plugin, commit)
  return locked_head(plugin) == commit
end

return M
