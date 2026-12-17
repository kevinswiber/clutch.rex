-- What a config load reads about the plugins' state, read from disk: the part of the reload
-- decision that doesn't depend on any code path remembering to note a change (decision 19,
-- invariant 4). `clutch.manage` takes a snapshot when an operation takes the operation lock and
-- another when it ends (returned or raised); any difference is a change the run reloads for.
--
-- Per configured remote plugin, and for clutch.rex itself:
--   present  whether its directory is there (the load's `_.installed`)
--   git      what its `.git` is (`Git.git_kind`) and its HEAD commit (`Git.current_commit`)
--   hold     why the load would hold it back: an unfinished forced discard, the submodule mark,
--            or `.git` unreadable (`Git.incomplete_reason`), else why it needs a build
--            (`Builds.needs_build`, judged by builds.json as it is on disk)
--   pin      under `strict_lockfile`, the commit its lockfile entry pins (or why it can't)
-- Read files afresh, using offline Git for HEAD only if the file reader cannot resolve it.
-- Local, dev, and virtual plugins are left out: a load reads their files, not state clutch.rex
-- writes; a build that writes into one is noted before it runs instead.

local Builds = require("clutch.manage.builds")
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Util = require("clutch.core.util")

local M = {}

local NULL = {}

--- The commit each lockfile entry pins, from the file as it is now: name -> commit, or a word
--- saying why there is none. nil when strict_lockfile is off (no load reads the lockfile).
---@return table<string, string>?
local function pins()
  if not (Config.options.security and Config.options.security.strict_lockfile == true) then
    return nil
  end
  local out = {}
  local content, err, missing = Fs.read_all(Config.options.lockfile)
  if missing or (content and Util.trim(content) == "") then
    return out
  end
  if not content then
    error(err, 0)
  end
  local ok, decoded = pcall(Util.json_decode, content, { null = NULL })
  if not ok or type(decoded) ~= "table" or decoded == NULL then
    error("Could not decode " .. Config.options.lockfile, 0)
  end
  for name, entry in pairs(decoded) do
    if type(entry) == "table" and entry ~= NULL and type(entry.commit) == "string" then
      out[name] = entry.commit
    else
      out[name] = "invalid"
    end
  end
  return out
end

--- The state of one plugin (or clutch.rex, with `me`), as strings.
local function plugin_state(plugin, records, pinned, me)
  local dir = plugin.dir
  local present = Fs.present(dir) == true
  local kind, why = Git.git_kind(dir)
  local head = (kind == "dir" or kind == "gitfile") and Git.current_commit(dir) or nil
  local st = {
    dir = dir,
    present = tostring(present),
    git = tostring(kind) .. (why and (" " .. why) or "") .. " " .. tostring(head),
    hold = "",
    pin = "",
  }
  if not me and present and not Builds.exempt(plugin) then
    local reason, detail = Git.incomplete_reason(plugin)
    if not reason and plugin.build then
      reason = Builds.needs_build(plugin, head, records, true)
    end
    st.hold = tostring(reason or "") .. (detail and (" " .. detail) or "")
  end
  if pinned and not me then
    st.pin = pinned[plugin.name] or "none"
  end
  return st
end

--- Read the state now.
---@return table<string, table>
function M.snapshot()
  local records, err = Builds.read_disk()
  if not records then
    error(err, 0)
  end
  local pinned = pins()
  local snap = {}
  for name, plugin in pairs(Config.plugins or {}) do
    if plugin.dir and not plugin.virtual and not (plugin._ and plugin._.is_local) then
      snap[name] = plugin_state(plugin, records, pinned, false)
    end
  end
  local me = Config.me_plugin
  if me and me.dir then
    snap[me.name] = plugin_state(me, records, pinned, true)
  end
  return snap
end

local WHAT = {
  present = "its directory appeared or went",
  git = "its checkout (HEAD or .git) changed",
  hold = "whether it is held back changed",
  pin = "its lockfile pin changed",
}

--- The differences between two snapshots, as change entries (`list = "state"`, `what` says
--- what differed), sorted by name.
---@param before table<string, table>
---@param after table<string, table>
---@return table[]
function M.diff(before, after)
  local names, seen = {}, {}
  for _, t in ipairs({ before, after }) do
    for name in pairs(t) do
      if not seen[name] then
        seen[name] = true
        names[#names + 1] = name
      end
    end
  end
  table.sort(names)
  local out = {}
  for _, name in ipairs(names) do
    local a, b = before[name], after[name]
    if not a or not b then
      out[#out + 1] = { name = name, dir = (a or b).dir, list = "state", what = "it appeared in or left the spec" }
    else
      local whats = {}
      for _, field in ipairs({ "present", "git", "hold", "pin" }) do
        if a[field] ~= b[field] then
          whats[#whats + 1] = WHAT[field]
        end
      end
      if #whats > 0 then
        out[#out + 1] = { name = name, dir = b.dir, list = "state", what = table.concat(whats, "; ") }
      end
    end
  end
  return out
end

return M
