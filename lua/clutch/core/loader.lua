local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Handlers = require("clutch.core.handlers")
local Source = require("clutch.core.source")
local Spec = require("clutch.core.spec")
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

---@type function? the main chunk of the config file that ran `M.startup`
M._config_chunk = nil

--- Whether `M.startup` has run to its end in this load of the config.
M._started = false

--- Whether this is a `rex do` script rather than a config load: Rex gives scripts `rex.args`
--- (and `rex.after`, `rex.wait`, ...), which a config load doesn't have.
---@return boolean
local function in_rex_script()
  return type(rex) == "table" and rex.args ~= nil
end

--- Remember the config file's main chunk, when this is a config load: the outermost Lua function
--- on the call stack is a file's main chunk, and this isn't a `rex do` script. Rex runs the config
--- file as a chunk and stops its load after five seconds; actions, keys, and events run later,
--- from Rex's own loop, with that chunk no longer on the stack. A `rex do` script, a callback,
--- or a coroutine that calls setup records nothing, so all its reads count as after the config
--- load. Outside Rex (the tests under LuaJIT and Lua 5.4), the outermost file counts as the config.
function M.record_config_chunk()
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
  local src = outer and type(outer.source) == "string" and outer.source:gsub("^@", "") or ""
  if in_rex_script() or not outer or outer.what ~= "main" or not src:find("%.lua$") then
    M._config_chunk = nil
    return
  end
  M._config_chunk = outer.func
end

--- Whether the config load is still running: the config file's main chunk is on the call stack,
--- so this call happens synchronously inside it (setup, eager loading, or the rest of the
--- config after setup). False inside a coroutine, which has its own stack, even one the config
--- load resumes: its reads get the per-file check (slower, never less safe).
---@return boolean
function M.in_config_load()
  local chunk = M._config_chunk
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

--- The directory of the files `Source.publish` has Rex read: one for each thing a config load
--- did for plugins, named after the SHA-256 of what it did.
---@return string
function M.did_dir()
  return Util.join(Config.options.state_dir, "config-load")
end

--- Give Rex what the config load did for plugins so far (`Source.did`), when there is something
--- it doesn't have yet. Only under Rex and only while the config loads: the hash that this
--- feeds is Rex's hash of that load, and a standalone Lua or a `rex do` script has none.
local function publish_did()
  if type(rex) ~= "table" or not Source.pending() or not M.in_config_load() then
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

---@return boolean
local function strict_enabled()
  return Config.options.security ~= nil and Config.options.security.strict_lockfile == true
end

--- The commit checked out in `dir`: read from `.git` without a process, or from git when the
--- ref layout is one `Git.head_commit` doesn't read.
---@param dir string
---@return string?
local function head_of(dir)
  local Git = require("clutch.manage.git")
  local head = Git.head_commit(dir)
  if head == nil then
    local res = Git.exec({ "rev-parse", "--verify", "-q", "HEAD" }, { cwd = dir, timeout = 5 })
    head = res and res.ok and Util.trim(res.stdout) or nil
  end
  return head
end

--- Verify lockfile integrity before loading when `security.strict_lockfile = true`: HEAD is the
--- locked commit, no tracked file is modified, and no untracked or ignored `.lua` file (which a
--- module root, `plugin/`, could reach) is in the checkout. Two git processes. On success,
--- records the verified commit in `plugin._.lock_verified` for `check_module_read`.
---@param plugin table
---@return boolean ok
---@return string? err
local function check_strict_lockfile_uncached(plugin)
  if not strict_enabled() then
    return true, nil
  end
  if plugin._.is_local or plugin.virtual or not plugin.dir then
    return true, nil
  end
  local Git = require("clutch.manage.git")
  local Lock = require("clutch.manage.lock")
  local locked = Lock.get(plugin)
  if not locked or not Git.is_full_sha(locked.commit) then
    return false, "strict_lockfile: plugin `" .. plugin.name .. "` has no valid locked commit in clutch-lock.json"
  end
  local head = Git.is_repo(plugin.dir) and head_of(plugin.dir) or nil
  if not head then
    return false, "strict_lockfile: plugin `" .. plugin.name .. "` is not a valid git repository"
  end
  if head ~= locked.commit then
    return false,
      "strict_lockfile: plugin `"
        .. plugin.name
        .. "` HEAD ("
        .. head:sub(1, 7)
        .. ") does not match lockfile ("
        .. locked.commit:sub(1, 7)
        .. ")"
  end
  -- `git status` failing says nothing about the working tree: refuse rather than call it clean.
  local tracked = Git.exec({ "status", "--porcelain", "--untracked-files=no" }, { cwd = plugin.dir, timeout = 5 })
  if not tracked or not tracked.ok then
    return false, "strict_lockfile: could not check the working tree of plugin `" .. plugin.name .. "`"
  end
  if Util.trim(tracked.stdout) ~= "" then
    return false, "strict_lockfile: plugin `" .. plugin.name .. "` has uncommitted modifications"
  end
  local lua = Git.exec(
    { "status", "--porcelain", "--untracked-files=all", "--ignored", "--", ":(glob,icase)**/*.lua" },
    { cwd = plugin.dir, timeout = 5 }
  )
  if not lua or not lua.ok then
    return false, "strict_lockfile: could not check the working tree of plugin `" .. plugin.name .. "`"
  end
  if Util.trim(lua.stdout) ~= "" then
    return false, "strict_lockfile: plugin `" .. plugin.name .. "` has Lua files that are not in the locked commit"
  end
  plugin._.lock_verified = head
  return true, nil
end

--- Remember a strict_lockfile rejection for the rest of this config load.
---@param plugin table
---@param err string
---@return boolean ok always false
---@return string err
local function reject(plugin, err)
  plugin._.lock_rejected = err
  plugin._.lock_verified = nil
  plugin._.error = err
  Util.log("error", err)
  return false, err
end

--- `check_strict_lockfile_uncached`, remembering a rejection (with the plugin's error) for the
--- rest of this config load, so a rejected plugin stays rejected and git runs once for it.
---@param plugin table
---@return boolean ok
---@return string? err
local function check_strict_lockfile(plugin)
  if plugin._.lock_rejected then
    return false, plugin._.lock_rejected
  end
  local ok, err = check_strict_lockfile_uncached(plugin)
  if not ok then
    ---@cast err string
    return reject(plugin, err)
  end
  return ok, err
end

--- The verified commit's tree: path -> `{ mode, oid }` for each blob, from one `git ls-tree`.
--- A commit's tree never changes, so it is kept while the plugin stays verified at that commit.
---@param plugin table
---@return table<string, {mode: string, oid: string}>?
local function locked_tree(plugin)
  local commit = plugin._.lock_verified
  local cached = plugin._.lock_tree
  if cached and cached.commit == commit then
    return cached.entries
  end
  local Git = require("clutch.manage.git")
  local res = Git.exec({ "ls-tree", "-r", "-z", "--full-tree", commit }, { cwd = plugin.dir, timeout = 5 })
  if not res or not res.ok then
    return nil
  end
  local entries = {}
  local out, pos = res.stdout, 1
  while pos <= #out do
    local stop = out:find("\0", pos, true) or (#out + 1)
    local mode, kind, oid, path = out:sub(pos, stop - 1):match("^(%d+) (%a+) (%x+)\t(.*)$")
    if kind == "blob" then
      entries[path] = { mode = mode, oid = oid }
    end
    pos = stop + 1
  end
  plugin._.lock_tree = { commit = commit, entries = entries }
  return entries
end

--- Under `strict_lockfile`, check a module file that a plugin is about to read for the first time
--- (a module from `require()`, or a `plugin/*.lua` file): its checkout may have changed since
--- `check_strict_lockfile`. HEAD is compared with the verified commit on every such read (read
--- from `.git`, no process). Outside the config load (`M.in_config_load`), the file is also read
--- once and compared with its blob in the verified commit, where it must be a regular file, and
--- the bytes are returned for the caller to compile instead of opening the file again. So a
--- modified file (staged or not), an untracked or ignored one, a tracked symlink, a file reached
--- through a directory link, and a change made after the check are all refused or never run.
--- Reads during the config load skip that and return no bytes. See docs/decisions.md 24.
---@param plugin table
---@param file string
---@return boolean ok
---@return string? err
---@return string? bytes the checked contents of `file`, when it was read
local function check_module_read(plugin, file)
  if not strict_enabled() or plugin._.is_local or plugin.virtual or not plugin.dir then
    return true, nil
  end
  if plugin._.lock_rejected then
    return false, plugin._.lock_rejected
  end
  if not plugin._.lock_verified then
    local ok, err = check_strict_lockfile(plugin)
    if not ok then
      return false, err
    end
  end
  local verified = plugin._.lock_verified
  local head = head_of(plugin.dir)
  if head ~= verified then
    return reject(
      plugin,
      ("strict_lockfile: plugin `%s` moved from %s to %s after it was verified"):format(
        plugin.name,
        tostring(verified):sub(1, 7),
        tostring(head):sub(1, 7)
      )
    )
  end
  if M.in_config_load() then
    return true, nil
  end
  local prefix = plugin.dir .. "/"
  if file:sub(1, #prefix) ~= prefix then
    return reject(plugin, "strict_lockfile: " .. file .. " is outside plugin `" .. plugin.name .. "`")
  end
  local rel = file:sub(#prefix + 1)
  local tree = locked_tree(plugin)
  if not tree then
    return reject(plugin, "strict_lockfile: could not list the locked commit of plugin `" .. plugin.name .. "`")
  end
  local entry = tree[rel]
  if not entry then
    return reject(
      plugin,
      "strict_lockfile: " .. rel .. " in plugin `" .. plugin.name .. "` is not in the locked commit"
    )
  end
  if entry.mode ~= "100644" and entry.mode ~= "100755" then
    return reject(
      plugin,
      "strict_lockfile: " .. rel .. " in plugin `" .. plugin.name .. "` is not a regular file in the locked commit"
    )
  end
  -- Read the file once; the caller compiles these bytes, so a change after this check can't run.
  local bytes = Fs.read_file(file)
  local Git = require("clutch.manage.git")
  local blob = bytes and Git.exec({ "cat-file", "blob", entry.oid }, { cwd = plugin.dir, timeout = 5 })
  if not blob or not blob.ok then
    return reject(plugin, "strict_lockfile: could not check " .. rel .. " in plugin `" .. plugin.name .. "`")
  end
  if blob.stdout ~= bytes then
    return reject(
      plugin,
      "strict_lockfile: " .. rel .. " in plugin `" .. plugin.name .. "` differs from the locked commit"
    )
  end
  return true, nil, bytes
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
--- the file itself, through `Source.load`, so that Rex counts the file as part of the config:
--- every read during the config load comes this way (`check_module_read` returns no bytes then).
---@param file string
---@param bytes string?
---@return function? chunk
---@return string? err
local function compile(file, bytes)
  if not bytes then
    return Source.load(file)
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
      if file and M.held_back_now(plugin) then
        return "\n\t[clutch] not loading `" .. plugin.name .. "`: " .. plugin._.held_back
      end
      if file then
        -- The same integrity check as `M.load`: require() must not run what loading refuses.
        -- Then the module itself, like every module read after it.
        local ok_lock, lock_err, bytes = check_strict_lockfile(plugin)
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
          M._load_deps(plugin)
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
      elseif M.held_back_now(plugin) then
        -- its build hasn't run for this checkout, or its submodules aren't set up; `M.startup`
        -- warned about it
      else
        if check_strict_lockfile(plugin) then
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

---@param plugin table
---@param opts? ClutchLoadOpts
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
  end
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

  -- Apply declarative Rex modes, settings, actions, and keys
  Handlers.apply_config_fields(plugin)
  Handlers.register_actions(plugin, M, false)
  Handlers.register_keys(plugin, M, false)

  -- Run config / setup(opts)
  run_config(plugin)

  local elapsed = math.max(0, Util.now_ms() - start_ms)
  M._loading[plugin.name] = nil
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
  M._load_deps(plugin, opts)
  M._finish_load(plugin, reason, start_ms)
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
  for _, plugin in ipairs(held) do
    local fix = plugin._.needs_build and ("Run Plugins: Sync or Plugins: Build, or `%s`"):format(Builds.build_command())
      or "Run Plugins: Update or Plugins: Restore to finish setting them up"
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
---@return boolean
function M.held_back_now(plugin)
  if plugin._.held_back then
    return true
  end
  if not plugin._.installed or not plugin.dir or require("clutch.manage.builds").exempt(plugin) then
    return false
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
  M.record_config_chunk()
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

  -- 4. Give Rex what all of that did, so its hash of the config changes when it does.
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
  M._loading = {}
  M._mod_owners = {}
  M._roots = {}
  M._started = false
  Source.reset()
end

return M
