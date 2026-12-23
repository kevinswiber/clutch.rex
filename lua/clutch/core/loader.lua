local Approval = require("clutch.manage.approval")
local Block = require("clutch.core.block")
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Handlers = require("clutch.core.handlers")
local Source = require("clutch.core.source")
local Spec = require("clutch.core.spec")
local Strict = require("clutch.core.strict")
local Util = require("clutch.core.util")

---@class ClutchCoreLoader
local M = {}

---@class ClutchLoadOpts
---@field force? boolean load a plugin whose `cond` is false

---@type table<string, boolean>
M._loading = {}

---@type table<string, string> -- modname -> plugin name
M._mod_owners = {}

---@type boolean
M._loader_installed = false

---@type table<string, string[]> -- plugin dir -> module search roots
M._roots = {}

--- Directories a plugin's modules are loaded from, in order.
--- A plugin with a `rex/lua/` directory uses only that, so a repo that also ships Neovim code
--- under `lua/` never mixes the two. Otherwise modules come from `lua/`, then the repo root.
---@param dir string
---@return string[]
function M.module_roots(dir)
  local roots = M._roots[dir]
  if not roots then
    local rex_lua = Util.join(dir, "rex", "lua")
    if Fs.is_dir(rex_lua) then
      roots = { rex_lua }
    else
      roots = { Util.join(dir, "lua"), dir }
    end
    if Fs.is_dir(dir) then
      M._roots[dir] = roots
    end
  end
  return roots
end

--- Find a Lua module file inside a plugin directory, searching `M.module_roots(dir)` for
--- `<root>/<rel>.lua` then `<root>/<rel>/init.lua`.
---@param dir string
---@param modname string
---@return string?
function M.find_mod_file(dir, modname)
  if not dir or dir == "" then
    return nil
  end
  local rel = modname:gsub("%.", "/")
  for _, root in ipairs(M.module_roots(dir)) do
    for _, path in ipairs({ Util.join(root, rel .. ".lua"), Util.join(root, rel, "init.lua") }) do
      if Fs.fast_file_exists(path) then
        return path
      end
    end
  end
  return nil
end

---@type function? the main chunk of the config file that called `setup`
M._config_chunk = nil

--- Whether setup ran in a config file under Rex, on its own stack or in a coroutine. From then
--- on Rex gets checked files on any stack (decision 32). The registration record asks Rex instead
--- (`publish_did`).
local feeds_hash = false

--- Whether `M.startup` has run to its end in this load of the config.
M._started = false

--- Whether this is a `rex do` script rather than a config load: only a script has `rex.args`.
--- Don't ask for a function instead. Rex can give one to config loads later, as 1.1.0-preview.2
--- did with `rex.after`, `rex.sleep`, `rex.lock`, `rex.time` and `rex.time_left`.
---@return boolean
local function in_rex_script()
  return type(rex) == "table" and rex.args ~= nil
end

--- Rex runs the config file as a chunk on the main thread. Actions, keys and events run
--- later from Rex's own loop. A script, a callback or a coroutine that calls setup gets
--- the per-file checks. Outside Rex the outermost file on the main thread counts as the config.
function M.record_config_chunk()
  M._config_chunk = nil
  feeds_hash = false
  if in_rex_script() then
    return
  end
  local outer
  local level = 2
  while true do
    local info = debug.getinfo(level, "Sf")
    if not info then
      break
    end
    if info.what ~= "C" then
      outer = info
    end
    level = level + 1
  end
  if outer and outer.what == "main" and type(outer.source) == "string" and outer.source:find("%.lua$") then
    -- GopherLua also calls a coroutine's entry function "main". Keep feeding the hash
    -- there, but never let that skip a file check or reuse an approval's origin check.
    feeds_hash = type(rex) == "table"
    -- On the main thread Rex and LuaJIT return nil. A LuaJIT built with Lua 5.2 compatibility
    -- returns the thread and true.
    local co, main = coroutine.running()
    if not co or main then
      M._config_chunk = outer.func
    end
  end
end

---@param chunk function?
---@return boolean
local function on_stack(chunk)
  if not chunk then
    return false
  end
  local level = 2
  while true do
    local info = debug.getinfo(level, "f")
    if not info then
      break
    end
    if info.func == chunk then
      return true
    end
    level = level + 1
  end
  return false
end

--- Whether this call happens synchronously inside the config file, including after setup.
--- A coroutine has its own stack and gets the per-file check even if the config resumed it.
---@return boolean
function M.in_config_load()
  return on_stack(M._config_chunk)
end

--- The directory of the files `Source.publish` has Rex read: one for each thing a config load
--- did for plugins, named after the SHA-256 of what it did.
---@return string
function M.did_dir()
  return Util.join(Config.options.state_dir, "config-load")
end

--- Whether Rex is still loading the config file, asked from any stack. `rex.modes` only lists
--- modes, and Rex documents it as an error once the file has loaded. Use this for the hash
--- alone. A file check may be skipped only on the config's own stack (`M.in_config_load`).
---@return boolean
local function rex_is_loading()
  return type(rex) == "table" and not in_rex_script() and (pcall(rex.modes))
end

--- Give Rex what the config load did for plugins so far (`Source.did`), when there is something
--- it doesn't have yet. Only Rex can use it, and only during a config load. A coroutine
--- started by an action can have the same stack as one the config started, and a chunk can have
--- any name, so ask Rex and not the stack.
local function publish_did()
  if not Source.pending() or not rex_is_loading() then
    return
  end
  local ok, err = Source.publish(M.did_dir())
  if not ok then
    Util.log(
      "warn",
      "Rex apps may keep their old keys after a plugin is installed or removed, until the config is reloaded "
        .. "from the app: "
        .. tostring(err)
    )
  end
end

--- Config-load module reads still skip the per-file blob check (decision 24).
---@param plugin table
---@param file string
local function check_module_read(plugin, file)
  return Config.time_checkout(Strict.read, plugin, file, M.in_config_load)
end

---@type string? what goes before a file path to name a chunk the way `loadfile` does
local file_chunk_prefix

--- Compile a module file: from `bytes` when `check_module_read` verified them, named the way
--- `loadfile` names the file (`@path` in LuaJIT; GopherLua uses the name as is), so the chunk
--- compiles the same way and errors, line numbers, tracebacks, and `M.record_config_chunk` see the
--- same thing. Both runtimes treat the start of a file and of a string alike (LuaJIT skips a
--- UTF-8 BOM and a first line starting with `#!` in either, GopherLua in neither), so the bytes go
--- in as they are; `tests/strict_read_locked_spec.lua` compares the two. Else from
--- the file itself, through `Source.load`, so older Rex servers count it as part of the config.
---@param file string
---@param bytes string?
---@return function? chunk
---@return string? err
local function compile(file, bytes)
  if not bytes then
    return Source.load(file)
  end
  if feeds_hash then
    -- The config can resume a coroutine or return from one between setup and require.
    -- Give Rex the file even on a different stack. Discard the searcher's chunk and
    -- run only the verified bytes. After config load the hash is already settled.
    Source.note(file)
  end
  if not file_chunk_prefix then
    -- A literal that always compiles.
    local _, msg = pcall(loadstring("error('x')", "@f") --[[@as function]])
    file_chunk_prefix = tostring(msg):sub(1, 2) == "@f" and "" or "@"
  end
  return loadstring(bytes, file_chunk_prefix .. file)
end

--- Custom Lua 5.1 package.loaders entry.
--- Resolves modules from loaded plugins and transparently lazy-loads unloaded plugins on `require()`.
---@param modname string
---@return function|string
function M.package_loader(modname)
  if type(modname) ~= "string" or modname == "" then
    return "\n\t[clutch] invalid module name"
  end

  -- 1. Check currently loading or already-loaded plugins first.
  for _, plugin in pairs(Config.plugins) do
    if plugin.dir and not plugin.virtual and (plugin._.loaded or M._loading[plugin.name]) then
      local file = M.find_mod_file(plugin.dir, modname)
      if file and M.held_back_now(plugin) then
        -- A run started changing its checkout after it loaded (or while it loads): no new reads.
        return "\n\t[clutch] not reading `" .. modname .. "` from `" .. plugin.name .. "`: " .. plugin._.held_back
      end
      if file then
        local ok_lock, lock_err, bytes = check_module_read(plugin, file)
        if not ok_lock then
          return "\n\t[clutch] " .. lock_err
        end
        M._mod_owners[modname] = plugin.name
        local chunk, err = compile(file, bytes)
        if not chunk then
          error("Error loading module '" .. modname .. "' from " .. file .. ": " .. tostring(err), 0)
        end
        return chunk
      end
    end
  end

  -- 2. Check installed, enabled, cond-passing unloaded plugins (auto lazy-load on require!).
  for _, plugin in pairs(Config.plugins) do
    if
      plugin.dir
      and not plugin.virtual
      and plugin._.installed
      and plugin._.cond ~= false
      and not plugin._.held_back
      and not plugin._.loaded
      and not M._loading[plugin.name]
    then
      local file = M.find_mod_file(plugin.dir, modname)
      if file and M.held_back_now(plugin, nil, "load") then
        return "\n\t[clutch] not loading `" .. plugin.name .. "`: " .. plugin._.held_back
      end
      if file then
        -- The same integrity check as `M.load`: require() must not run what loading refuses.
        -- Then the module itself, like every module read after it.
        local ok_lock, lock_err, bytes = Strict.check(plugin)
        if ok_lock then
          ok_lock, lock_err, bytes = check_module_read(plugin, file)
        end
        if not ok_lock then
          return "\n\t[clutch] " .. lock_err
        end
        return function()
          local chunk, err = compile(file, bytes)
          if not chunk then
            error("Error loading module '" .. modname .. "' from " .. file .. ": " .. tostring(err), 0)
          end
          M._mod_owners[modname] = plugin.name
          local hold = M._load_one(plugin, { require = modname }, nil, chunk)
          if hold then
            error("Plugin `" .. plugin.name .. "` is held back: " .. hold, 0)
          end
          return package.loaded[modname]
        end
      end
    end
  end

  return "\n\tno plugin module '" .. modname .. "' in lazy plugins"
end

function M.ensure_config_lua_path()
  local lua_dir = Util.join(Config.options.config_dir, "lua")
  if lua_dir == "" then
    return
  end
  local p1 = lua_dir .. "/?.lua"
  local p2 = lua_dir .. "/?/init.lua"
  local additions = {}
  if not package.path:find(p1, 1, true) then
    additions[#additions + 1] = p1
  end
  if not package.path:find(p2, 1, true) then
    additions[#additions + 1] = p2
  end
  if #additions > 0 then
    package.path = table.concat(additions, ";") .. ";" .. package.path
  end
end

function M.install_package_loader()
  M.ensure_config_lua_path()
  if M._loader_installed then
    return
  end
  local loaders = package.loaders
  if type(loaders) == "table" then
    -- Insert after preload (1) and default Lua path (2) so user config overrides plugins,
    -- just like lazy.nvim inserts at position 3.
    local pos = math.min(3, #loaders + 1)
    table.insert(loaders, pos, M.package_loader)
    M._loader_installed = true
  end
end

--- Infer the main entry module name for a plugin.
---@param plugin table
---@return string?
function M.get_main(plugin)
  if plugin.main then
    return plugin.main
  end
  if not plugin.dir or plugin.virtual then
    return nil
  end

  -- Build candidate module names from plugin.name
  local base = plugin.name
  base = base:gsub("%.rex$", ""):gsub("%.lua$", ""):gsub("%-rex$", "")
  local stripped = base:gsub("^rex%-", ""):gsub("^rex_", "")

  local candidates = {}
  local seen = {}
  local function add(c)
    if c and c ~= "" and not seen[c] then
      seen[c] = true
      candidates[#candidates + 1] = c
    end
  end

  add(stripped)
  add(stripped:gsub("%-", "_"))
  add(stripped:gsub("%-", "."))
  add(base)
  add(base:gsub("%-", "_"))
  add(plugin.name)
  add(plugin.name:gsub("%-", "_"))

  for _, cand in ipairs(candidates) do
    if M.find_mod_file(plugin.dir, cand) then
      return cand
    end
  end

  -- Fallback: if the plugin's module directory (`rex/lua/` or `lua/`) holds a single module, use it.
  local lua_dir = M.module_roots(plugin.dir)[1]
  if Fs.is_dir(lua_dir) then
    local mods = {}
    for _, entry in ipairs(Fs.list_dir(lua_dir)) do
      if entry.type == "file" and entry.name:sub(-4) == ".lua" then
        mods[#mods + 1] = entry.name:sub(1, -5)
      elseif entry.type == "directory" and Fs.fast_file_exists(Util.join(entry.path, "init.lua")) then
        mods[#mods + 1] = entry.name
      end
    end
    if #mods == 1 then
      return mods[1]
    end
  end

  return nil
end

--- Source `<plugin.dir>/plugin/*.lua` auto-entry files if present.
---@param plugin table
local function source_plugin_dir(plugin)
  if not plugin.dir or plugin.virtual then
    return
  end
  local plugin_dir = Util.join(plugin.dir, "plugin")
  if not Fs.is_dir(plugin_dir) then
    return
  end
  for _, file in ipairs(Fs.list_files(plugin_dir, "*.lua")) do
    -- A run may have started changing the checkout since this load began: stop reading it.
    if M.held_back_now(plugin) then
      plugin._.error = ("Not sourcing %s for plugin `%s`: %s"):format(file, plugin.name, plugin._.held_back)
      Util.log("error", plugin._.error)
      return
    end
    -- A rejection marks the plugin; its error is already recorded and logged.
    local ok_lock, _, bytes = check_module_read(plugin, file)
    if not ok_lock then
      return
    end
    Util.try(function()
      local chunk, err = compile(file, bytes)
      if not chunk then
        error(err, 0)
      end
      chunk()
    end, {
      msg = "Failed to source " .. file .. " for plugin `" .. plugin.name .. "`",
      on_error = function(msg)
        plugin._.error = msg
        Util.log("error", msg)
      end,
    })
  end
end

---@param plugin table
local function run_config(plugin)
  local has_opts = Spec.has_field(plugin, "opts")
  local opts = Spec.resolve_opts(plugin)
  if Strict.hold_reason(plugin) then
    return
  end

  if type(plugin.config) == "function" then
    Util.try(function()
      plugin.config(plugin, opts)
    end, {
      msg = "Failed to run `config` for plugin `" .. plugin.name .. "`",
      on_error = function(msg)
        plugin._.error = msg
        Util.log("error", msg)
      end,
    })
    return
  end

  if plugin.config == true or (plugin.config == nil and has_opts) then
    local main = M.get_main(plugin)
    if not main then
      local msg = "Could not determine `main` module for plugin `" .. plugin.name .. "`"
      plugin._.error = msg
      Util.log("error", msg)
      return
    end
    Util.try(function()
      local mod = require(main)
      if Strict.hold_reason(plugin) then
        return
      end
      if type(mod) == "table" and type(mod.setup) == "function" then
        mod.setup(opts)
      elseif type(mod) == "table" and type(mod.register) == "function" then
        mod.register(opts)
      else
        error("Module `" .. main .. "` does not expose a `setup(opts)` or `register(opts)` function", 0)
      end
    end, {
      msg = "Failed to setup plugin `" .. plugin.name .. "` (main: `" .. main .. "`)",
      on_error = function(msg)
        plugin._.error = msg
        Util.log("error", msg)
      end,
    })
  end
end

--- Load one or more plugins immediately (with dependencies, plugin/*.lua, handlers, and config).
--- Accepts a plugin name/table, a list of them, or `{ plugins = ... }` (matching lazy.nvim).
---@param plugins string|table|(string|table)[]
---@param reason? table
---@param opts? ClutchLoadOpts
function M.load(plugins, reason, opts)
  if type(plugins) == "table" and plugins.plugins ~= nil and not plugins.name then
    plugins = plugins.plugins
  end
  local list
  if type(plugins) == "string" or (type(plugins) == "table" and plugins.name) then
    list = { plugins }
  else
    list = plugins or {}
  end

  for _, item in ipairs(list) do
    -- A name that no plugin has stays nil (`a and b or c` would fall back to the name).
    ---@type table?
    local plugin
    if type(item) == "string" then
      plugin = Config.plugins[item]
    else
      plugin = item
    end
    if not plugin then
      Util.log("error", "Plugin not found: " .. tostring(item))
    elseif not plugin._.loaded and not M._loading[plugin.name] then
      if not plugin._.installed then
        Util.log("warn", "Plugin `" .. plugin.name .. "` is not installed (run `clutch_install` or `clutch_sync`).")
      elseif plugin._.cond == false and not (opts and opts.force) then
        -- skipped by cond
      elseif M.held_back_now(plugin, nil, "load") then
        -- its build hasn't run for this checkout, or its submodules aren't set up; `M.startup`
        -- warned about it
      else
        if Strict.check(plugin) then
          M._load_one(plugin, reason or { manual = true }, opts)
        end
      end
    end
  end

  -- A load the config asks for after `setup()` returned is part of the config load too. Not
  -- while startup runs (it tells Rex once, at its end) or inside another plugin's load.
  if M._started and next(M._loading) == nil then
    publish_did()
  end
end

-- A refused activation can already have put modules in package.loaded.
-- Discard those provisional results without calling deactivation hooks.
local function clear_modules(plugin, deactivating)
  for modname, owner in pairs(M._mod_owners) do
    if owner == plugin.name then
      package.loaded[modname] = nil
      if deactivating then
        package.preload[modname] = nil
      end
      M._mod_owners[modname] = nil
    end
  end
end

---@param plugin table
---@param reason table
---@param opts? ClutchLoadOpts
---@param chunk? function the module that initiated a lazy load
local function activate(plugin, reason, opts, chunk)
  for _, dep_name in ipairs(plugin.dependencies or {}) do
    local dep = Config.plugins[dep_name]
    if dep and not dep._.loaded then
      if M._loading[dep.name] then
        Util.log("warn", "Circular plugin dependency detected: " .. plugin.name .. " -> " .. dep.name)
      else
        M.load(dep, { dep = plugin.name }, opts)
      end
    end
    if dep and Approval.enabled() and Strict.hold_reason(dep) then
      plugin._.held_back = "Dependency `" .. dep_name .. "` is held back"
    end
    if Strict.hold_reason(plugin) then
      return
    end
  end

  if chunk then
    local mod = chunk(reason.require)
    if mod == nil then
      mod = true
    end
    -- Setup can require the initiating module again. This value is
    -- provisional until the whole activation succeeds.
    package.loaded[reason.require] = mod
  end

  -- A load runs the plugin's `config`, which may be a function in the spec that registers
  -- actions and keys with no file of the plugin's read.
  Source.did("load", plugin.name)

  -- A module or a callback in any of these steps can catch a refused
  -- require. Check the recorded decision before starting the next step.
  if not Strict.hold_reason(plugin) then
    source_plugin_dir(plugin)
  end
  if not Strict.hold_reason(plugin) then
    Handlers.apply_config_fields(plugin)
  end
  if not Strict.hold_reason(plugin) then
    Handlers.register_triggers(plugin, M, false)
  end
  if not Strict.hold_reason(plugin) then
    run_config(plugin)
  end
end

--- Eager loads and lazy require must unwind the same way, whether a
--- callback catches a refusal or lets it raise.
---@param plugin table
---@param reason table
---@param opts? ClutchLoadOpts
---@param chunk? function
---@return string? hold
function M._load_one(plugin, reason, opts, chunk)
  M._loading[plugin.name] = true
  local start_ms = Util.now_ms()
  local ok, err = pcall(activate, plugin, reason, opts, chunk)
  M._loading[plugin.name] = nil
  local hold = Strict.hold_reason(plugin)
  if not ok or hold then
    clear_modules(plugin, false)
    if not ok then
      error(err, 0)
    end
    return hold
  end

  local elapsed = math.max(0, Util.now_ms() - start_ms)
  plugin._.loaded = {
    time = elapsed,
    reason = reason,
  }
  Config.stats.plugins[plugin.name] = elapsed
end

---@return table[]
function M.get_start_plugins()
  local list = {}
  for _, plugin in pairs(Config.plugins) do
    if
      plugin._.installed
      and plugin._.cond ~= false
      and not plugin._.held_back
      and not plugin.lazy
      and not plugin._.loaded
    then
      list[#list + 1] = plugin
    end
  end
  table.sort(list, function(a, b)
    local ap = a.priority or 50
    local bp = b.priority or 50
    if ap ~= bp then
      return ap > bp
    end
    return a.name < b.name
  end)
  return list
end

--- Hold back plugins whose build hasn't succeeded for the commit they're on, or whose
--- submodules aren't set up for it: they don't load at all this time (no init, actions, keys,
--- or setup). Warns once per plugin.
---@return table[] held
function M.hold_back_unbuilt()
  local Builds = require("clutch.manage.builds")
  local held = Builds.hold_back()
  if Approval.enabled() then
    -- Decide before init or lazy registration, including when pkg.enabled
    -- is false. A plugin must not initialize with a held dependency either.
    local unchecked = {}
    for _, plugin in pairs(Config.plugins) do
      if Approval.required(plugin) and not plugin._.held_back then
        if not plugin._.installed then
          plugin._.held_back = "Review and approve installation first"
        else
          unchecked[#unchecked + 1] = plugin
        end
      end
    end
    -- No `init`, module or metadata of any plugin runs from here to the last verdict, so the
    -- checks of several plugins can be under way at once (`Strict.check_all`).
    Config.time_batch(Strict.check_all, unchecked, function(plugin, ok, err)
      if not ok then
        plugin._.held_back = err
      end
    end)
    local changed = true
    while changed do
      changed = false
      for _, plugin in pairs(Config.plugins) do
        if not plugin._.held_back then
          for _, name in ipairs(plugin.dependencies or {}) do
            local dep = Config.plugins[name]
            if dep and dep._.held_back then
              plugin._.held_back = "Dependency `" .. name .. "` is held back"
              changed = true
              break
            end
          end
        end
      end
    end
  end
  for _, plugin in ipairs(held) do
    local fix = plugin._.needs_build and ("Run Plugins: Sync or Plugins: Build, or `%s`"):format(Builds.build_command())
      or "Run Plugins: Update or Plugins: Restore to finish setting them up"
    if Approval.required(plugin) then
      fix = "Review the revision and build on this host"
    end
    if plugin._.explicit_dependency_hold then
      fix = fix .. ". Its dependency policy also needs attention: " .. plugin._.explicit_dependency_hold
    end
    Util.log("warn", ("Not loading `%s`: %s. %s."):format(plugin.name, plugin._.held_back, fix))
  end
  return held
end

--- Whether `plugin` is held back: since the config load (`M.hold_back_unbuilt`), or because a run
--- has since started changing its checkout (`Git.incomplete_reason`, a file read or two). Checked
--- on every activation, so a lazy plugin doesn't load from a checkout that changed under us, and
--- before every first read of a module or `plugin/*.lua` file from a plugin that is loaded or
--- loading, so a plugin already running reads nothing new from it either.
---@param plugin table
---@param seen? table
---@param activation? "load"|"reload" include dependencies whose normal load checks will be skipped
---@return boolean
function M.held_back_now(plugin, seen, activation)
  if Strict.hold_reason(plugin) then
    return true
  end
  if Approval.enabled() and plugin.dependencies then
    -- A dependency can lose permission after the config load, including
    -- while the parent waits for its first lazy action. Allow cycles.
    seen = seen or {}
    if seen[plugin] then
      return false
    end
    seen[plugin] = true
    for _, name in ipairs(plugin.dependencies) do
      local dep = Config.plugins[name]
      if dep and M.held_back_now(dep, seen, activation) then
        plugin._.held_back = "Dependency `" .. name .. "` is held back"
        return true
      end
    end
  end
  if not plugin._.installed or not plugin.dir or require("clutch.manage.builds").exempt(plugin) then
    return false
  end
  if Approval.required(plugin) then
    -- Reload calls init before trying to load dependencies. A new parent
    -- can also reuse an already active dependency without ever loading it.
    -- Recheck those trees here, not on each module read during startup.
    if activation == "reload" or (activation == "load" and plugin._.loaded and not M.in_config_load()) then
      local ok, reason = Strict.check(plugin)
      if not ok then
        plugin._.held_back = reason
      end
      return not ok
    end
    local approved, why = Config.time_checkout(Approval.active, plugin)
    if not approved or (plugin._.revision_verified and plugin._.revision_verified ~= approved) then
      plugin._.held_back = why or "The approved checkout moved. Reload before using it"
      return true
    end
  end
  local reason, detail = Config.time_checkout(require("clutch.manage.git").incomplete_reason, plugin)
  if not reason then
    return false
  end
  reason = detail and (reason .. " (" .. detail .. ")") or reason
  plugin._.held_back = reason
  local what = (plugin._.loaded or M._loading[plugin.name]) and "Not reading more modules from" or "Not loading"
  Util.log("warn", ("%s `%s`: %s."):format(what, plugin.name, reason))
  return true
end

--- Run startup sequence: init hooks -> lazy triggers -> eager plugins in priority order -> block
--- programs.
function M.startup()
  M.install_package_loader()
  M.hold_back_unbuilt()

  -- 1. Run `init` hooks for all enabled, cond-passing plugins (even if lazy).
  local all = Util.tbl_values(Config.plugins)
  table.sort(all, function(a, b)
    local ap = a.priority or 50
    local bp = b.priority or 50
    if ap ~= bp then
      return ap > bp
    end
    return a.name < b.name
  end)
  for _, plugin in ipairs(all) do
    if plugin._.cond ~= false and not plugin._.held_back and type(plugin.init) == "function" then
      Source.did("init", plugin.name)
      Util.try(function()
        plugin.init(plugin)
      end, {
        msg = "Failed to run `init` for plugin `" .. plugin.name .. "`",
        on_error = function(msg)
          plugin._.error = msg
          Util.log("error", msg)
        end,
      })
    end
  end

  -- 2. Register lazy triggers (actions and keys) so Rex knows about them right away.
  Handlers.setup(M)

  -- 3. Load all eager plugins in priority order.
  for _, plugin in ipairs(M.get_start_plugins()) do
    if not plugin._.loaded then
      M.load(plugin, { start = "start" })
    end
  end

  -- 4. Declare block programs, after the eager loads checked their plugins, and before the
  -- record goes to Rex, so that it has their lines.
  Block.declare_all(M)

  -- 5. Publish the record for Rex servers that hash files.
  M._started = true
  publish_did()
end

--- Deactivate a plugin and clear its loaded Lua modules from `package.loaded`.
---@param plugin string|table
function M.deactivate(plugin)
  if type(plugin) == "string" then
    plugin = Config.plugins[plugin]
  end
  if not plugin or not plugin._.loaded then
    return
  end

  local main = M.get_main(plugin)
  if main and type(package.loaded[main]) == "table" and type(package.loaded[main].deactivate) == "function" then
    Util.try(function()
      package.loaded[main].deactivate(plugin)
    end, "Failed to deactivate module `" .. main .. "`")
  end

  if type(plugin.deactivate) == "function" then
    Util.try(function()
      plugin.deactivate(plugin)
    end, "Failed to run `deactivate` for plugin `" .. plugin.name .. "`")
  end

  clear_modules(plugin, true)
  plugin._.loaded = nil
  plugin._.registered = nil
end

--- Reload a single plugin in-process.
---@param plugin string|table
function M.reload(plugin)
  if type(plugin) == "string" then
    plugin = Config.plugins[plugin]
  end
  if not plugin then
    error("Plugin not found", 0)
  end
  if plugin._.explicit_dependency_hold then
    Util.log("warn", "Not reloading `" .. plugin.name .. "`: " .. plugin._.explicit_dependency_hold)
    return
  end
  if Approval.enabled() and M.held_back_now(plugin, nil, "reload") then
    return
  end
  local was_loaded = plugin._.loaded ~= nil
  M.deactivate(plugin)
  if type(plugin.init) == "function" then
    plugin.init(plugin)
  end
  if was_loaded or not plugin.lazy then
    M.load(plugin, { reload = true })
  end
end

function M.reset()
  M._config_chunk = nil
  feeds_hash = false
  M._loading = {}
  M._mod_owners = {}
  M._roots = {}
  M._started = false
  Source.reset()
end

return M
