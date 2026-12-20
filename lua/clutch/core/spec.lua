local Approval = require("clutch.manage.approval")
local Config = require("clutch.core.config")
local Explicit = require("clutch.core.explicit")
local Fs = require("clutch.core.fs")
local Platform = require("clutch.core.platform")
local Source = require("clutch.core.source")
local Strict = require("clutch.core.strict")
local Util = require("clutch.core.util")

---@class ClutchCoreSpec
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
  name = slash and name:sub(#name - slash + 2) or name
  return (name:gsub("[^%w%._%-]+", "_"))
end

--- A plugin's name in the form two names are compared in: lower case. A name is one name in any
--- letter case, on every system: macOS and Windows keep `Example.rex` and `example.rex` in one
--- directory, and so does any other filesystem that ignores case, so two plugins named that way
--- can't both be installed there, and a spec is the same spec on every machine (docs/decisions.md
--- 30). Names hold ASCII letters only (`validate_name`).
---@param name string
---@return string
local function fold_name(name)
  return name:lower()
end
M.fold_name = fold_name

--- Directory names under `Config.options.root` that clutch.rex manages itself, in lower case. Its
--- own directory's name is one only when that directory is in the root: a checkout elsewhere
--- (`REX_CLUTCH_PATH`, a development copy) takes no name there.
---@return table<string, boolean>
local function reserved_names()
  local reserved = { shell = true, ["clutch.rex"] = true }
  local root = Config.options and Config.options.root
  if
    Config.me and (not root or Platform.fold(Util.norm(Util.dirname(Config.me))) == Platform.fold(Util.norm(root)))
  then
    reserved[fold_name(Util.basename(Config.me))] = true
  end
  return reserved
end

--- The plugin among `plugins` whose name is `name` spelled in other letter case, other than
--- `except`.
---@param plugins table<string, table>
---@param name string
---@param except? string
---@return string?
local function same_name(plugins, name, except)
  local folded = fold_name(name)
  for other in pairs(plugins) do
    if other ~= name and other ~= except and fold_name(other) == folded then
      return other
    end
  end
  return nil
end

--- What to say when two plugins' names differ only in letter case.
---@param first string
---@param second string
---@return string
local function same_name_error(first, second)
  return ("Plugins `%s` and `%s` differ only in letter case, and macOS and Windows would keep both in one directory."):format(
    first,
    second
  )
end

--- What follows it: nothing of the ignored one is removed.
local REFUSED_KEPT = " Its directory and lockfile entry, if it has them, are left as they are."

--- Names Windows gives to devices, with any extension: `nul`, `NUL.rex`.
local WINDOWS_DEVICES = { CON = true, PRN = true, AUX = true, NUL = true }
for i = 1, 9 do
  WINDOWS_DEVICES["COM" .. i] = true
  WINDOWS_DEVICES["LPT" .. i] = true
end

--- Check that a plugin name is safe to use as a single directory under the plugin root.
---@param name any
---@return boolean ok
---@return string? reason
function M.validate_name(name)
  if type(name) ~= "string" or name == "" then
    return false, "must be a non-empty string"
  end
  if not name:match("^[%w%._%-]+$") then
    return false, "may only contain letters, digits, `.`, `_`, and `-`"
  end
  if name:sub(1, 1) == "." then
    return false, "must not start with `.`"
  end
  if name:sub(-8) == ".cloning" then
    return false, "must not end with `.cloning`"
  end
  -- In any letter case: on macOS and Windows `SHELL` is the directory `shell`.
  if reserved_names()[fold_name(name)] then
    return false, "is reserved by clutch.rex"
  end
  if Platform.windows then
    -- Windows drops a closing dot, so `x.` would be the directory `x`.
    if name:sub(-1) == "." then
      return false, "must not end with `.` on Windows"
    end
    if WINDOWS_DEVICES[name:match("^[^.]*"):upper()] then
      return false, "is the name of a device on Windows"
    end
  end
  return true
end

---@param spec? any
---@param opts? {load_pkgs?: boolean}
---@return table
function Spec.new(spec, opts)
  local self = setmetatable({
    plugins = {},
    disabled = {},
    ignore_installed = {},
    -- Names of declarations ignored because another plugin has the name in other letter case.
    -- Their directories and lockfile entries are kept (see `M.update_state`).
    refused = {},
    url_index = {},
    dir_index = {},
    modules = {},
    notifs = {},
    importing = nil,
    _dep_depth = 0,
    _parent_stack = {},
    _seen_tables = {},
    _pkg_loaded = {},
    me_frags = {},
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
  -- guard_metadata is set after the user's spec has resolved. A rejected
  -- fragment during metadata discovery can hide a dependency from Clean.
  if self.guard_metadata then
    self.incomplete_metadata = self.incomplete_metadata or msg
  end
end

function Spec:warn(msg)
  self:log("warn", msg)
end

function Spec:report(before_operation)
  for _, n in ipairs(self.notifs) do
    local prefix = n.file and ("[" .. n.file .. "] ") or ""
    Util.log(n.level, (before_operation and "Before operation · " or "") .. prefix .. n.msg)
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
      local rex_lua = Util.join(plugin.dir, "rex", "lua")
      add(Fs.is_dir(rex_lua) and rex_lua or Util.join(plugin.dir, "lua"))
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
    elseif Platform.is_abs(ref) or ref:sub(1, 2) == "~/" or ref:sub(1, 2) == "./" then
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

--- Fields a user plugin spec may set, beyond the scalar fields merged in `rebuild`.
local SPEC_FIELDS = {
  name = true,
  dir = true,
  dependencies = true,
  specs = true,
  import = true,
  optional = true,
  opts = true,
  keys = true,
  actions = true,
  settings = true,
  modes = true,
}

--- Expected Lua types for fields where a wrong type is almost certainly a mistake.
local FIELD_TYPES = {
  name = { string = true },
  url = { string = true },
  dir = { string = true },
  main = { string = true },
  branch = { string = true },
  tag = { string = true },
  commit = { string = true },
  version = { string = true, boolean = true },
  opts = { table = true, ["function"] = true },
  dependencies = { table = true, string = true },
  specs = { table = true, string = true },
  keys = { table = true, ["function"] = true },
  actions = { table = true, ["function"] = true },
  settings = { table = true, ["function"] = true },
  modes = { table = true, ["function"] = true },
  enabled = { boolean = true, ["function"] = true },
  cond = { boolean = true, ["function"] = true },
  lazy = { boolean = true },
  optional = { boolean = true },
  virtual = { boolean = true },
  dev = { boolean = true },
  pin = { boolean = true },
  submodules = { boolean = true },
  priority = { number = true },
  init = { ["function"] = true },
  config = { ["function"] = true, boolean = true },
  deactivate = { ["function"] = true },
  build = { string = true, table = true, ["function"] = true },
  block = { string = true, table = true, boolean = true },
  shell = { boolean = true, table = true },
  verify_signature = { boolean = true },
}

---@param a string
---@param b string
---@return integer
--- Optimal string alignment distance: insertions, deletions, substitutions, and adjacent swaps.
local function edit_distance(a, b)
  local d = {}
  for i = 0, #a do
    d[i] = { [0] = i }
  end
  for j = 0, #b do
    d[0][j] = j
  end
  for i = 1, #a do
    for j = 1, #b do
      local ca, cb = a:sub(i, i), b:sub(j, j)
      local cost = ca == cb and 0 or 1
      d[i][j] = math.min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + cost)
      if i > 1 and j > 1 and ca == b:sub(j - 1, j - 1) and a:sub(i - 1, i - 1) == cb then
        d[i][j] = math.min(d[i][j], d[i - 2][j - 2] + 1)
      end
    end
  end
  return d[#a][#b]
end

---@param key string
---@return string? suggestion
local function suggest_field(key)
  local best, best_dist = nil, math.huge
  for field in pairs(M.known_fields()) do
    local d = edit_distance(key:lower(), field)
    if d < best_dist or (d == best_dist and best and field < best) then
      best, best_dist = field, d
    end
  end
  if best and best_dist <= math.max(1, math.floor(#key / 3)) then
    return best
  end
  return nil
end

---@type table<string, boolean>?
local known_fields_cache

--- Every field name a plugin spec may set.
---@return table<string, boolean>
function M.known_fields()
  if not known_fields_cache then
    known_fields_cache = {}
    for k in pairs(SPEC_FIELDS) do
      known_fields_cache[k] = true
    end
    for _, k in ipairs(M.SCALAR_FIELDS) do
      known_fields_cache[k] = true
    end
  end
  return known_fields_cache
end

--- Warn about unknown fields and report fields of the wrong type, so typos surface instead of
--- being silently ignored. Unknown fields stay warnings so newer or plugin-specific keys still load.
---@param raw table
---@param name string
function Spec:check_fields(raw, name)
  local known = M.known_fields()
  local keys = {}
  for k in pairs(raw) do
    keys[#keys + 1] = k
  end
  table.sort(keys, function(a, b)
    return tostring(a) < tostring(b)
  end)
  for _, k in ipairs(keys) do
    local v = raw[k]
    if type(k) == "number" then
      if k ~= 1 then
        self:warn(
          ("Plugin `%s`: ignoring extra positional value %s; only the first entry names the plugin."):format(
            name,
            Util.inspect(v)
          )
        )
      end
    elseif type(k) ~= "string" or not known[k] then
      local hint = type(k) == "string" and suggest_field(k) or nil
      self:warn(
        ("Plugin `%s`: unknown field `%s`%s"):format(
          name,
          tostring(k),
          hint and (" (did you mean `" .. hint .. "`?)") or " (ignored)"
        )
      )
    else
      local allowed = FIELD_TYPES[k]
      if allowed and not allowed[type(v)] then
        local expected = {}
        for t in pairs(allowed) do
          expected[#expected + 1] = t
        end
        table.sort(expected)
        self:error(
          ("Plugin `%s`: field `%s` should be %s, got %s"):format(name, k, table.concat(expected, " or "), type(v))
        )
      end
    end
  end
end

--- Whether any fragment of `plugin` comes from the user's own spec rather than plugin metadata.
---@param plugin table
---@return boolean
local function declared_by_user(plugin)
  for _, frag in ipairs(plugin._.frags) do
    if not frag.is_pkg then
      return true
    end
  end
  return false
end

--- A reference to Clutch itself, as opposed to a different plugin named by an alias.
---@param raw table
---@return boolean
function Spec.is_self(raw)
  if raw.name and raw.name ~= M.ME_NAME then
    return false
  end
  return extract_identity({ raw[1], url = raw.url, dir = raw.dir }) == M.ME_NAME
end

---@param raw table
---@param opts? {is_pkg?: boolean}
---@return table? plugin
function Spec:add_fragment(raw, opts)
  if self._seen_tables[raw] then
    return self._seen_tables[raw]
  end

  local name, url, dir = extract_identity(raw)
  if name == M.ME_NAME and Spec.is_self(raw) then
    self:add_me_fragment(raw, url, dir, opts)
    return nil
  end
  if not name or name == "" then
    self:error("Invalid plugin spec (missing name, url, or dir): " .. Util.inspect(raw))
    return nil
  end
  for _, candidate in ipairs({ name, raw.name }) do
    local ok, reason = M.validate_name(candidate)
    if candidate ~= nil and not ok then
      self:error(
        ("Invalid plugin name %s: %s. Set `name` to a plain directory name."):format(Util.inspect(candidate), reason)
      )
      return nil
    end
  end
  if not (opts and opts.is_pkg) then
    self:check_fields(raw, raw.name or name)
  end

  -- Find existing plugin by name, url, or dir
  local plugin = self.plugins[name] or (url and self.url_index[url]) or (dir and self.dir_index[dir])

  local is_pkg = opts and opts.is_pkg == true or false
  if is_pkg and plugin and declared_by_user(plugin) then
    -- The user's spec owns this plugin's identity: metadata merges into it but can't rename it
    -- (which would leave its checkout eligible for Clean) or point it at another repo or path.
    if raw.name and raw.name ~= plugin.name then
      self:warn(
        ("Ignoring `name = %s` in plugin metadata: your spec names this plugin `%s`."):format(
          Util.inspect(raw.name),
          plugin.name
        )
      )
    end
    url, dir = nil, nil
  elseif not plugin then
    local twin = same_name(self.plugins, name)
    if twin then
      self.refused[name] = true
      self:error(
        same_name_error(twin, name)
          .. (" Ignoring `%s`; spell the name one way, or set `name`."):format(name)
          .. REFUSED_KEPT
      )
      return nil
    end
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
    local twin = same_name(self.plugins, raw.name, plugin.name)
    if twin then
      self.refused[raw.name] = true
      self:error(
        same_name_error(twin, raw.name) .. (" Ignoring `name = %s`."):format(Util.inspect(raw.name)) .. REFUSED_KEPT
      )
      return nil
    end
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
    -- Defaults on a user-declared helper do not promote it to a top-level plugin.
    is_dep = self._dep_depth > 0 or (is_pkg and self.explicit_plugins ~= nil and plugin._.dep),
    is_pkg = is_pkg,
    -- A plugin's own metadata only adds to a plugin the user declared, but the dependencies
    -- it declares are installed (as documented for plugin authors).
    optional = raw.optional == true or (is_pkg and self._dep_depth == 0) or false,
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

  -- Process nested dependencies and child specs. They keep this fragment's provenance: a
  -- dependency declared in a plugin's `clutch.lua` is plugin metadata too, at any depth.
  local child_opts = is_pkg and { is_pkg = true } or nil
  self._parent_stack[#self._parent_stack + 1] = plugin
  if raw.dependencies ~= nil then
    self._dep_depth = self._dep_depth + 1
    self:normalize(raw.dependencies, child_opts)
    self._dep_depth = self._dep_depth - 1
  end
  if raw.specs ~= nil then
    local saved_dep = self._dep_depth
    self._dep_depth = 0
    self:normalize(raw.specs, child_opts)
    self._dep_depth = saved_dep
  end
  self._parent_stack[#self._parent_stack] = nil

  return plugin
end

--- clutch.rex's own name. A spec whose repo is named `clutch.rex` (e.g. "kevinswiber/clutch.rex")
--- configures clutch.rex itself; any other plugin may not use the name.
M.ME_NAME = "clutch.rex"

--- Fields a spec for clutch.rex itself may set: where it comes from and which version to use.
local ME_FIELDS = {
  name = true,
  url = true,
  branch = true,
  tag = true,
  commit = true,
  version = true,
  pin = true,
  verify_signature = true,
}

--- Record a spec for clutch.rex itself. It only pins clutch.rex (and may point it at a fork);
--- clutch.rex is never loaded, installed, cleaned, or disabled like a plugin.
---@param raw table
---@param url? string
---@param dir? string
---@param opts? {is_pkg?: boolean}
function Spec:add_me_fragment(raw, url, dir, opts)
  if opts and opts.is_pkg then
    self:warn("Ignoring `" .. M.ME_NAME .. "` in plugin metadata: only your own spec can pin clutch.rex.")
    return
  end
  self:check_fields(raw, M.ME_NAME)
  local known = M.known_fields()
  local ignored = {}
  for k in pairs(raw) do
    if type(k) == "string" and known[k] and not ME_FIELDS[k] then
      ignored[#ignored + 1] = "`" .. k .. "`"
    end
  end
  table.sort(ignored)
  if dir and not raw.dir then
    ignored[#ignored + 1] = "the local path " .. Util.inspect(raw[1])
  end
  if #ignored > 0 then
    self:warn(
      ("`%s` manages itself: a spec for it may only set url, branch, tag, commit, version, pin, and verify_signature. Ignoring %s. To run a local checkout, set REX_CLUTCH_PATH."):format(
        M.ME_NAME,
        table.concat(ignored, ", ")
      )
    )
  end
  self.me_frags[#self.me_frags + 1] = { spec = raw, url = url }
end

--- clutch.rex's own entry: plugin-shaped so git operations work on it, but never in `plugins`.
---@return table
function Spec:me_plugin()
  local me = {
    name = M.ME_NAME,
    url = Config.me_url,
    dir = Config.me,
    submodules = false,
    dependencies = {},
    _ = {
      me = true,
      frags = {},
      is_local = false,
      installed = Config.me ~= nil and Fs.is_dir(Config.me),
      kind = "me",
    },
  }
  for _, frag in ipairs(self.me_frags) do
    if frag.url then
      me.url = frag.url
    end
    for k in pairs(ME_FIELDS) do
      local v = frag.spec[k]
      if v ~= nil and k ~= "name" and k ~= "url" and FIELD_TYPES[k][type(v)] then
        me[k] = v
      end
    end
  end
  return me
end

---@param spec any
---@param opts? {is_pkg?: boolean} `is_pkg`: the spec comes from a plugin's `clutch.lua`
function Spec:normalize(spec, opts)
  if spec == nil then
    return
  end
  local is_pkg = opts and opts.is_pkg == true
  if type(spec) == "string" then
    self:add_fragment({ spec }, opts)
    return
  end
  if type(spec) ~= "table" then
    self:error("Invalid plugin spec (expected string or table, got " .. type(spec) .. ")")
    return
  end

  if #spec > 1 or (Util.is_list(spec) and (type(spec[1]) ~= "string" or #spec == 0)) then
    for _, item in ipairs(spec) do
      self:normalize(item, opts)
    end
    return
  end

  if spec[1] or spec.dir or spec.url or spec.name or spec.virtual then
    self:add_fragment(spec, opts)
    if spec.import and not is_pkg then
      self:import(spec)
    end
    return
  end

  if spec.import and not is_pkg then
    self:import(spec)
    return
  end

  self:error("Invalid plugin spec: " .. Util.inspect(spec))
end

---@param spec table
function Spec:import(spec)
  if spec.import == "clutch" then
    self:error("You cannot import a spec module named `clutch`.")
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
          -- Older Rex servers need to see the spec file to notice changes to keys and actions.
          local chunk, err = Source.load(item.path)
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
  "block",
  "init",
  "config",
  "deactivate",
  "enabled",
  "cond",
  "event",
  "shell",
  "verify_signature",
}
M.SCALAR_FIELDS = SCALAR_FIELDS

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
          plugin.lazy = (plugin._.dep or Config.options.defaults.lazy or has_keys or has_actions or has_event) and true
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

-- Check that a value contains only plain data (no functions, userdata, or threads).
local function sanitize_plain_data(val, depth)
  depth = depth or 0
  if depth > 16 then
    return nil, "metadata nesting too deep"
  end
  local tv = type(val)
  if tv == "nil" or tv == "boolean" or tv == "number" or tv == "string" then
    return val, nil
  end
  if tv ~= "table" then
    return nil, "disallowed value type `" .. tv .. "` in plugin metadata"
  end
  local out = {}
  for k, v in pairs(val) do
    if type(k) ~= "string" and type(k) ~= "number" then
      return nil, "disallowed key type `" .. type(k) .. "` in plugin metadata"
    end
    local sv, err = sanitize_plain_data(v, depth + 1)
    if err then
      return nil, err
    end
    out[k] = sv
  end
  return out, nil
end
M.sanitize_plain_data = sanitize_plain_data

--- Whether `p` is a relative path that stays inside the directory it is joined to: not empty,
--- not absolute, no `~` at the start, no `..`, backslash, or control character. It doesn't
--- refuse `.` segments, `//`, or a closing `/`.
---@param p any
---@return boolean
local function is_safe_rel_path(p)
  if type(p) ~= "string" or p == "" then
    return false
  end
  -- No control characters: a newline in a hook path must never reach a generated loader.
  if not Platform.is_plain_rel(p) or p:sub(1, 1) == "~" or p:find("\\", 1, true) or p:find("%c") then
    return false
  end
  for seg in p:gmatch("[^/]+") do
    if seg == ".." then
      return false
    end
  end
  return true
end
M.is_safe_rel_path = is_safe_rel_path

local PKG_ALLOWED_FIELDS = {
  [1] = true,
  name = true,
  main = true,
  dependencies = true,
  opts = true,
  shell = true,
}

--- Sanitize a single plugin spec returned from an untrusted `clutch.lua` / `rex-plugin.lua`.
--- Strips executable hooks (build/init/config/settings/keys/actions) and validates plain data.
---@param raw table
---@param pkg_path string
---@param spec_loader table
---@param depth? number
---@return table? sanitized
---@return table? pkg_shell
local function sanitize_pkg_spec(raw, pkg_path, spec_loader, depth)
  depth = depth or 0
  local guarded = spec_loader.guard_metadata
  -- Lua metadata can be cyclic. Do not treat a truncated list as complete.
  if guarded and depth > 16 then
    return nil
  end
  local out = {}
  local pkg_shell = nil
  for k, v in pairs(raw) do
    if guarded and type(k) == "number" and (k ~= 1 or type(v) ~= "string" or v == "") then
      -- A malformed list can hide declarations. Never interpret it as an empty spec.
      return nil
    elseif not PKG_ALLOWED_FIELDS[k] then
      spec_loader:warn("Ignoring disallowed field `" .. tostring(k) .. "` in " .. pkg_path)
    elseif k == "shell" then
      if spec_loader.explicit_plugins then
        out.shell = true -- report only the field name for ignored defaults
      end
      if type(v) == "table" then
        local clean_shell = {}
        for sh, rel in pairs(v) do
          if (sh == "zsh" or sh == "bash" or sh == "fish" or sh == "powershell") and is_safe_rel_path(rel) then
            clean_shell[sh] = rel
          else
            spec_loader:warn("Ignoring unsafe shell hook entry `" .. tostring(sh) .. "` in " .. pkg_path)
          end
        end
        if next(clean_shell) ~= nil then
          pkg_shell = clean_shell
        end
      end
    elseif k == "dependencies" then
      if type(v) == "string" and (not guarded or v ~= "") then
        out.dependencies = v
      elseif type(v) == "table" and (not guarded or Util.is_list(v)) then
        local deps = {}
        for _, item in ipairs(v) do
          if type(item) == "string" and (not guarded or item ~= "") then
            deps[#deps + 1] = item
          elseif type(item) == "table" then
            local clean_dep = sanitize_pkg_spec(item, pkg_path, spec_loader, depth + 1)
            if not clean_dep or (guarded and not (clean_dep[1] or clean_dep.name)) then
              return nil
            end
            deps[#deps + 1] = clean_dep
          elseif guarded then
            return nil
          end
        end
        out.dependencies = deps
      elseif guarded then
        return nil
      end
    elseif k == "opts" then
      local clean_opts, err = sanitize_plain_data(v)
      if err then
        spec_loader:warn("Ignoring unsafe `opts` in " .. pkg_path .. ": " .. err)
      elseif type(clean_opts) == "table" then
        out.opts = clean_opts
      end
    elseif type(v) == "string" then
      out[k] = v
    end
  end
  return out, pkg_shell
end

--- Load and execute a plugin metadata file in an empty Lua sandbox (no globals, no bytecode).
---@param pkg_path string
---@param content string
---@return any result
---@return string? err
local function load_sandboxed_data_file(pkg_path, content)
  -- Reject precompiled Lua bytecode chunks.
  if content:sub(1, 1) == "\27" then
    return nil, "binary bytecode chunks are not allowed in plugin metadata"
  end
  local chunk, lerr = loadstring(content, "@" .. pkg_path)
  if not chunk then
    return nil, tostring(lerr)
  end
  setfenv(chunk, {})
  -- Older Rex servers need to see the file too. Run only the chunk from the checked bytes.
  Source.note(pkg_path)
  local ok, ret = pcall(chunk)
  if not ok then
    return nil, tostring(ret)
  end
  return ret, nil
end

local JSON_FILE = "clutch.json"
-- Config loads also hash each accepted document on older Rex servers. Bound the
-- total work of decoding and hashing, in addition to limiting individual reads.
local MAX_JSON_TOTAL = 128 * 1024

local function package_files()
  local pkg = Config.options.pkg
  if pkg.format == "lua" then
    return pkg.files
  end
  local names = { JSON_FILE }
  for _, name in ipairs(pkg.files) do
    if name ~= JSON_FILE then
      names[#names + 1] = name
    end
  end
  -- An excluded Lua file may be the only record of an installed helper.
  -- Probe the standard names last, even with an empty list. file_policy
  -- refuses these names unless the user also selected them for fallback.
  for _, name in ipairs(Config.defaults.pkg.files) do
    if not Util.tbl_contains(names, name) then
      names[#names + 1] = name
    end
  end
  return names
end

--- Limit the first choice before reading its bytes, even for a locked Git blob.
---@param name string
---@return integer? limit
---@return string? refusal
local function file_policy(name)
  local pkg = Config.options.pkg
  if pkg.format ~= "lua" and name == JSON_FILE then
    return require("clutch.core.manifest").MAX_BYTES
  end
  if pkg.format == "json" then
    return nil, "Lua metadata is disabled. Use a version with clutch.json or enable a trusted Lua fallback and reload."
  end
  if pkg.format == "prefer_json" and not Util.tbl_contains(pkg.files, name) then
    return nil,
      "This Lua file is excluded by pkg.files. Use a version with clutch.json or list the trusted file and reload."
  end
end

--- Find the first file, including a file that exists but cannot be read.
---@param dir string
---@param files string[]
---@return string? path
---@return string? bytes
---@return string? error
local function read_first(dir, files)
  for _, name in ipairs(files) do
    local path = Util.join(dir, name)
    local limit, refusal = file_policy(name)
    if refusal then
      if Fs.present(path) then
        return path, nil, refusal
      end
    else
      local bytes, err, missing = Fs.read_all(path, limit)
      if not missing then
        return path, bytes, err
      end
    end
  end
end

--- Select one file in configured order. Once selected, only these bytes may run.
---@param plugin table
---@param files string[]
---@param guarded boolean
---@return string? path
---@return string? bytes
---@return string? error
---@return string? head
local function read_package(plugin, files, guarded)
  -- Match update_state's classification before it has scanned the plugin root.
  local prefix = Platform.fold(Config.options.root .. "/")
  if (Strict.enabled() or Approval.enabled()) and Platform.fold(plugin.dir:sub(1, #prefix)) == prefix then
    plugin._.is_local = Fs.is_symlink(plugin.dir)
  end
  if (Strict.enabled() or Approval.enabled()) and not plugin._.is_local then
    for _, name in ipairs(files) do
      if not is_safe_rel_path(name) or Util.norm(name) ~= name then
        return nil, nil, Strict.label(plugin) .. ": expected a plain relative metadata filename in pkg.files"
      end
    end
    return Strict.metadata(plugin, files, file_policy)
  end
  if guarded then
    return read_first(plugin.dir, files)
  end
  for _, fname in ipairs(files) do
    local path = Util.join(plugin.dir, fname)
    if Fs.fast_file_exists(path) then
      return path, Fs.read_file(path)
    end
  end
end

--- Load optional package metadata from installed plugin dirs. Neither Clean nor a
--- lockfile writer may infer that an undeclared dependency is unused after a refusal.
---@param plugin table
---@param files string[]
---@param probe_only? boolean check for metadata without evaluating it
function Spec:load_package(plugin, files, probe_only)
  local guarded = self.guard_metadata
  local function unavailable(message)
    self.metadata_inputs = nil -- no pruning until the next parse, so release the saved bytes
    if not probe_only and (Strict.enabled() or Approval.enabled()) and not plugin._.is_local then
      plugin._.pkg_unavailable = true
    end
    if self.explicit_plugins then
      Explicit.hold(self, plugin, message)
    elseif guarded then
      self.incomplete_metadata = self.incomplete_metadata or message
    end
  end
  if guarded and Platform.kind(plugin.dir) ~= "directory" then
    local reason = ("Install or repair plugin `%s` and reload to read its dependencies."):format(plugin.name)
    if self.explicit_plugins then
      reason = reason .. " Its metadata may request more dependencies."
    end
    unavailable(reason)
    return
  end
  local path, bytes, err, head = Config.time_checkout(read_package, plugin, files, guarded)
  if guarded and not self.incomplete_metadata and not err then
    -- Remember absence too. An earlier choice can appear before we take the operation lock.
    self.metadata_inputs = self.metadata_inputs or {}
    self.metadata_inputs[plugin] = { files = files, path = path, bytes = bytes, head = head }
  end
  if not path and not err then
    return
  end
  if probe_only and not err then
    unavailable(("Add `%s` to your spec and reload to check its metadata before cleaning."):format(plugin.name))
    return
  end
  local spec
  if path and bytes then
    if Config.options.pkg.format ~= "lua" and path == Util.join(plugin.dir, JSON_FILE) then
      self.json_bytes = (self.json_bytes or 0) + #bytes
      if self.json_bytes > MAX_JSON_TOTAL then
        err = ("JSON metadata exceeds %d bytes in one spec. Reduce the combined manifest size."):format(MAX_JSON_TOTAL)
      else
        spec, err = require("clutch.core.manifest").decode(bytes)
        if spec then
          -- The single root object describes this checkout, even under a user alias.
          -- Only a dependency may select another plugin by name or source.
          spec.name, spec[1] = plugin.name, nil
        end
        if spec and not self.shell_refresh then
          -- JSON cannot go through the Lua searcher. Record the exact accepted
          -- bytes without writing any of the plugin's data to the record file.
          Source.did("metadata", plugin.name, "json", require("clutch.core.sha256").hex(bytes))
        end
      end
    else
      spec, err = load_sandboxed_data_file(path, bytes)
    end
  end
  if err or type(spec) ~= "table" then
    if err or guarded then
      local message = "Failed to load " .. (path or plugin.name) .. ": " .. (err or "expected a metadata table")
      if err and plugin._.revision_hold == err then
        message = "Metadata held for " .. plugin.name .. ": " .. err
      end
      self:warn(message)
      unavailable(message)
    end
    return
  end
  ---@cast path string
  local items = {}
  local list = self.explicit_plugins ~= nil and type(spec[1]) == "table"
  if list and Util.is_list(spec) then
    items = spec
  elseif list then
    local message = "Invalid list of plugin declarations in " .. path
    unavailable(message)
    self:warn(message)
    return
  elseif guarded or spec[1] or spec.name or spec.opts or spec.dependencies or spec.main or spec.shell then
    items[1] = spec
  elseif Util.is_list(spec) then
    items = spec
  end
  for _, item in ipairs(items) do
    if type(item) == "table" then
      local clean, pkg_shell = sanitize_pkg_spec(item, path, self)
      if not clean then
        local message = "Invalid or deeply nested dependencies in " .. path
        self:warn(message)
        unavailable(message)
        return
      end
      if self.explicit_plugins then
        clean = Explicit.apply(self, plugin, clean, extract_identity, list)
      end
      if clean then
        if not clean[1] and not clean.name then
          clean.name = plugin.name
        end
        local target = self:add_fragment(clean, { is_pkg = true })
        if target and pkg_shell then
          target._.pkg_shell = pkg_shell
        end
        if self.explicit_plugins then
          -- The only scalar permitted here is a default main module. opts are
          -- resolved from fragments. Keep user eligibility and lazy decisions intact.
          plugin.main = plugin.main or clean.main
        end
        self._added_pkg = true
      end
    elseif self.explicit_plugins then
      local message = "Invalid declaration in " .. path
      unavailable(message)
      self:warn(message)
    end
  end
end

--- A repair can bring back a shell declaration before the next config load.
--- Recheck in a scratch spec. Only the supplier's shell paths may cross back.
--- In particular, never clear a loader rejection or expand this operation's plan.
function M.refresh_shell()
  for _, plugin in pairs(Config.plugins) do
    if plugin._.retry_shell and plugin._.installed and not plugin._.is_local then
      plugin._.retry_shell = nil
      local fresh = Spec.new()
      fresh.guard_metadata = true
      local supplier = assert(fresh:add_fragment({ name = plugin.name, url = plugin.url }))
      -- This scratch pass never calls rebuild(), which normally sets the source.
      supplier.dir, supplier.url = plugin.dir, plugin.url
      supplier.build, supplier.submodules = plugin.build, plugin.submodules
      if Config.spec.explicit_plugins then
        Explicit.begin(fresh, fold_name)
        for name, other in pairs(Config.spec.explicit_plugins) do
          if name ~= supplier.name then
            fresh.explicit_plugins[name] = other
          end
        end
      end
      fresh.shell_refresh = true
      fresh:load_package(supplier, package_files())
      plugin._.pkg_unavailable = supplier._.pkg_unavailable
      -- Sync may install before it writes a new pin. The later sync can retry.
      plugin._.retry_shell = supplier._.pkg_unavailable
      plugin._.pkg_shell = supplier._.pkg_shell
    end
  end
end

function Spec:load_pkg_specs()
  if not Config.options.pkg.enabled then
    return
  end
  local files = package_files()
  if #files == 0 then
    return
  end
  local explicit = Config.options.security.explicit_dependencies == true
  local json = Config.options.pkg.format ~= "lua"
  self.guard_metadata = Strict.enabled() or Approval.enabled() or explicit or json
  if explicit then
    Explicit.begin(self, fold_name)
  end
  local suppliers = Util.tbl_values(self.plugins)
  if json then
    -- The budget and the source record must not depend on table iteration.
    table.sort(suppliers, function(a, b)
      return a.name < b.name
    end)
  end
  for _, plugin in ipairs(suppliers) do
    if plugin.dir and not plugin.virtual and (explicit or not self._pkg_loaded[plugin.dir]) then
      self._pkg_loaded[plugin.dir] = true
      self:load_package(plugin, files)
    end
  end
  if explicit then
    Explicit.finish(self)
  elseif self._added_pkg then
    self:rebuild()
    -- Only user declarations supply metadata. An implicit helper might
    -- itself have dependencies. Check for that uncertainty without giving
    -- its metadata another round of automatic installations.
    if self.guard_metadata and not self.incomplete_metadata then
      for _, plugin in pairs(self.plugins) do
        if plugin.dir and not self._pkg_loaded[plugin.dir] then
          self:load_package(plugin, files, true)
          if self.incomplete_metadata then
            break
          end
        end
      end
    end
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

--- A worker parses the spec before acquiring the lock. Check the inputs again
--- under the lock before Clean and pin pruning, without evaluating any metadata.
--- A stale graph stays incomplete until the next parse, even after a second scan.
function M.check_metadata()
  local spec = Config.spec
  if not spec or spec.incomplete_metadata then
    return
  end
  for plugin, input in pairs(spec.metadata_inputs or {}) do
    local path, bytes, err = read_first(plugin.dir, input.files)
    if
      err
      or path ~= input.path
      or bytes ~= input.bytes
      or Platform.kind(plugin.dir) ~= "directory"
      or (input.head and not Strict.still_locked(plugin, input.head))
    then
      spec.incomplete_metadata = ("Reload to read the dependencies of `%s` after its checkout changed."):format(
        plugin.name
      )
      Config.to_clean = {}
      return
    end
  end
end

--- Inspect `Config.options.root` once and update installed / to_clean state for all plugins.
---
--- A directory is a plugin's when it is spelled as the plugin's name, or when it is spelled in
--- other letter case and the filesystem opens it under the plugin's name: macOS and Windows
--- ignore case in names, as can any filesystem, so there `Example.rex` on disk is the plugin
--- `example.rex`'s checkout, and listing it for Clean would delete a configured plugin (review,
--- 2026-12-11; docs/decisions.md 30). The filesystem is asked, never the operating system: one
--- `io.open`, and only for a plugin no directory is spelled like.
---
--- Clean gets less than "every directory that isn't a plugin's". Removing a checkout can't be
--- undone, so a directory stays out of its list whenever it may be a configured plugin's:
---
--- - A directory spelled in other letter case than a plugin's name, while none is spelled like
---   the name, whether or not it opened under the name: an open that failed says only that it
---   failed (the directory may be unreadable for the moment), not that this is another
---   directory. It is a stray once a directory spelled like the name exists beside it, which
---   only a filesystem that tells the two apart can hold.
--- - The directory of a declaration that was ignored because its name differs from another
---   plugin's only in letter case (`Spec.refused`). A filesystem that tells names apart held
---   both before that was an error, and the one now ignored is still the user's plugin.
function M.update_state()
  local root = Config.options.root
  ---@type table<string, true> every directory and link in the root, as spelled on disk
  local listed = {}
  ---@type table<string, "directory"|"link"|"broken"> directories nothing has claimed yet, as spelled on disk
  local unclaimed = {}
  ---@type table<string, string[]> their spellings, by name in lower case
  local spellings = {}
  local cloning = {}

  for _, entry in ipairs(Fs.list_dir(root)) do
    if entry.name:sub(1, 1) == "." then
      -- clutch.rex's own bookkeeping (`.lock`, `.staging-*`); never a plugin, never cleaned here.
    elseif entry.type == "directory" or entry.type == "link" then
      listed[entry.name] = true
      unclaimed[entry.name] = entry.broken and "broken" or (entry.type == "link" and "link" or "directory")
      local folded = fold_name(entry.name)
      spellings[folded] = spellings[folded] or {}
      table.insert(spellings[folded], entry.name)
    elseif entry.type == "file" and entry.name:sub(-8) == ".cloning" then
      cloning[entry.name:sub(1, -9)] = true
    end
  end

  -- A leftover `.cloning` marker (written by clutch.rex before installs were staged) means incomplete.
  for name in pairs(cloning) do
    unclaimed[name] = nil
  end

  --- Take what may be `name`'s out of what Clean may remove, and say what `name`'s directory
  --- is: nil when it has none (or one a `.cloning` marker calls incomplete).
  ---@param name string
  ---@return "directory"|"link"|"broken"|nil
  local function claim(name)
    if listed[name] then
      local kind = unclaimed[name]
      unclaimed[name] = nil
      return kind
    end
    -- None is spelled like the name. One spelled otherwise is this plugin's where its own name
    -- opens it (asked once). A link to nothing can't be opened under any name, so there the
    -- link itself is looked for. Clean gets none of them either way (see above).
    local path = Util.join(root, name)
    local opens, found
    for _, spelling in ipairs(spellings[fold_name(name)] or {}) do
      local kind = unclaimed[spelling]
      if kind ~= nil then
        unclaimed[spelling] = nil
        if found == nil then
          if opens == nil then
            opens = Platform.kind(path) ~= nil
          end
          if opens or (kind == "broken" and Fs.is_symlink(path)) then
            found = kind
          end
        end
      end
    end
    return found
  end

  --- Never leave for Clean a directory spelled like `name` in any letter case, whatever the
  --- filesystem: these are clutch.rex's own, and no plugin can have such a name.
  ---@param name string
  local function reserve(name)
    for _, spelling in ipairs(spellings[fold_name(name)] or {}) do
      unclaimed[spelling] = nil
    end
  end

  local prefix = Platform.fold(root .. "/")
  for _, plugin in pairs(Config.plugins) do
    if plugin.virtual then
      plugin._.is_local = true
      plugin._.installed = true
    elseif plugin.dir and Platform.fold(plugin.dir:sub(1, #prefix)) == prefix then
      -- A symlink under the root points at a checkout clutch.rex doesn't manage: it is a local
      -- plugin like `dir`/`dev`, so update, restore, check, clean, the lockfile, and build
      -- tracking all leave it alone.
      -- A dangling symlink is still the user's link: not installed, reported as broken, and
      -- left alone like any other symlink (install won't replace it).
      local kind = claim(plugin.name)
      local is_link = kind == "link" or kind == "broken"
      plugin._.installed = kind ~= nil and kind ~= "broken"
      plugin._.is_symlink = is_link
      plugin._.is_local = is_link
      plugin._.broken = kind == "broken" and ("symlink " .. plugin.dir .. " points to a missing target") or nil
    else
      plugin._.is_local = true
      plugin._.installed = plugin.dir ~= nil and Fs.is_dir(plugin.dir)
    end
  end

  -- Keep disabled & ignored plugins from being marked for clean unless user wants them removed?
  -- Match lazy.nvim: disabled plugins are marked for clean if unmanaged, ignored optional are preserved.
  if Config.spec then
    for name in pairs(Config.spec.ignore_installed or {}) do
      claim(name)
    end
    for name in pairs(Config.spec.refused or {}) do
      unclaimed[name] = nil
    end
  end

  -- Never mark clutch.rex's managed `shell/` loader dir or its own installation dir for cleanup.
  -- `clutch.rex` is reserved even when Config.me is elsewhere (REX_CLUTCH_PATH): the bootstrap
  -- uses that copy whenever REX_CLUTCH_PATH is unset.
  reserve("shell")
  reserve(M.ME_NAME)
  if Config.me_plugin then
    Config.me_plugin._.installed = Config.me ~= nil and Fs.is_dir(Config.me)
  end
  if Config.me and Platform.fold(Config.me:sub(1, #prefix)) == prefix then
    reserve(Util.basename(Config.me))
  end

  Config.to_clean = {}
  -- An unavailable manifest can be the only declaration of any of these directories.
  -- A later scan (including Sync's) must not turn that uncertainty into permission to delete.
  if Config.spec and Config.spec.incomplete_metadata then
    return
  end
  local clean_names = Util.tbl_keys(unclaimed)
  table.sort(clean_names)
  for _, name in ipairs(clean_names) do
    local kind = unclaimed[name]
    Config.to_clean[#Config.to_clean + 1] = {
      name = name,
      dir = Util.join(root, name),
      _ = {
        kind = "clean",
        installed = true,
        is_symlink = kind == "link" or kind == "broken",
        is_local = kind == "link" or kind == "broken",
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
  Config.me_plugin = spec:me_plugin()
  M.update_state()
  return spec
end

return M
