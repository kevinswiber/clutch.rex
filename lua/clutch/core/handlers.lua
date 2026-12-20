local Approval = require("clutch.manage.approval")
local Config = require("clutch.core.config")
local Source = require("clutch.core.source")
local Spec = require("clutch.core.spec")
local Strict = require("clutch.core.strict")
local Util = require("clutch.core.util")

---@class ClutchCoreHandlers
local M = {}

local function has_rex()
  return type(rex) == "table"
end

--- Normalize a single key spec entry into { key, target, args, desc }.
---@param entry any
---@return {key: string, target: string|function, args?: table, desc?: string}?
local function normalize_key(entry)
  if type(entry) ~= "table" then
    return nil
  end
  local key = entry[1] or entry.key
  local target = entry[2] or entry.action or entry.run
  if type(key) ~= "string" or key == "" or target == nil then
    return nil
  end
  local args = entry.args
  if args == nil and type(entry[3]) == "table" then
    args = entry[3]
  end
  return {
    key = key,
    target = target,
    args = args,
    desc = entry.desc,
  }
end

--- Apply declarative `modes` and `settings` for a plugin.
---
--- Whether a plugin gets what its spec declares depends on more than the files Rex reads (is
--- it installed, built, wanted), so each thing registered here and below is recorded with
--- `Source.did` for Rex servers that hash files.
---@param plugin table
function M.apply_config_fields(plugin)
  plugin._.registered = plugin._.registered or { keys = {}, actions = {}, modes = {}, settings = {} }

  local modes = Spec.resolve_map(plugin, "modes")
  for mode_name, mode_opts in pairs(modes) do
    if not plugin._.registered.modes[mode_name] then
      plugin._.registered.modes[mode_name] = mode_opts
      Source.did("mode", plugin.name, mode_name, mode_opts)
      if has_rex() and type(rex.mode) == "function" then
        if type(mode_opts) == "table" then
          rex.mode(mode_name, mode_opts)
        elseif mode_opts == true then
          rex.mode(mode_name)
        end
      end
    end
  end

  if Strict.hold_reason(plugin) then
    return
  end
  local settings = Spec.resolve_map(plugin, "settings")
  local setting_keys = Util.tbl_keys(settings)
  table.sort(setting_keys)
  for _, setting_key in ipairs(setting_keys) do
    if plugin._.registered.settings[setting_key] == nil then
      local val = settings[setting_key]
      plugin._.registered.settings[setting_key] = val
      Source.did("set", plugin.name, setting_key, val)
      if has_rex() and type(rex.set) == "function" then
        rex.set(setting_key, val)
      end
    end
  end
end

-- Lazy triggers may predate a refusal at activation.
-- Never fall through to the inline callback after refusing activation.
local function activate(plugin, loader, reason)
  if not plugin._.loaded then
    loader.load(plugin, reason)
    if not plugin._.loaded and (Approval.enabled() or plugin._.lock_rejected) then
      error("Plugin `" .. plugin.name .. "` is held back. Check Plugins: Status and reload", 0)
    end
  end
end

--- Register declarative `actions` for a plugin.
--- For lazy plugins, wraps `run` so the plugin loads on first invocation.
---@param plugin table
---@param loader table
---@param is_lazy boolean
function M.register_actions(plugin, loader, is_lazy)
  plugin._.registered = plugin._.registered or { keys = {}, actions = {}, modes = {}, settings = {} }
  local actions = Spec.resolve_list(plugin, "actions")

  for _, def in ipairs(actions) do
    if type(def) == "table" and type(def.name) == "string" and def.name ~= "" then
      if not plugin._.registered.actions[def.name] then
        local real_run = def.run
        local method_name = def.method
        local action_def = Util.deepcopy(def)
        action_def.method = nil
        action_def.title = action_def.title or def.name

        action_def.run = function(ctx, args)
          if is_lazy then
            activate(plugin, loader, { action = def.name })
          end
          if type(real_run) == "function" then
            return real_run(ctx, args)
          end
          -- If no inline run was provided, resolve method from plugin's main module
          local main = loader.get_main(plugin)
          if main then
            local mod = require(main)
            local fn = type(mod) == "table" and (mod[def.name] or (type(method_name) == "string" and mod[method_name]))
            if type(fn) == "function" then
              return fn(ctx, args)
            end
          end
          error("Action `" .. def.name .. "` in plugin `" .. plugin.name .. "` has no runnable handler.", 0)
        end

        plugin._.registered.actions[def.name] = action_def
        Source.did("action", plugin.name, def.name, action_def)
        if has_rex() and type(rex.action) == "function" then
          rex.action(action_def)
        end
      end
    end
  end
end

--- Register declarative `keys` for a plugin.
--- For lazy plugins, binds a wrapper function that loads the plugin first.
---@param plugin table
---@param loader table
---@param is_lazy boolean
function M.register_keys(plugin, loader, is_lazy)
  plugin._.registered = plugin._.registered or { keys = {}, actions = {}, modes = {}, settings = {} }
  local keys = Spec.resolve_list(plugin, "keys")

  for _, raw in ipairs(keys) do
    local k = normalize_key(raw)
    if k and not plugin._.registered.keys[k.key] then
      plugin._.registered.keys[k.key] = k
      Source.did("key", plugin.name, k.key, k.target, k.args)
      if has_rex() and type(rex.bind) == "function" then
        if is_lazy and not plugin._.loaded then
          if type(k.target) == "function" then
            rex.bind(k.key, function(ctx, ev)
              activate(plugin, loader, { key = k.key })
              return k.target(ctx, ev)
            end)
          elseif type(k.target) == "string" then
            -- Rex mode bindings ("mode/key") only allow action names, never functions.
            -- Direct action-name binding also applies when the target is a declared lazy action
            -- on this plugin (its action wrapper already lazy-loads) or a built-in dotted action.
            local is_mode_key = k.key:find("/", 1, true) ~= nil
            local is_builtin = k.target:find(".", 1, true) ~= nil
            if plugin._.registered.actions[k.target] or is_mode_key or is_builtin then
              if k.args ~= nil then
                rex.bind(k.key, k.target, k.args)
              else
                rex.bind(k.key, k.target)
              end
            else
              rex.bind(k.key, function()
                activate(plugin, loader, { key = k.key })
                if type(rex.invoke) == "function" then
                  -- A string: this closure is only made in the string branch above.
                  return rex.invoke(k.target --[[@as string]], k.args or {})
                end
              end)
            end
          end
        else
          if type(k.target) == "function" then
            rex.bind(k.key, k.target)
          elseif k.args ~= nil then
            rex.bind(k.key, k.target, k.args)
          else
            rex.bind(k.key, k.target)
          end
        end
      end
    end
  end
end

--- Actions and keys can both be functions. Resolve them in order and stop
--- if the first function tried to read a module that Clutch refused.
---@param plugin table
---@param loader table
---@param is_lazy boolean
function M.register_triggers(plugin, loader, is_lazy)
  M.register_actions(plugin, loader, is_lazy)
  if not Strict.hold_reason(plugin) then
    M.register_keys(plugin, loader, is_lazy)
  end
end

--- Register upfront lazy triggers (actions & keys) for all lazy plugins during startup,
--- because Rex registers actions and bindings while loading `init.lua`.
---@param loader table
function M.setup(loader)
  for _, plugin in pairs(Config.plugins) do
    if plugin._.cond ~= false and plugin._.installed and plugin.lazy and not Strict.hold_reason(plugin) then
      M.register_triggers(plugin, loader, true)
      -- A later rescan can find a newly installed plugin that missed
      -- this startup. Its lazy triggers need a reload before use.
      if not Strict.hold_reason(plugin) then
        plugin._.on_demand = true
      end
    end
  end
end

return M
