-- Generates lua-language-server types for `rex.session.<method>` and `rex.client.<method>` from
-- the document that `rex api list --json` prints.
--
--   luajit tools/rex_meta.lua LIST.json ["rex VERSION"] > meta/rex_methods.lua
--
-- `tools/update-rex-meta.sh` does that against a scratch Rex server. Rex's other Lua functions
-- are not in that document; `meta/rex_api.lua` describes them by hand.
--
-- Rex names a helper after each server method: `rex.session.view{}` calls `session.view` and
-- `rex.client.perform{}` calls `client.perform`. A session helper fills in `session_id` and a
-- client helper fills in `client_id`, so those arguments are optional here. A `session.` method
-- that takes no `session_id` (such as `session.list`) acts on no session and gets no
-- declaration: call it with `rex.call`.

local M = {}

--- The helper namespaces: which server methods each covers, the class that holds them in
--- `meta/rex_api.lua`, and the argument its helpers fill in.
M.GROUPS = {
  { prefix = "session", class = "RexSession", fills = "session_id", needs_fill = true },
  { prefix = "client", class = "RexClient", fills = "client_id", needs_fill = false },
}

local SCALARS = { string = "string", integer = "integer", number = "number", boolean = "boolean" }

---@param t table
---@return string[]
local function sorted_keys(t)
  local keys = {}
  for k in pairs(t) do
    keys[#keys + 1] = k
  end
  table.sort(keys)
  return keys
end

--- `new_split` and `view-layout-node` as `NewSplit` and `ViewLayoutNode`.
---@param s string
---@return string
local function camel(s)
  local out = {}
  for word in tostring(s):gmatch("%w+") do
    out[#out + 1] = word:sub(1, 1):upper() .. word:sub(2)
  end
  return table.concat(out)
end

---@param s any
---@return string
local function one_line(s)
  return (tostring(s):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
end

---@param v any
---@return string
local function literal(v)
  if type(v) ~= "string" then
    return tostring(v)
  end
  return '"' .. v:gsub('[\\"]', "\\%0") .. '"'
end

---@param list string[]
---@param seen table<string, boolean>
---@param item string
local function add_unique(list, seen, item)
  if not seen[item] then
    seen[item] = true
    list[#list + 1] = item
  end
end

local type_of

--- The type of an object schema. One with properties becomes the class `name`, declared in
--- `ctx.classes` ahead of the classes of its own properties.
---@param schema table
---@param name string
---@param ctx table
---@return string
local function object_type(schema, name, ctx)
  local props = schema.properties
  if type(props) ~= "table" or next(props) == nil then
    if type(schema.additionalProperties) == "table" then
      local value, nullable = type_of(schema.additionalProperties, name .. "Value", ctx)
      return "table<string, " .. value .. (nullable and "?" or "") .. ">"
    end
    return "table"
  end
  if schema["$anchor"] ~= nil then
    ctx.anchors[tostring(schema["$anchor"])] = name
  end
  local required = {}
  for _, key in ipairs(type(schema.required) == "table" and schema.required or {}) do
    required[key] = true
  end
  local slot = #ctx.classes + 1
  ctx.classes[slot] = ""
  local lines = { "---@class " .. name }
  local keys = sorted_keys(props)
  -- Required fields first.
  for pass = 1, 2 do
    for _, key in ipairs(keys) do
      if (required[key] == true) == (pass == 1) then
        local prop = props[key]
        -- Lua accepts a block handle wherever the request takes a block ID.
        -- new_split's anchor_id can identify either a block or a split.
        local block_id = ctx.fills ~= nil
          and (
            key == "block_id"
            or key == "block_ids"
            or key:match("_block_id$") ~= nil
            or (name == "RexSessionNewSplitArgs" and key == "anchor_id")
          )
        local field_type, nullable = type_of(prop, name .. camel(key), ctx, block_id)
        local filled = name == ctx.root and key == ctx.fills
        -- Lua drops nil keys. A required input has to be supplied even if its
        -- wire type allows null; a null in a result is an absent Lua field.
        local optional = not required[key] or filled or (ctx.fills == nil and nullable)
        local desc = type(prop) == "table" and prop.description and one_line(prop.description) or ""
        if filled then
          desc = desc .. (desc == "" and "" or " ") .. "Filled in when left out."
        end
        local field = key:match("^[%a_][%w_]*$") and key or ("[" .. literal(key) .. "]")
        lines[#lines + 1] = ("---@field %s%s %s%s"):format(
          field,
          optional and "?" or "",
          field_type,
          desc == "" and "" or (" " .. desc)
        )
      end
    end
  end
  ctx.classes[slot] = table.concat(lines, "\n")
  return name
end

--- The lua-language-server type for a JSON Schema, and whether the schema allows null.
---@param schema any
---@param name string the class name to use if the schema is an object with properties
---@param ctx table
---@param block_id? boolean whether an input string (or array element) accepts a block handle
---@return string
---@return boolean nullable
function type_of(schema, name, ctx, block_id)
  if type(schema) ~= "table" then
    return "any", false
  end
  if schema["$ref"] ~= nil then
    local anchor = tostring(schema["$ref"]):gsub("^#", "")
    return ctx.anchors[anchor] or "table", false
  end
  local parts, seen, nullable = {}, {}, false
  if type(schema.anyOf) == "table" then
    for i, option in ipairs(schema.anyOf) do
      local option_type, option_nullable = type_of(option, name .. "Option" .. i, ctx, block_id)
      nullable = nullable or option_nullable
      add_unique(parts, seen, option_type)
    end
    return table.concat(parts, "|"), nullable
  end
  local types = schema.type
  if type(types) ~= "table" then
    types = { types }
  end
  for _, t in ipairs(types) do
    if t == "null" then
      nullable = true
    elseif t == "object" then
      add_unique(parts, seen, object_type(schema, name, ctx))
    elseif t == "array" then
      local item, item_nullable = type_of(schema.items, name .. "Item", ctx, block_id)
      if item_nullable then
        item = item .. "?"
      end
      if item:find("[|?]") then
        item = "(" .. item .. ")"
      end
      add_unique(parts, seen, item .. "[]")
    elseif t == "string" and type(schema.enum) == "table" and #schema.enum > 0 then
      for _, value in ipairs(schema.enum) do
        add_unique(parts, seen, literal(value))
      end
    else
      add_unique(parts, seen, SCALARS[t] or "any")
      if block_id and t == "string" then
        add_unique(parts, seen, "RexBlockHandle")
      end
    end
  end
  if #parts == 0 then
    parts[1] = "any"
  end
  return table.concat(parts, "|"), nullable
end

--- The type of a method's arguments or result, with the classes it needs appended to `classes`.
--- A reference may come before the object it names, so the names are collected first.
---@param schema any
---@param name string
---@param fills? string the argument the helper fills in
---@param classes string[]
---@return string
local function root_type(schema, name, fills, classes)
  local names = { anchors = {}, classes = {}, root = name, fills = fills }
  type_of(schema, name, names)
  return (type_of(schema, name, { anchors = names.anchors, classes = classes, root = name, fills = fills }))
end

---@param schema any
---@return boolean
local function has_properties(schema)
  return type(schema) == "table" and type(schema.properties) == "table" and next(schema.properties) ~= nil
end

--- The declaration of one helper: its argument and result classes, then the function.
---@param group table one of `M.GROUPS`
---@param short string the method's name without its prefix
---@param method table the method's entry in the document
---@return string
local function declare(group, short, method)
  local base = "Rex" .. camel(group.prefix) .. camel(short)
  local blocks = {}
  local args_type, args_optional = "table", true
  if has_properties(method.input_schema) then
    args_type = root_type(method.input_schema, base .. "Args", group.fills, blocks)
    for _, key in ipairs(type(method.input_schema.required) == "table" and method.input_schema.required or {}) do
      if key ~= group.fills then
        args_optional = false
      end
    end
  end
  local result_type = "table"
  if has_properties(method.output_schema) then
    result_type = root_type(method.output_schema, base .. "Result", nil, blocks)
  end
  local lines = {}
  if method.description ~= nil and one_line(method.description) ~= "" then
    lines[#lines + 1] = "---" .. one_line(method.description)
  end
  lines[#lines + 1] = ("---@param args%s %s"):format(args_optional and "?" or "", args_type)
  lines[#lines + 1] = ("---@return %s? result"):format(result_type)
  lines[#lines + 1] = "---@return string? error"
  lines[#lines + 1] = ("function %s.%s(args) end"):format(group.class, short)
  blocks[#blocks + 1] = table.concat(lines, "\n")
  return table.concat(blocks, "\n\n")
end

--- The methods of `doc` that `group` has helpers for, by short name.
---@param doc table
---@param group table
---@return table<string, table>
local function helpers(doc, group)
  local found = {}
  for _, method in ipairs(type(doc.methods) == "table" and doc.methods or {}) do
    local name = type(method) == "table" and method.name
    local short = type(name) == "string" and name:match("^" .. group.prefix .. "%.([%a_][%w_]*)$")
    if short then
      local props = type(method.input_schema) == "table" and method.input_schema.properties
      if not group.needs_fill or (type(props) == "table" and props[group.fills] ~= nil) then
        found[short] = method
      end
    end
  end
  return found
end

--- The text of `meta/rex_methods.lua` for the document `rex api list --json` printed.
---@param doc table
---@param opts? {version?: string}
---@return string
function M.generate(doc, opts)
  local out = {
    "---@meta",
    "-- LuaLS types for `rex.session.<method>` and `rex.client.<method>`.",
    "-- Generated by tools/rex_meta.lua from `rex api list --json`" .. (opts and opts.version and (" (" .. one_line(
      opts.version
    ) .. ")") or "") .. ".",
    "-- Do not edit: run tools/update-rex-meta.sh instead. `meta/rex_api.lua` has the rest of the API.",
  }
  for _, group in ipairs(M.GROUPS) do
    local found = helpers(doc, group)
    out[#out + 1] = ""
    out[#out + 1] = ("-- rex.%s.<method>: %s"):format(
      group.prefix,
      group.needs_fill and ("the `" .. group.prefix .. ".` methods that take `" .. group.fills .. "`")
        or ("every `" .. group.prefix .. ".` method")
    )
    out[#out + 1] = ""
    out[#out + 1] = "---@class " .. group.class
    out[#out + 1] = "local " .. group.class .. " = {}"
    for _, short in ipairs(sorted_keys(found)) do
      out[#out + 1] = ""
      out[#out + 1] = declare(group, short, found[short])
    end
  end
  return table.concat(out, "\n") .. "\n"
end

---@param argv string[]
local function main(argv)
  if not argv[1] then
    io.stderr:write('usage: tools/rex_meta.lua LIST.json ["rex VERSION"] > meta/rex_methods.lua\n')
    os.exit(2)
  end
  local file, open_err = io.open(argv[1], "r")
  if not file then
    io.stderr:write(tostring(open_err) .. "\n")
    os.exit(1)
  end
  local text = file:read("*a")
  file:close()
  local doc, err = require("clutch.core.util").json_decode(text)
  if type(doc) ~= "table" or type(doc.methods) ~= "table" then
    io.stderr:write(argv[1] .. " is not the output of `rex api list --json`: " .. tostring(err or "no methods") .. "\n")
    os.exit(1)
  end
  io.write(M.generate(doc, { version = argv[2] }))
end

-- Run as a script (not loaded with `require`): `arg[0]` is this file.
if type(arg) == "table" and type(arg[0]) == "string" and arg[0]:match("rex_meta%.lua$") then
  local root = arg[0]:match("^(.*)/tools/[^/]+$") or "."
  package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
  main(arg)
end

return M
