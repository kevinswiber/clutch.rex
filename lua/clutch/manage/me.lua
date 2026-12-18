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

--- Record that clutch.rex was skipped, and why, in an operation summary.
---@param summary table
---@param reason string
function M.skip(summary, reason)
  summary.skipped = summary.skipped or {}
  summary.skipped[#summary.skipped + 1] = M.NAME
  summary.self_skipped = reason
end

return M
