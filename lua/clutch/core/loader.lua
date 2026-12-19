local Approval = require("clutch.manage.approval")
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

--- Rex can hash files read in a coroutine started by the config. This frame is only
--- for giving Rex those files and the registration record (decision 32).
---@type function?
local hash_chunk

--- Whether `M.startup` has run to its end in this load of the config.
M._started = false

--- Whether this is a `rex do` script rather than a config load: Rex gives scripts `rex.args`
--- (and `rex.after`, `rex.wait`, ...), which a config load doesn't have.
---@return boolean
local function in_rex_script()
  return type(rex) == "table" and rex.args ~= nil
end

--- Rex runs the config file as a chunk on the main thread. Actions, keys and events run
--- later from Rex's own loop. A script, a callback or a coroutine that calls setup gets
--- the per-file checks. Outside Rex the outermost file on the main thread counts as the config.
function M.record_config_chunk()
  M._config_chunk = nil
  hash_chunk = nil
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
    if type(rex) == "table" then
      hash_chunk = outer.func
    end
    -- On the main thread Rex and LuaJIT return nil, Lua 5.4 the thread and true.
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

--- Give Rex what the config load did for plugins so far (`Source.did`), when there is something
--- it doesn't have yet. Only Rex can use it, and only during a config load. A coroutine
--- started by an action can look the same, but Rex has settled its hash by then.
local function publish_did()
  if not Source.pending() or not on_stack(hash_chunk) then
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
  return Strict.read(plugin, file, M.in_config_load)
end

local load_string = loadstring or load

---@type string? what goes before a file path to name a chunk the way `loadfile` does
local file_chunk_prefix

---@type {bom: boolean, comment: boolean}? what this runtime's `loadfile` skips that `load` doesn't
local file_prefix_skips

--- What `loadfile` skips at the start of a file and the string compiler doesn't: a UTF-8 BOM and
--- a first line starting with `#` (a shebang). PUC Lua's `loadfile` skips the `#` line, keeping
--- its newline so line numbers stay right, and (from 5.2) the BOM; its `load` skips neither.
--- LuaJIT's lexer does the same for files and strings (the BOM, and a first line only when it
--- starts with `#!`), and GopherLua skips neither either way, so for them there is nothing to do.
---@return {bom: boolean, comment: boolean}
local function prefix_skips()
  if not file_prefix_skips then
    local puc = rawget(_G, "_GOPHER_LUA_VERSION") == nil
    file_prefix_skips = {
      bom = puc and _VERSION ~= "Lua 5.1" and load_string("\239\187\191return") == nil,
      comment = puc and load_string("#!\nreturn") == nil,
    }
  end
  return file_prefix_skips
end

--- `bytes` as this runtime's `loadfile` hands them to the compiler (see `prefix_skips`).
---@param bytes string
---@return string
local function as_loadfile_reads(bytes)
  local skips = prefix_skips()
  if skips.bom and bytes:sub(1, 3) == "\239\187\191" then
    bytes = bytes:sub(4)
  end
  if skips.comment and bytes:sub(1, 1) == "#" then
    local nl = bytes:find("\n", 1, true)
    bytes = nl and bytes:sub(nl) or ""
  end
  return bytes
end

--- Compile a module file: from `bytes` when `check_module_read` verified them, named the way
--- `loadfile` names the file (`@path` in PUC Lua and LuaJIT; GopherLua uses the name as is), and
--- without what `loadfile` would skip (`as_loadfile_reads`), so the chunk compiles the same way
--- and errors, line numbers, tracebacks, and `M.record_config_chunk` see the same thing. Else from
--- the file itself, through `Source.load`, so older Rex servers count it as part of the config.
---@param file string
---@param bytes string?
---@return function? chunk
---@return string? err
local function compile(file, bytes)
  if not bytes then
    return Source.load(file)
  end
  if on_stack(hash_chunk) then
    -- As for checked metadata, let Rex hash the file but discard the searcher's chunk.
    -- Only the bytes verified above may run.
    Source.note(file)
  end
  if not file_chunk_prefix then
    -- A literal that always compiles.
    local _, msg = pcall(load_string("error('x')", "@f") --[[@as function]])
    file_chunk_prefix = tostring(msg):sub(1, 2) == "@f" and "" or "@"
  end
  return load_string(as_loadfile_reads(bytes), file_chunk_prefix .. file)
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
        M._mod_owners[modname] = plugin.name
        return function()
          local chunk, err = compile(file, bytes)
          if not chunk then
            error("Error loading module '" .. modname .. "' from " .. file .. ": " .. tostring(err), 0)
          end
          local start_ms = Util.now_ms()
          M._loading[plugin.name] = true
          if not M._load_deps(plugin) then
            error("Plugin `" .. plugin.name .. "` is held back: " .. plugin._.held_back, 0)
          end
          local ok_mod, mod = pcall(chunk, modname)
          if not ok_mod then
            M._loading[plugin.name] = nil
            error(mod, 0)
          end
          if mod == nil then
            mod = true
          end
          package.loaded[modname] = mod
          M._finish_load(plugin, { require = modname }, start_ms)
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
  -- `package.searchers` on Lua 5.2+, where `package.loaders` is gone.
  ---@diagnostic disable-next-line: deprecated
  local loaders = package.loaders or package.searchers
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

-- Strict checks can refuse a dependency after its earlier grant check,
-- including inside a nested require. Keep that rejection for later loads.
local function rejected(plugin)
  if Approval.enabled() and plugin._.lock_rejected then
    plugin._.held_back = plugin._.lock_rejected
  end
  return plugin._.held_back
end

---@param plugin table
---@param opts? ClutchLoadOpts
---@return boolean
function M._load_deps(plugin, opts)
  for _, dep_name in ipairs(plugin.dependencies or {}) do
    local dep = Config.plugins[dep_name]
    if dep and not dep._.loaded then
      if M._loading[dep.name] then
        Util.log("warn", "Circular plugin dependency detected: " .. plugin.name .. " -> " .. dep.name)
      else
        M.load(dep, { dep = plugin.name }, opts)
      end
    end
    if dep and Approval.enabled() and rejected(dep) then
      plugin._.held_back = "Dependency `" .. dep_name .. "` is held back"
      M._loading[plugin.name] = nil
      return false
    end
  end
  return true
end

---@param plugin table
---@param reason table
---@param start_ms number
function M._finish_load(plugin, reason, start_ms)
  -- A load runs the plugin's `config`, which may be a function in the spec that registers
  -- actions and keys with no file of the plugin's read.
  Source.did("load", plugin.name)

  -- Source `<dir>/plugin/*.lua`
  source_plugin_dir(plugin)
  if Approval.enabled() and rejected(plugin) then
    M._loading[plugin.name] = nil
    return
  end

  -- Apply declarative Rex modes, settings, actions, and keys
  Handlers.apply_config_fields(plugin)
  Handlers.register_actions(plugin, M, false)
  Handlers.register_keys(plugin, M, false)

  -- Run config / setup(opts)
  run_config(plugin)

  local elapsed = math.max(0, Util.now_ms() - start_ms)
  M._loading[plugin.name] = nil
  if Approval.enabled() and rejected(plugin) then
    return
  end
  plugin._.loaded = {
    time = elapsed,
    reason = reason,
  }
  Config.stats.plugins[plugin.name] = elapsed
end

---@param plugin table
---@param reason table
---@param opts? ClutchLoadOpts
function M._load_one(plugin, reason, opts)
  M._loading[plugin.name] = true
  local start_ms = Util.now_ms()
  if M._load_deps(plugin, opts) then
    M._finish_load(plugin, reason, start_ms)
  end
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
    for _, plugin in pairs(Config.plugins) do
      if Approval.required(plugin) and not plugin._.held_back then
        if not plugin._.installed then
          plugin._.held_back = "Review and approve installation first"
        else
          local ok, err = Strict.check(plugin)
          if not ok then
            plugin._.held_back = err
          end
        end
      end
    end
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
  if rejected(plugin) then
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
    local approved, why = Approval.active(plugin)
    if not approved or (plugin._.revision_verified and plugin._.revision_verified ~= approved) then
      plugin._.held_back = why or "The approved checkout moved. Reload before using it"
      return true
    end
  end
  local reason, detail = require("clutch.manage.git").incomplete_reason(plugin)
  if not reason then
    return false
  end
  reason = detail and (reason .. " (" .. detail .. ")") or reason
  plugin._.held_back = reason
  local what = (plugin._.loaded or M._loading[plugin.name]) and "Not reading more modules from" or "Not loading"
  Util.log("warn", ("%s `%s`: %s."):format(what, plugin.name, reason))
  return true
end

--- Run startup sequence: init hooks -> lazy triggers -> eager plugins in priority order.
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

  -- 4. Publish the record for Rex servers that hash files.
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

  for modname, owner in pairs(M._mod_owners) do
    if owner == plugin.name then
      package.loaded[modname] = nil
      package.preload[modname] = nil
      M._mod_owners[modname] = nil
    end
  end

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
  hash_chunk = nil
  M._loading = {}
  M._mod_owners = {}
  M._roots = {}
  M._started = false
  Source.reset()
end

return M
