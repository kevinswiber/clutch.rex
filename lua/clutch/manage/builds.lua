-- Build records: which commit each plugin's `build` last ran for on this machine.
--
-- Build output (compiled helpers, generated files) belongs to one machine, so the records live
-- in `<state_dir>/builds.json`, not in clutch-lock.json, which users share across machines.
-- Each entry holds the commit that was built, a fingerprint of the `build` spec, whether the
-- build succeeded, when it ran, how many builds were recorded for the plugin (`seq`), and a short
-- error when it failed.
--
-- A plugin that declares `build` needs a build when its record failed, was made for another
-- commit, or for a different `build` spec. A plugin with no record at all (installed before
-- clutch.rex tracked builds, or the state file was deleted) is assumed built at the commit it
-- is on: the next operation records that, so nothing stops loading after an upgrade.
--
-- Only opt-in revision checks need the local Git fallback at config load.
-- Adoption runs only during management operations and never grants approval.
local Approval = require("clutch.manage.approval")
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Oplock = require("clutch.manage.oplock")
local Util = require("clutch.core.util")

---@class ClutchBuildRecord
---@field commit? string
---@field build? string display fingerprint of the build outside approval mode
---@field build_id? string typed build digest for recognizing the same build after opting out
---@field approval? string exact revision and typed build identity when consent is required
---@field ok boolean
---@field time? integer
---@field seq? integer counts the builds recorded for this plugin, failed ones too. A pending record carries the previous count, and an adopted one has none
---@field error? string
---@field adopted? boolean recorded without running a build (see the top of this file)
---@field pending? boolean written before an install's checkout moved into place; the build hasn't run (see `M.pending`)

---@class ClutchManageBuilds
local M = {}

--- Longest error message kept in a record.
M.MAX_ERROR = 500
M.STEP_CHANGED = "the build step changed since the last build"

---@type table<string, ClutchBuildRecord>
M.records = {}
M._loaded = false

--- Plugins whose build ran in the current operation (see `M.begin`).
---@type table<string, boolean>
M._attempted = {}

---@return string
function M.path()
  return Util.join(Config.options.state_dir, "builds.json")
end

function M.reset()
  M.records = {}
  M._loaded = false
  M._read_error = nil
end

--- Whether `records`, builds.json decoded, is a table whose every entry is one. Code that judges
--- a record indexes it, so a document with a scalar entry is as invalid as one that doesn't decode.
---@param records any
---@return boolean
local function valid(records)
  if type(records) ~= "table" then
    return false
  end
  for _, rec in pairs(records) do
    if type(rec) ~= "table" then
      return false
    end
  end
  return true
end

--- Missing records are normal on a new installation. A read or decoding error, and a document
--- with an entry that isn't a table, must survive until the caller can report it, without
--- replacing the file.
---@return table<string, ClutchBuildRecord>? records
---@return string? error
function M.read_disk()
  local path = M.path()
  local content, err, missing = Fs.read_all(path)
  if missing then
    return {}, nil
  end
  if content then
    local ok, records = pcall(Util.json_decode, content)
    if ok and valid(records) then
      return records, nil
    end
    err = "invalid build records"
  end
  local reason = tostring(err)
  local prefix = path .. ": "
  if reason:sub(1, #prefix) == prefix then
    reason = reason:sub(#prefix + 1)
  end
  return nil,
    "Could not read build records from "
      .. path
      .. " ("
      .. reason
      .. "). Restore read access or a valid backup, then retry."
end

---@return table<string, ClutchBuildRecord>
---@return string? error
function M.load()
  if not M._loaded then
    local records, err = M.read_disk()
    M.records, M._read_error, M._loaded = records or {}, err, true
  end
  return M.records, M._read_error
end

---@return boolean ok
---@return string? err
function M.save()
  if M._read_error then
    return false, M._read_error
  end
  local encoded, err = Util.json_encode(M.records, { indent = true })
  if not encoded then
    return false, err
  end
  Oplock.ensure()
  return Fs.write_file(M.path(), encoded .. "\n", { guard = Oplock.ensure })
end

---@param name string
---@return ClutchBuildRecord?
function M.get(name)
  return M.load()[name]
end

--- The build count in `rec` (`seq`), or nil when it has none: no record, an adopted one, one
--- written before builds were counted, or a value that isn't a whole number from 0 to 2^53.
---@param rec any
---@return integer?
function M.seq(rec)
  local seq = type(rec) == "table" and rec.seq or nil
  if type(seq) ~= "number" or seq ~= seq or seq < 0 or seq >= 2 ^ 53 or seq ~= math.floor(seq) then
    return nil
  end
  return math.floor(seq)
end

--- Interpret a build the same way when showing it and running it. A list of strings
--- is one argv, while a list containing functions or tables gives separate steps.
---@param build any
---@return table
function M.steps(build)
  if not build then
    return {}
  end
  if type(build) ~= "table" or (type(build[1]) == "string" and build._is_argv) then
    return { build }
  end
  for _, item in ipairs(build) do
    if type(item) ~= "string" then
      return build
    end
  end
  return #build > 0 and { build } or {}
end

local function quote(s)
  return '"' .. tostring(s):gsub('[\\"]', "\\%0") .. '"'
end

--- A string that changes when the `build` spec changes. Commands are kept as written (an argv
--- list as quoted words); a Lua function can't be compared, so it is just "function".
---@param build any
---@return string?
function M.fingerprint(build)
  if build == nil or build == false then
    return nil
  end
  local t = type(build)
  if t == "function" then
    return "function"
  elseif t == "string" then
    return build
  elseif t == "table" then
    local all_strings = #build > 0
    for _, item in ipairs(build) do
      if type(item) ~= "string" then
        all_strings = false
        break
      end
    end
    local parts = {}
    if all_strings then
      for _, item in ipairs(build) do
        parts[#parts + 1] = quote(item)
      end
      return "argv: " .. table.concat(parts, " ")
    end
    for _, step in ipairs(build) do
      parts[#parts + 1] = M.fingerprint(step) or ""
    end
    return "steps: " .. table.concat(parts, " ; ")
  end
  return t
end

--- Plugins whose builds are never tracked: local directories (`dir`, `dev`), symlinks under the
--- plugin root, virtual specs, and clutch.rex itself (it has no `build`). Their builds are the user's business.
---@param plugin table
---@return boolean
function M.exempt(plugin)
  return plugin.virtual == true
    or plugin._.me == true
    or plugin._.is_local == true
    or plugin._.is_symlink == true
    or plugin.dev == true
end

--- Short form of a build error for the record.
---@param err any
---@return string
local function short_error(err)
  local s = Util.trim(tostring(err or ""))
  if s == "" then
    s = "build failed"
  end
  if #s > M.MAX_ERROR then
    s = s:sub(1, M.MAX_ERROR) .. "..."
  end
  return s
end

--- Forget which builds ran; call at the start of an operation that may build more than once.
function M.begin()
  M._attempted = {}
end

---@param name string
---@return boolean
function M.attempted(name)
  return M._attempted[name] == true
end

--- Record the result of running `plugin.build` at `commit`. Returns whether the record was
--- saved: when it wasn't, the pending record written before the build is still on disk, so the
--- plugin stays held back, and a successful build must not be reported as one. The record counts
--- one more build than the one before it (`seq`), so two builds of one commit within a second
--- still differ (a block's stamp, `clutch.core.block`).
---@param plugin table
---@param commit string?
---@param ok boolean
---@param err? any
---@return boolean saved
---@return string? err
---@param approval? string
function M.record(plugin, commit, ok, err, approval)
  M.load()
  M._attempted[plugin.name] = true
  local before = M.records[plugin.name]
  M.records[plugin.name] = {
    commit = commit,
    build = not approval and M.fingerprint(plugin.build) or nil,
    build_id = approval and Approval.build_id(plugin.build) or nil,
    approval = approval,
    ok = ok == true,
    time = os.time(),
    seq = (M.seq(before) or 0) + 1,
    error = not ok and short_error(err) or nil,
  }
  local sok, serr = M.save()
  if not sok then
    -- Keep memory in step with the file, or a later save in this run would write this record.
    M.records[plugin.name] = before
    return false, "Could not save the build record to " .. M.path() .. ": " .. tostring(serr)
  end
  return true, nil
end

--- Record that `plugin` is about to be checked out or built at `commit` and hasn't been built
--- there yet. Install writes this before moving a new checkout into place, and every build
--- before it runs, so a run that dies before the build finishes leaves a plugin that needs a
--- build, not one `adopt` (or an old success record for the same commit) would take as built.
--- It keeps the previous record's build count (`seq`), which the build's own record then raises.
--- Callers must not go ahead when this returns false.
---@param plugin table
---@param commit string?
---@return boolean written
---@return string? err
function M.pending(plugin, commit)
  M.load()
  local before = M.records[plugin.name]
  M.records[plugin.name] = {
    commit = commit,
    build = not Approval.required(plugin) and M.fingerprint(plugin.build) or nil,
    ok = false,
    pending = true,
    time = os.time(),
    seq = M.seq(before),
  }
  local ok, err = M.save()
  if not ok then
    -- Keep memory in step with the file (as `record` does).
    M.records[plugin.name] = before
    return false, "Could not save the build record to " .. M.path() .. ": " .. tostring(err)
  end
  return true, nil
end

--- Drop the records of plugins that are gone.
---@param names string[]
function M.forget(names)
  M.load()
  local changed = false
  for _, name in ipairs(names) do
    if M.records[name] then
      M.records[name] = nil
      changed = true
    end
  end
  if changed then
    M.save()
  end
end

--- Whether `plugin` needs its build run. Returns a reason, or nil when it doesn't (no `build`,
--- exempt, not installed, built for this commit and spec, or not tracked yet).
---@param plugin table
---@param commit? string the checked-out commit; read from .git when nil
---@return string? reason
---@return ClutchBuildRecord? record
---@param records? table<string, ClutchBuildRecord> records to judge by instead of the cached ones
---@param installed? boolean whether the plugin is installed, instead of `plugin._.installed`
function M.needs_build(plugin, commit, records, installed)
  local fp = M.fingerprint(plugin.build)
  if installed == nil then
    installed = plugin._.installed
  end
  if not fp or M.exempt(plugin) or not installed then
    return nil, nil
  end
  local rec
  if records then
    rec = records[plugin.name]
  else
    rec = M.get(plugin.name)
    if M._read_error then
      return M._read_error, nil
    end
  end
  if Approval.required(plugin) then
    commit = commit or Git.current_commit(plugin.dir)
    local ok, reason, id = Approval.check(plugin, commit)
    if not ok then
      return reason, rec
    end
    return Approval.needs_build(rec, id, commit), rec
  end
  if not rec then
    return nil, nil
  end
  if rec.pending then
    return "the build has not run yet", rec
  end
  -- Approval mode saves a digest in place of the command. On opt-out,
  -- compare the original typed digest before checking success and HEAD.
  if rec.approval and rec.build == nil then
    if not rec.build_id or rec.build_id ~= Approval.build_id(plugin.build) then
      return M.STEP_CHANGED, rec
    end
  elseif rec.build ~= fp then
    return M.STEP_CHANGED, rec
  end
  if rec.ok == false then
    return "the last build failed", rec
  end
  commit = commit or Git.head_commit(plugin.dir)
  if commit and rec.commit ~= commit then
    return ("the checkout moved to %s since the last build (%s)"):format(
      commit:sub(1, 7),
      tostring(rec.commit or "?"):sub(1, 7)
    ),
      rec
  end
  return nil, rec
end

--- Record installed plugins that have no record yet as they are now, without building them
--- (see the top of this file). Runs at the start and end of every operation that holds the lock.
function M.adopt()
  local _, err = M.load()
  if err then
    error(err, 0)
  end
  local changed = false
  for _, plugin in pairs(Config.plugins) do
    if
      plugin._.installed
      and not M.exempt(plugin)
      and plugin.dir
      and not M.records[plugin.name]
      and not Approval.required(plugin)
    then
      local commit = Git.current_commit(plugin.dir)
      if commit then
        M.records[plugin.name] = {
          commit = commit,
          build = M.fingerprint(plugin.build),
          ok = true,
          time = os.time(),
          adopted = true,
        }
        changed = true
      end
    end
  end
  if changed then
    local ok, save_err = M.save()
    if not ok then
      Util.log("warn", "Could not write build records " .. M.path() .. ": " .. tostring(save_err))
    end
  end
end

--- At config load: mark every plugin that must not load yet with `plugin._.held_back = reason`,
--- so the loader holds it back: plugins whose submodules aren't set up for their checkout
--- (`Git.submodules_incomplete`), and plugins that need a build, which also get
--- `plugin._.needs_build = reason`. Returns the held-back plugins sorted by name.
---@return table[]
function M.hold_back()
  M.reset()
  local held = {}
  for _, plugin in pairs(Config.plugins) do
    local reason, detail
    if plugin._.installed and not M.exempt(plugin) then
      reason, detail = Config.time_checkout(Git.incomplete_reason, plugin)
    end
    if reason then
      plugin._.held_back = detail and (reason .. " (" .. detail .. ")") or reason
      held[#held + 1] = plugin
    elseif plugin.build then
      local needs = Config.time_checkout(M.needs_build, plugin)
      if needs then
        plugin._.needs_build = needs
        plugin._.held_back = needs
        held[#held + 1] = plugin
      end
    end
  end
  table.sort(held, function(a, b)
    return a.name < b.name
  end)
  return held
end

--- The command that runs builds from a terminal.
---@return string
function M.build_command()
  return "rex do " .. Util.join(Config.me, "bin", "clutch.lua") .. " cmd=build"
end

return M
