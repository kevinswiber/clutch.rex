-- clutch.rex: A lazy.nvim-inspired plugin manager for Rex (Lua 5.1 / GopherLua).
local Actions = require("clutch.actions")
local Config = require("clutch.core.config")
local Loader = require("clutch.core.loader")
local Lock = require("clutch.manage.lock")
local Manage = require("clutch.manage")
local Spec = require("clutch.core.spec")
local Util = require("clutch.core.util")

---@class Clutch
local M = {}

M.version = Config.version

--- Configure and start the Rex plugin manager.
---
--- Supports both calling styles from lazy.nvim:
---   require("clutch").setup(spec, opts)
---   require("clutch").setup({ spec = spec, ...opts })
---
---@param spec ClutchSpec|{spec?: ClutchSpec}
---@param opts? table
---@return table
function M.setup(spec, opts)
  local start_ms = Util.now_ms()

  local options
  if type(spec) == "table" and spec.spec ~= nil and opts == nil then
    options = Util.deepcopy(spec)
  else
    options = Util.deepcopy(opts or {})
    options.spec = spec
  end

  -- Clean state so `rex config reload` can re-run setup cleanly.
  Config.reset()
  Loader.reset()
  Lock.reset()

  Config.stats.start_ms = start_ms
  Config.setup(options)

  -- Parse specs, merge fragments, and scan installed state.
  Spec.load(Config.options.spec)

  -- Optional auto-install of missing plugins on startup (off by default).
  if Config.options.install.missing and os.getenv("REX_CLUTCH_NO_INSTALL") ~= "1" then
    local rounds = 0
    while rounds < 5 do
      rounds = rounds + 1
      local has_missing = false
      for _, plugin in pairs(Config.plugins) do
        if not plugin._.installed and not plugin._.is_local and not plugin.virtual and plugin.url then
          has_missing = true
          break
        end
      end
      if not has_missing then
        break
      end
      local res = Manage.install({ lockfile = true })
      if #(res.installed or {}) == 0 then
        break
      end
      -- Re-parse specs in case newly installed plugins provide `clutch.lua` or imported specs.
      Spec.load(Config.options.spec)
    end
  end

  if Config.spec then
    Config.spec:report()
  end

  -- Install package.loaders hook, run init hooks, register lazy triggers, and load eager plugins.
  Loader.startup()

  -- Register built-in `clutch*` Rex Command Palette / CLI actions.
  Actions.register()

  Config.stats.setup_ms = math.max(0, Util.now_ms() - start_ms)
  return M
end

---@return table[]
function M.plugins()
  local list = Util.tbl_values(Config.plugins)
  table.sort(list, function(a, b)
    return a.name < b.name
  end)
  return list
end

function M.load(plugins, reason, opts)
  return Loader.load(plugins, reason, opts)
end

function M.reload(plugin)
  return Loader.reload(plugin)
end

function M.deactivate(plugin)
  return Loader.deactivate(plugin)
end

function M.stats()
  return Manage.profile()
end

-- Expose management operations directly on `require("clutch")` (matching lazy.nvim).
M.install = Manage.install
M.update = Manage.update
M.sync = Manage.sync
M.clean = Manage.clean
M.restore = Manage.restore
M.check = Manage.check
M.build = Manage.build
M.log = Manage.log
M.status = Manage.status
M.health = Manage.health
M.verify = Manage.verify
M.profile = Manage.profile
M.shell = require("clutch.manage.shell")
M.reload_config = Manage.reload_config

return M
