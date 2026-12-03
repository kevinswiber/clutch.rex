local Config = require("lazy.core.config")
local Fs = require("lazy.core.fs")
local Util = require("lazy.core.util")

---@class LazyCoreSpec
local M = {}

local Spec = {}
Spec.__index = Spec
M.Spec = Spec

---@param pkg string
---@return string
function M.get_name(pkg)
  local name = pkg:sub(-4) == ".git" and pkg:sub(1, -5) or pkg
  name = name:sub(-1) == "/" and name:sub(1, -2) or name
  local slash = name:reverse():find("/", 1, true)
  return slash and name:sub(#name - slash + 2) or name:gsub("[^%w%._%-]+", "_")
end

---@param spec? any
---@param opts? {load_pkgs?: boolean}
---@return table
function Spec.new(spec, opts)
  local self = setmetatable({
    plugins = {},
    disabled = {},
    ignore_installed = {},
    url_index = {},
    dir_index = {},
    modules = {},
    notifs = {},
    importing = nil,
    _dep_depth = 0,
    _parent_stack = {},
    _seen_tables = {},
    _pkg_loaded = {},
  }, Spec)
  if spec ~= nil then
    self:parse(spec, opts)
  end
  return self
end

function Spec:log(level, msg)
  self.notifs[#self.notifs + 1] = {
    level = level,
    msg = msg,
    file = self.importing,
  }
end

function Spec:error(msg)
  self:log("error", msg)
end

function Spec:warn(msg)
  self:log("warn", msg)
end

function Spec:report()
  for _, n in ipairs(self.notifs) do
    local prefix = n.file and ("[" .. n.file .. "] ") or ""
    Util.log(n.level, prefix .. n.msg)
  end
end

---@return string[]
function Spec:import_roots()
  local roots = {}
  local seen = {}
  local function add(p)
    p = Util.norm(p)
    if p ~= "" and not seen[p] then
      seen[p] = true
      roots[#roots + 1] = p
    end
  end
  add(Config.options.config_dir)
  add(Util.join(Config.options.config_dir, "lua"))
  for _, plugin in pairs(self.plugins) do
    if plugin.dir and not plugin.virtual then
      add(Util.join(plugin.dir, "lua"))
    end
  end
  return roots
end

---@param raw table
---@return string? name
---@return string? url
---@return string? dir
local function extract_identity(raw)
  local name = raw.name
  local url = raw.url
  local dir = raw.dir and Util.norm(raw.dir) or nil

  if type(raw[1]) == "string" and raw[1] ~= "" then
    local ref = raw[1]
    if ref:match("^https?://") or ref:match("^git@") or ref:match("^ssh://") or ref:match("^file://") then
      url = url or ref
    elseif ref:sub(1, 1) == "/" or ref:sub(1, 2) == "~/" or ref:sub(1, 2) == "./" then
      dir = dir or Util.norm(ref)
    else
      local slash = ref:find("/", 1, true)
      if slash then
        local slug = ref:sub(-4) == ".git" and ref:sub(1, -5) or ref
        name = name or M.get_name(slug)
        url = url or Config.options.git.url_format:format(slug)
      else
        name = name or ref
      end
    end
  end

  name = name or (url and M.get_name(url)) or (dir and M.get_name(dir))
  return name, url, dir
end

local function resolve_plugin_dir(plugin)
  if plugin.virtual then
    plugin.dir = nil
    plugin._.is_local = true
    return
  end
  if plugin._.explicit_dir then
    plugin.dir = Util.norm(plugin._.explicit_dir)
    plugin._.is_local = true
    return
  end

  local dev = plugin.dev
  if dev == nil and plugin.url then
    for _, pattern in ipairs(Config.options.dev.patterns or {}) do
      if type(pattern) == "string" and pattern ~= "" and plugin.url:find(pattern, 1, true) then
        dev = true
        break
      end
    end
  end

  if dev == true then
    local dev_path = Config.options.dev.path
    local dev_dir
    if type(dev_path) == "function" then
      dev_dir = Util.norm(dev_path(plugin))
    elseif type(dev_path) == "string" then
      dev_dir = Util.join(dev_path, plugin.name)
    end
    if dev_dir and (not Config.options.dev.fallback or Fs.is_dir(dev_dir)) then
      plugin.dev = true
      plugin.dir = dev_dir
      plugin._.is_local = true
      return
    else
      plugin.dev = false
    end
  end

  plugin.dir = Util.join(Config.options.root, plugin.name)
  plugin._.is_local = false
end

---@param raw table
---@param opts? {is_pkg?: boolean}
---@return table? plugin
function Spec:add_fragment(raw, opts)
  if self._seen_tables[raw] then
    return self._seen_tables[raw]
  end

  local name, url, dir = extract_identity(raw)
  if not name or name == "" then
    self:error("Invalid plugin spec (missing name, url, or dir): " .. Util.inspect(raw))
    return nil
  end

  -- Find existing plugin by name, url, or dir
  local plugin = self.plugins[name]
    or (url and self.url_index[url])
    or (dir and self.dir_index[dir])

  if not plugin then
    plugin = {
      name = name,
      dependencies = {},
      _ = {
        frags = {},
        dep = true,
        top = true,
        is_local = false,
        installed = false,
      },
    }
    self.plugins[name] = plugin
  elseif raw.name and plugin.name ~= raw.name then
    -- Explicit rename
    self.plugins[plugin.name] = nil
    plugin.name = raw.name
    self.plugins[plugin.name] = plugin
  end

  self._seen_tables[raw] = plugin

  if url then
    self.url_index[url] = plugin
  end
  if dir then
    self.dir_index[dir] = plugin
  end

  local frag = {
    spec = raw,
    url = url,
    dir = dir,
    is_dep = self._dep_depth > 0,
    is_pkg = opts and opts.is_pkg == true or false,
    optional = raw.optional == true or (opts and opts.is_pkg == true) or false,
  }

  if frag.is_pkg then
    -- Package metadata goes at the beginning so user fragments always override it.
    table.insert(plugin._.frags, 1, frag)
  else
    plugin._.frags[#plugin._.frags + 1] = frag
  end

  -- Record parent -> dependency relationship
  local parent = self._parent_stack[#self._parent_stack]
  if parent and self._dep_depth > 0 and parent.name ~= plugin.name then
    if not Util.tbl_contains(parent.dependencies, plugin.name) then
      parent.dependencies[#parent.dependencies + 1] = plugin.name
    end
  end

  -- Process nested dependencies and child specs
  self._parent_stack[#self._parent_stack + 1] = plugin
  if raw.dependencies ~= nil then
    self._dep_depth = self._dep_depth + 1
    self:normalize(raw.dependencies)
    self._dep_depth = self._dep_depth - 1
  end
  if raw.specs ~= nil then
    local saved_dep = self._dep_depth
    self._dep_depth = 0
    self:normalize(raw.specs)
    self._dep_depth = saved_dep
  end
  self._parent_stack[#self._parent_stack] = nil

  return plugin
end

---@param spec any
function Spec:normalize(spec)
  if spec == nil then
    return
  end
  if type(spec) == "string" then
    self:add_fragment({ spec })
    return
  end
  if type(spec) ~= "table" then
    self:error("Invalid plugin spec (expected string or table, got " .. type(spec) .. ")")
    return
  end

  if #spec > 1 or (Util.is_list(spec) and (type(spec[1]) ~= "string" or #spec == 0)) then
    for _, item in ipairs(spec) do
      self:normalize(item)
    end
    return
  end

  if spec[1] or spec.dir or spec.url or spec.name or spec.virtual then
    self:add_fragment(spec)
    if spec.import then
      self:import(spec)
    end
    return
  end

  if spec.import then
    self:import(spec)
    return
  end

  self:error("Invalid plugin spec: " .. Util.inspect(spec))
end

---@param spec table
function Spec:import(spec)
  if spec.import == "lazy" then
    self:error("You cannot import a spec module named `lazy`.")
    return
  end

  local import_name
  if type(spec.import) == "function" then
    import_name = spec.name
    if not import_name then
      self:error("Invalid function import spec: missing `name`.")
      return
    end
  elseif type(spec.import) == "string" then
    import_name = spec.name or spec.import
  else
    self:error("Invalid `import` spec: expected string or function.")
    return
  end

  if Util.tbl_contains(self.modules, import_name) then
    return
  end
  if spec.enabled == false or (type(spec.enabled) == "function" and not spec.enabled()) then
    return
  end
  if spec.cond == false or (type(spec.cond) == "function" and not spec.cond()) then
    return
  end

  self.modules[#self.modules + 1] = import_name

  local loaders = {}
  if type(spec.import) == "string" then
    local found = Fs.lsmod(self:import_roots(), spec.import)
    for _, item in ipairs(found) do
      loaders[#loaders + 1] = {
        modname = item.modname,
        load = function()
          local chunk, err = loadfile(item.path)
          if not chunk then
            return nil, err
          end
          return chunk()
        end,
      }
    end
  else
    loaders[1] = {
      modname = import_name,
      load = spec.import,
    }
  end

  if #loaders == 0 then
    self:warn("No plugin specs found for import `" .. tostring(spec.import) .. "`")
    return
  end

  for _, item in ipairs(loaders) do
    local prev = self.importing
    self.importing = item.modname
    package.loaded[item.modname] = nil
    local ok, ret, load_err = pcall(item.load)
    if not ok then
      self:error("Failed to load spec `" .. item.modname .. "`: " .. tostring(ret))
    elseif load_err then
      self:error("Failed to load spec `" .. item.modname .. "`: " .. tostring(load_err))
    elseif ret ~= nil then
      if type(ret) ~= "table" then
        self:error("Spec `" .. item.modname .. "` must return a table, got " .. type(ret))
      else
        self:normalize(ret)
      end
    end
    self.importing = prev
  end
end

local SCALAR_FIELDS = {
  "url",
  "main",
  "branch",
  "tag",
  "commit",
  "version",
  "pin",
  "submodules",
  "priority",
  "lazy",
  "dev",
  "virtual",
  "build",
  "init",
  "config",
  "deactivate",
  "enabled",
  "cond",
  "event",
}

--- Rebuild resolved properties for all plugins from their fragments.
function Spec:rebuild()
  local resolved = {}
  self.disabled = {}
  self.ignore_installed = {}

  for name, plugin in pairs(self.plugins) do
    local all_optional = true
    local all_dep = true
    local has_top = false
    local enabled = true
    local explicit_dir = nil

    for _, f in ipairs(SCALAR_FIELDS) do
      plugin[f] = nil
    end

    for _, frag in ipairs(plugin._.frags) do
      local raw = frag.spec
      if not frag.optional then
        all_optional = false
      end
      if not frag.is_dep then
        all_dep = false
        has_top = true
      end
      if frag.url then
        plugin.url = frag.url
      end
      if frag.dir then
        explicit_dir = frag.dir
      end

      for _, f in ipairs(SCALAR_FIELDS) do
        if raw[f] ~= nil then
          plugin[f] = raw[f]
        end
      end

      if raw.enabled ~= nil then
        if type(raw.enabled) == "function" then
          local ok, val = pcall(raw.enabled)
          if not ok then
            self:error("Error in `enabled` for " .. name .. ": " .. tostring(val))
            enabled = false
          else
            enabled = val and true or false
          end
        else
          enabled = raw.enabled and true or false
        end
      end
    end

    plugin._.dep = all_dep
    plugin._.top = has_top
    plugin._.explicit_dir = explicit_dir
    plugin.optional = all_optional

    if plugin.submodules == nil then
      plugin.submodules = Config.options.git.submodules
    end
    if plugin.version == nil and Config.options.defaults.version ~= nil then
      plugin.version = Config.options.defaults.version
    end
    if plugin.priority == nil then
      plugin.priority = 50
    end

    resolve_plugin_dir(plugin)

    if not enabled then
      plugin._.kind = "disabled"
      self.disabled[name] = plugin
    elseif all_optional then
      self.ignore_installed[name] = true
    else
      -- Evaluate cond
      local cond_val = plugin.cond
      if cond_val == nil then
        cond_val = Config.options.defaults.cond
      end
      local cond_ok = true
      if type(cond_val) == "function" then
        local ok, val = pcall(cond_val, plugin)
        if not ok then
          self:error("Error in `cond` for " .. name .. ": " .. tostring(val))
          cond_ok = false
        else
          cond_ok = val and true or false
        end
      elseif cond_val ~= nil then
        cond_ok = cond_val and true or false
      end
      plugin._.cond = cond_ok
      plugin._.kind = "normal"

      -- Default lazy behavior matches lazy.nvim:
      -- virtual config specs default to eager; otherwise lazy if only a dep,
      -- defaults.lazy is set, or the spec declares lazy triggers.
      if plugin.lazy == nil then
        if plugin.virtual then
          plugin.lazy = false
        else
          local has_keys = M.has_field(plugin, "keys")
          local has_actions = M.has_field(plugin, "actions")
          local has_event = plugin.event ~= nil
          plugin.lazy = (plugin._.dep or Config.options.defaults.lazy or has_keys or has_actions or has_event)
              and true
            or false
        end
      end

      resolved[name] = plugin
    end
  end

  -- Clean up dependencies pointing to disabled/optional-dropped plugins
  for _, plugin in pairs(resolved) do
    local clean_deps = {}
    for _, dep_name in ipairs(plugin.dependencies or {}) do
      if resolved[dep_name] then
        clean_deps[#clean_deps + 1] = dep_name
      end
    end
    plugin.dependencies = clean_deps
  end

  self.plugins = resolved
end

--- Load optional package metadata (`lazy.lua` / `rex-plugin.lua`) from installed plugin dirs.
function Spec:load_pkg_specs()
  if not Config.options.pkg.enabled then
    return
  end
  local files = Config.options.pkg.files or { "lazy.lua", "rex-plugin.lua" }
  local added = false
  local snapshot = Util.tbl_values(self.plugins)
  for _, plugin in ipairs(snapshot) do
    if plugin.dir and not plugin.virtual and not self._pkg_loaded[plugin.dir] then
      self._pkg_loaded[plugin.dir] = true
      for _, fname in ipairs(files) do
        local pkg_path = Util.join(plugin.dir, fname)
        if Fs.fast_file_exists(pkg_path) then
          local chunk, err = loadfile(pkg_path)
          if not chunk then
            self:warn("Failed to parse " .. pkg_path .. ": " .. tostring(err))
          else
            local ok, spec = pcall(chunk)
            if ok and type(spec) == "table" then
              if spec[1] or spec.name or spec.dir or spec.url then
                self:add_fragment(spec, { is_pkg = true })
                added = true
              elseif Util.is_list(spec) then
                for _, item in ipairs(spec) do
                  if type(item) == "table" then
                    if not item[1] and not item.name and not item.dir and not item.url then
                      item.name = plugin.name
                    end
                    self:add_fragment(item, { is_pkg = true })
                    added = true
                  end
                end
              end
            elseif not ok then
              self:warn("Error evaluating " .. pkg_path .. ": " .. tostring(spec))
            end
          end
          break
        end
      end
    end
  end
  if added then
    self:rebuild()
  end
end

---@param spec any
---@param opts? {load_pkgs?: boolean}
function Spec:parse(spec, opts)
  self:normalize(spec)
  self:rebuild()
  if not (opts and opts.load_pkgs == false) then
    self:load_pkg_specs()
  end
end

---@param plugin table
---@param field string
---@return boolean
function M.has_field(plugin, field)
  for _, frag in ipairs(plugin._.frags or {}) do
    if frag.spec[field] ~= nil then
      return true
    end
  end
  return false
end

--- Resolve merged `opts` across all fragments for a plugin (tables deep-merged, functions applied in order).
---@param plugin table
---@return table
function M.resolve_opts(plugin)
  local acc = {}
  for _, frag in ipairs(plugin._.frags or {}) do
    local o = frag.spec.opts
    if type(o) == "table" then
      acc = Util.tbl_deep_extend("force", acc, o)
    elseif type(o) == "function" then
      local res = o(plugin, acc)
      if type(res) == "table" then
        acc = res
      end
    end
  end
  return acc
end

--- Resolve a list field (`keys`, `actions`) across all fragments.
---@param plugin table
---@param field string
---@return table[]
function M.resolve_list(plugin, field)
  local acc = {}
  for _, frag in ipairs(plugin._.frags or {}) do
    local val = frag.spec[field]
    if type(val) == "table" then
      if Util.is_list(val) then
        for _, item in ipairs(val) do
          acc[#acc + 1] = item
        end
      else
        acc[#acc + 1] = val
      end
    elseif type(val) == "function" then
      local res = val(plugin, acc)
      if type(res) == "table" then
        acc = res
      end
    end
  end
  return acc
end

--- Resolve a map field (`settings`, `modes`) across all fragments.
---@param plugin table
---@param field string
---@return table
function M.resolve_map(plugin, field)
  local acc = {}
  for _, frag in ipairs(plugin._.frags or {}) do
    local val = frag.spec[field]
    if type(val) == "table" then
      acc = Util.tbl_deep_extend("force", acc, val)
    elseif type(val) == "function" then
      local res = val(plugin, acc)
      if type(res) == "table" then
        acc = res
      end
    end
  end
  return acc
end

--- Inspect `Config.options.root` once and update installed / to_clean state for all plugins.
function M.update_state()
  local root = Config.options.root
  local installed_dirs = {}
  local cloning = {}

  for _, entry in ipairs(Fs.list_dir(root)) do
    if entry.type == "directory" or entry.type == "link" then
      installed_dirs[entry.name] = entry.type
    elseif entry.type == "file" and entry.name:sub(-8) == ".cloning" then
      cloning[entry.name:sub(1, -9)] = true
    end
  end

  -- Any directory with a leftover `.cloning` marker is treated as incomplete.
  for name in pairs(cloning) do
    installed_dirs[name] = nil
  end

  local prefix = root .. "/"
  for _, plugin in pairs(Config.plugins) do
    if plugin.virtual then
      plugin._.is_local = true
      plugin._.installed = true
    elseif plugin.dir and plugin.dir:sub(1, #prefix) == prefix then
      plugin._.is_local = false
      plugin._.installed = installed_dirs[plugin.name] ~= nil
      installed_dirs[plugin.name] = nil
    else
      plugin._.is_local = true
      plugin._.installed = plugin.dir ~= nil and Fs.is_dir(plugin.dir)
    end
  end

  -- Keep disabled & ignored plugins from being marked for clean unless user wants them removed?
  -- Match lazy.nvim: disabled plugins are marked for clean if unmanaged, ignored optional are preserved.
  if Config.spec then
    for name in pairs(Config.spec.ignore_installed or {}) do
      installed_dirs[name] = nil
    end
  end

  -- Never mark lazy.rex's own installation directory for deletion if bootstrapped inside `root`.
  if Config.me and Config.me:sub(1, #prefix) == prefix then
    installed_dirs[Util.basename(Config.me)] = nil
  end

  Config.to_clean = {}
  local clean_names = Util.tbl_keys(installed_dirs)
  table.sort(clean_names)
  for _, name in ipairs(clean_names) do
    local kind = installed_dirs[name]
    Config.to_clean[#Config.to_clean + 1] = {
      name = name,
      dir = Util.join(root, name),
      _ = {
        kind = "clean",
        installed = true,
        is_symlink = kind == "link",
        is_local = kind == "link",
      },
    }
  end
end

--- Build and store the active spec on `Config`.
---@param raw_spec any
---@return table spec
function M.load(raw_spec)
  local spec = Spec.new(raw_spec)
  Config.spec = spec
  Config.plugins = spec.plugins
  Config.disabled = spec.disabled
  M.update_state()
  return spec
end

return M
