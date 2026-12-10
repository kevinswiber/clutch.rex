-- clutch.rex managing its own checkout (`Config.me`), the way lazy.nvim manages itself.
--
-- clutch.rex is an implicit entry named "clutch.rex" (see `Spec:me_plugin()` in core/spec.lua).
-- It is never loaded, installed, or cleaned like a plugin; update, check, restore, verify, status,
-- and the lockfile include it, but only when it is safe to change: a git checkout directly under
-- the plugin root (where the bootstrap clones it) with no local changes. Anything else, such as a
-- development checkout picked with REX_CLUTCH_PATH, is reported as skipped and left alone.
local Config = require("clutch.core.config")
local Git = require("clutch.manage.git")
local Util = require("clutch.core.util")

---@class ClutchManageMe
local M = {}

M.NAME = "clutch.rex"

--- Every clutch.rex module a running operation may use. `preload()` requires them all before
--- clutch.rex changes its own checkout, so a run never mixes old and new code. (types.lua is
--- annotations only and bootstrap.lua runs before clutch.rex is set up; neither is listed.)
M.MODULES = {
  "clutch",
  "clutch.actions",
  "clutch.script",
  "clutch.ui",
  "clutch.core.config",
  "clutch.core.fs",
  "clutch.core.handlers",
  "clutch.core.loader",
  "clutch.core.process",
  "clutch.core.spec",
  "clutch.core.util",
  "clutch.manage",
  "clutch.manage.git",
  "clutch.manage.job",
  "clutch.manage.lock",
  "clutch.manage.me",
  "clutch.manage.oplock",
  "clutch.manage.runner",
  "clutch.manage.semver",
  "clutch.manage.shell",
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
---@param opts? {plugins?: string[]|string}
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
    return false, ("%s is not in the plugin root %s (a development checkout, e.g. REX_CLUTCH_PATH); update it with git yourself"):format(
      dir,
      Config.options.root
    )
  end
  if not Git.is_repo(dir) then
    return false, dir .. " is not a git checkout"
  end
  return true, nil
end

--- Whether clutch.rex may be changed now: in place (see `in_place`) and without local changes.
---@param me table
---@return boolean ok
---@return string? reason
---@return string? kind "location" or "dirty"
function M.manageable(me)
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
  return true, nil, nil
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
