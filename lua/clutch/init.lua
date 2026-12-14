-- clutch.rex: A lazy.nvim-inspired plugin manager for Rex (Lua 5.1 / GopherLua).
local Actions = require("clutch.actions")
local Config = require("clutch.core.config")
local Job = require("clutch.manage.job")
local Loader = require("clutch.core.loader")
local Lock = require("clutch.manage.lock")
local Manage = require("clutch.manage")
local Platform = require("clutch.core.platform")
local Spec = require("clutch.core.spec")
local Util = require("clutch.core.util")

---@class Clutch
local M = {}

M.version = Config.version

--- Prefix detached job commands with an executable. Cleared by setup().
---@param path string?
function M.set_job_launcher(path)
  assert(path == nil or (Platform.is_abs(path) and not path:find("%z")), "expected an absolute launcher path")
  Job.launcher = path
end

--- Set by bin/clutch.lua while it runs the user's config: {config: string, sentinel: string}.
---@type table?
M._script = nil

--- The config file that called setup(): the outermost Lua file on the call stack.
---@return string?
local function config_file()
  local found
  for level = 2, 50 do
    local info = debug.getinfo(level, "S")
    if not info then
      break
    end
    -- Standard Lua prefixes file sources with "@"; GopherLua gives the bare path.
    local src = type(info.source) == "string" and info.source:gsub("^@", "") or ""
    if Platform.is_abs(src) and not src:find("\n", 1, true) and src:find("%.lua$") then
      found = src
    end
  end
  return found
end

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
  Job.launcher = nil
  Loader.reset()
  Lock.reset()

  Config.stats.start_ms = start_ms
  Config.setup(options)
  Config.config_file = (M._script and M._script.config) or config_file()

  -- Parse specs, merge fragments, and scan installed state.
  Spec.load(Config.options.spec)

  -- `bin/clutch.lua` runs the config only to read the spec: stop before loading plugins.
  if M._script then
    if Config.spec then
      Config.spec:report()
    end
    M._script.captured = true
    error(M._script.sentinel, 0)
  end

  -- Optional install of missing plugins (off by default). Never waits on git: it starts a
  -- background run of bin/clutch.lua, which reloads the config when it's done.
  local auto = Config.options.install.missing and os.getenv("REX_CLUTCH_NO_INSTALL") ~= "1"
  local installing = false
  if auto then
    installing = Job.install_missing().started
  end

  if Config.spec then
    Config.spec:report()
  end

  -- Install package.loaders hook, run init hooks, register lazy triggers, and load eager plugins.
  Loader.startup()

  -- With install.missing, plugins held back for a build get one in the background too, unless
  -- an install just started (it builds what it installs, and its reload comes back here).
  if auto and not installing then
    local names = {}
    for _, plugin in pairs(Config.plugins) do
      if plugin._.needs_build then
        names[#names + 1] = plugin.name
      end
    end
    table.sort(names)
    Job.build_needed(names)
  end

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

--- Call a configuration action on the server that owns the remote session.
--- A successful reply can omit result. Leave client_actions for the caller to inspect.
---@param ctx RexContext
---@param name string
---@param args? table
---@return RexClientActionResult? reply
---@return string? error
function M.remote_action(ctx, name, args)
  if Loader.in_config_load() then
    return nil, "cannot call a remote action during config load"
  end
  if type(ctx) ~= "table" or type(ctx.server) ~= "string" or ctx.server == "" then
    return nil, "remote action requires ctx.server"
  end
  if ctx.block_id and not ctx.session_id then
    return nil, "a block requires a session"
  end
  if type(name) ~= "string" or not name:match("^[a-z0-9_]+$") then
    return nil, "expected a Rex configuration action name"
  end
  if type(rex) ~= "table" or type(rex.server) ~= "function" then
    return nil, "rex.server is unavailable"
  end

  -- The app has its own client ID on that connection. Let Rex supply it and the API origin.
  -- Looking up a disconnected server can raise, and a failed call can also return nil, err.
  local ok, reply, err = pcall(function()
    return rex.server(ctx.server).call("client.action", {
      action = name,
      args = args,
      session_id = ctx.session_id,
      block_id = ctx.block_id,
    })
  end)
  if not ok then
    return nil, tostring(reply)
  end
  if type(reply) ~= "table" then
    return nil, err or "no reply from remote action"
  end
  return reply, nil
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
