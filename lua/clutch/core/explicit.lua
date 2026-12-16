-- Optional metadata dependency policy. Inputs here have already passed the metadata sanitizer.
local Platform = require("clutch.core.platform")
local Util = require("clutch.core.util")

local M = {}

---@param spec table
---@param fold_name fun(name: string): string
function M.begin(spec, fold_name)
  spec.explicit_plugins = {}
  spec.explicit_fold_name = fold_name
  spec.pending_dependencies = {}
  for name, plugin in pairs(spec.plugins) do
    spec.explicit_plugins[name] = plugin
  end
end

-- Propagate just the first reason through the graph. Status lists the rest
-- on the supplier itself, including option choices that don't block loading.
local function note(supplier, message)
  local notes = supplier._.dependency_notes or {}
  notes[#notes + 1] = message
  supplier._.dependency_notes = notes
end

---@param spec table
---@param supplier table
---@param reason string
function M.hold(spec, supplier, reason)
  if supplier._.explicit_dependency_hold then
    note(supplier, reason)
  else
    supplier._.explicit_dependency_hold = reason
  end
  spec.incomplete_metadata = spec.incomplete_metadata or reason
end

--- Extract a display name independently of source matching. Deriving it from
--- the whole reference could put a URL's query parameters into a diagnostic.
---@param raw table
---@param identity function
---@return string
local function label(raw, identity)
  local name = raw.name
  if not name and type(raw[1]) == "string" then
    local ref = raw[1]:gsub("[?#].*$", "")
    if ref:find("://", 1, true) then
      ref = ref:match("://[^/]*(/.*)") or ""
    elseif ref:match("^git@") then
      ref = ref:match("^git@[^:]+:(.*)") or ""
    end
    name = identity({ ref })
  end
  return type(name) == "string" and name:match("^[%w_%.%-]+$") and name or "(invalid declaration)"
end

-- Only a simple owner/repository is safe to repeat verbatim. For other
-- sources, direct the reader to the supplier without copying URLs or paths.
---@param raw table
---@return string
---@return boolean? inspect_metadata
local function source_hint(raw)
  local ref = raw[1]
  if not ref then
    return "name only"
  elseif ref:match("^file://") then
    return "file URL", true
  elseif Platform.is_abs(ref) or ref:sub(1, 2) == "~/" or ref:sub(1, 2) == "./" then
    return "local directory", true
  elseif ref:match("^[%w_%-][%w_%.%-]*/[%w_%-][%w_%.%-]*$") then
    return "`" .. ref .. "`"
  elseif ref:find("/", 1, true) or ref:match("^git@") then
    return "remote URL", true
  end
  return "name only"
end

local MISSING = "has no enabled explicit user declaration"

--- Match only declarations that survived the user's pass. Names win over source overrides,
--- except when that source positively identifies a different declaration (an ambiguous request).
---@param spec table
---@param raw table
---@param identity function
---@return table? target
---@return string? reason
---@return boolean? source_differs
local function resolve(spec, raw, identity)
  local name, url, dir = identity(raw)
  local named, sourced = {}, {}
  for declared, plugin in pairs(spec.explicit_plugins) do
    if type(name) == "string" and spec.explicit_fold_name(declared) == spec.explicit_fold_name(name) then
      named[#named + 1] = plugin
    end
    if
      (url and plugin.url == url)
      or (dir and plugin.dir and Platform.fold(Util.norm(plugin.dir)) == Platform.fold(Util.norm(dir)))
    then
      sourced[#sourced + 1] = plugin
    end
  end
  if #named > 1 or #sourced > 1 then
    return nil, "matches more than one user declaration"
  end
  if named[1] and sourced[1] and named[1] ~= sourced[1] then
    return nil, "names one user declaration but its source identifies another"
  end
  local target = named[1] or sourced[1]
  if not target then
    return nil, MISSING
  end
  local differs = (url ~= nil and url ~= target.url)
    or (dir ~= nil and (not target.dir or Platform.fold(Util.norm(dir)) ~= Platform.fold(Util.norm(target.dir))))
  return target, nil, differs or false
end

---@param spec table
---@param supplier table
---@param requester string
---@param raw table
---@param identity function
---@param reason string
local function pending(spec, supplier, requester, raw, identity, reason)
  local name = label(raw, identity)
  local source, inspect_metadata = source_hint(raw)
  local origin = requester == supplier.name and "" or ("In metadata from `%s`, "):format(supplier.name)
  local remedy = reason == MISSING and "Declare the helper in your spec. Use `lazy = true` for on-demand loading."
    or "Resolve the conflicting names or sources in your spec."
  local message = ("%s`%s` requests `%s` (%s), which %s. %s"):format(origin, requester, name, source, reason, remedy)
  if inspect_metadata then
    message = message .. (" Check the metadata in `%s` for the source."):format(supplier.name)
  end
  spec.pending_dependencies[#spec.pending_dependencies + 1] = {
    supplier = supplier.name,
    requester = requester,
    name = name,
    source = source,
    reason = reason,
  }
  M.hold(spec, supplier, message)
  spec:warn(message)
end

-- Metadata can also add fragments to a plugin. Only count the user's
-- fields, regardless of the order in which suppliers are inspected.
local function user_sets(target, field)
  for _, frag in ipairs(target and target._.frags or {}) do
    if not frag.is_pkg and frag.spec[field] ~= nil then
      return true
    end
  end
  return false
end

---@param spec table
---@param supplier table
---@param raw table
---@param identity function
---@param target? table
local function ignored_defaults(spec, supplier, raw, identity, target)
  local fields, missing = {}, {}
  for _, field in ipairs({ "opts", "main", "shell" }) do
    if raw[field] ~= nil then
      fields[#fields + 1] = "`" .. field .. "`"
      if not user_sets(target, field) then
        missing[#missing + 1] = "`" .. field .. "`"
      end
    end
  end
  if #fields > 0 then
    local name = target and target.name or label(raw, identity)
    local message = ("Ignoring %s from `%s` for dependency `%s`."):format(
      table.concat(fields, ", "),
      supplier.name,
      name
    )
    if #missing == 0 then
      spec:log("info", message .. " Using your settings.")
      return
    end
    message = message .. " Set " .. table.concat(missing, ", ") .. " in your spec if needed."
    if Util.tbl_contains(missing, "`opts`") then
      message = message .. " Use `opts = {}` to run setup with no options."
    end
    note(supplier, message)
    spec:warn(message)
  end
end

--- Return only the supplier's defaults. Dependency edges are kept separately until discovery
--- finishes, so neither a helper's options nor its own dependency graph is changed here.
---@param spec table
---@param supplier table
---@param clean table
---@param identity function
---@param is_list_entry? boolean
---@return table? own
function M.apply(spec, supplier, clean, identity, is_list_entry)
  -- An unnamed record belongs to its checkout, including inside a list.
  if is_list_entry and (clean[1] or clean.name) then
    local target = resolve(spec, clean, identity)
    if target ~= supplier then
      ignored_defaults(spec, supplier, clean, identity, target)
      spec:warn(
        ("Ignoring an entry in `%s` targeting another plugin. Defaults belong to the supplying checkout."):format(
          supplier.name
        )
      )
      return nil
    end
  end

  local edges = supplier._.explicit_dependencies or {}
  supplier._.explicit_dependencies = edges
  local function add(target)
    if target ~= supplier and not Util.tbl_contains(edges, target.name) then
      edges[#edges + 1] = target.name
    end
  end
  local visit
  ---@param dependencies any
  ---@param requester string
  local function walk(dependencies, requester)
    if dependencies == nil then
      return
    end
    if type(dependencies) == "string" then
      visit({ dependencies }, requester)
    elseif type(dependencies) == "table" then
      for _, raw in ipairs(dependencies) do
        if type(raw) == "string" then
          visit({ raw }, requester)
        elseif type(raw) == "table" then
          visit(raw, requester)
        end
      end
    end
  end
  visit = function(raw, requester)
    -- Clutch is already running. Only a user fragment can pin it.
    if spec.is_self(raw) then
      spec:add_me_fragment(raw, nil, nil, { is_pkg = true })
      return
    end
    local target, reason, differs = resolve(spec, raw, identity)
    ignored_defaults(spec, supplier, raw, identity, target)
    walk(raw.dependencies, label(raw, identity))
    if not target then
      pending(spec, supplier, requester, raw, identity, reason or "cannot be resolved")
    else
      if differs then
        spec:log(
          "info",
          ("Plugin `%s` requests a different source for `%s` (%s). Using your declared source."):format(
            supplier.name,
            target.name,
            (source_hint(raw))
          )
        )
      end
      add(target)
    end
  end
  walk(clean.dependencies, supplier.name)
  return { name = supplier.name, opts = clean.opts, main = clean.main }
end

--- Add the requested edges after discovery and propagate a policy hold to every dependent.
--- The fixed point terminates even for cycles: each pass can mark only previously unheld nodes.
---@param spec table
function M.finish(spec)
  for _, plugin in pairs(spec.plugins) do
    local edges = {}
    for _, name in ipairs(plugin._.explicit_dependencies or {}) do
      if spec.plugins[name] and not Util.tbl_contains(edges, name) then
        edges[#edges + 1] = name
      end
    end
    for _, name in ipairs(plugin.dependencies) do
      if not Util.tbl_contains(edges, name) then
        edges[#edges + 1] = name
      end
    end
    plugin.dependencies = edges
  end
  local changed = true
  while changed do
    changed = false
    for _, plugin in pairs(spec.plugins) do
      if not plugin._.explicit_dependency_hold then
        for _, name in ipairs(plugin.dependencies) do
          local dep = spec.plugins[name]
          if dep and dep._.explicit_dependency_hold then
            plugin._.explicit_dependency_hold = ("Dependency `%s` cannot load. %s"):format(
              name,
              dep._.explicit_dependency_hold
            )
            changed = true
            break
          end
        end
      end
    end
  end
  -- setup() reports these in both the config and the worker. Avoid repeating a
  -- direct request that already names its supplier and missing declaration.
  local reported = {}
  for _, notice in ipairs(spec.notifs) do
    reported[notice.msg] = true
  end
  local names = Util.tbl_keys(spec.plugins)
  table.sort(names)
  for _, name in ipairs(names) do
    local plugin = spec.plugins[name]
    local reason = plugin._.explicit_dependency_hold
    plugin._.held_back = plugin._.held_back or reason
    if reason and not reported[reason] then
      spec:warn(("Not loading `%s`. %s"):format(name, reason))
    end
  end
end

return M
