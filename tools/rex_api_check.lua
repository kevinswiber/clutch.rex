-- Compares `meta/rex_api.lua`, the part of Rex's Lua API that is written by hand, with the API a Rex
-- really has. `tools/update-rex-meta.sh` runs it.
--
--   luajit tools/rex_api_check.lua words REX_BINARY meta/rex_api.lua > WORDS
--   luajit tools/rex_api_check.lua report WORDS PROBE_OUTPUT meta/rex_api.lua ["rex VERSION"]
--
-- Rex can list its functions, but not the fields their option tables take. It does report a field it
-- doesn't know, so `words` collects every name in the Rex binary, `tools/rex_api_probe.lua` tries
-- each of them as a field, and `report` compares the ones Rex took with the stubs. What it prints is
-- what Rex said. It can still miss a new field: the binary keeps some names run together with others.
--
-- Not compared, because Rex doesn't say: positional arguments, results, what an action or handler
-- gets, the fields of `rex.json.encode`, `rex.layout.block`, and `rex.unbind`, and all descriptions.

local M = {}

--- A field no Rex has, the last word of every list. A probe that doesn't report it told us nothing.
M.SENTINEL = "clutch_no_such_field"

--- What Rex doesn't report as unknown although the function doesn't take it. `rex.exec` knows
--- `detach` only to say that it needs `rex.exec.start`. A matcher is a table with `args` and `match`,
--- so one of them among its options makes Rex complain about the whole table.
---@type table<string, table<string, boolean>>
M.NOT_FIELDS = { RexExecOptions = { detach = true }, RexMatchOptions = { args = true, match = true } }

---@class RexApiField
---@field optional boolean
---@field type string

---@class RexApiClass
---@field parent? string
---@field fields table<string, RexApiField>

---@class RexApiProbe
---@field names table<string, string> the type of each name under `rex`, by its path
---@field open table<string, boolean> the tables that make up their members
---@field members table<string, table<string, boolean>> what each handle answers to, by class
---@field rejected table<string, table<string, boolean>> the fields Rex doesn't know, by class
---@field takes table<string, table<string, string>> what Rex says a field must be, by class
---@field units integer how many probes ran
---@field failed string[] the classes with a probe that told us nothing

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

--- The lines of `text`.
---@param text string
---@return fun(): string?
local function lines(text)
  return text:gmatch("([^\r\n]+)")
end

--- The classes a stub file declares, with the functions on each among its fields. `rex` itself is
--- the class `Rex`.
---@param text string
---@return table<string, RexApiClass>
function M.parse_stubs(text)
  local classes = {}
  ---@type RexApiClass?
  local current
  for line in lines(text) do
    local class, rest = line:match("^%-%-%-@class%s+([%w_]+)(.*)$")
    local field, mark, field_type = line:match("^%-%-%-@field%s+([%a_][%w_]*)(%??)%s+(.+)$")
    local owner, func = line:match("^function%s+([%w_]+)[.:]([%w_]+)%s*%(")
    if class then
      current = { parent = rest:match("^%s*:%s*([%w_]+)"), fields = {} }
      classes[class] = current
    elseif field and current then
      current.fields[field] = { optional = mark == "?", type = field_type }
    elseif owner then
      local name = owner == "rex" and "Rex" or owner
      classes[name] = classes[name] or { fields = {} }
      classes[name].fields[func] = { optional = false, type = "function" }
    end
  end
  return classes
end

--- The fields of a class, with the ones it inherits.
---@param classes table<string, RexApiClass>
---@param name string
---@return table<string, RexApiField>
function M.fields_of(classes, name)
  local fields = {}
  ---@type RexApiClass?
  local class = classes[name]
  while class do
    for field, info in pairs(class.fields) do
      fields[field] = fields[field] or info
    end
    -- Not `class = class.parent and ...`, which leaves `class` as it is in Rex 1.0.1 (AGENTS.md).
    local parent = class.parent
    class = parent and classes[parent]
  end
  return fields
end

--- Every name in `binary` that could be a field, then the ones the stubs have, then the sentinel.
--- Also how many names the stubs have, and how many of those `binary` has: how well this finds a
--- field nobody told it about.
---@param binary string
---@param classes table<string, RexApiClass>
---@return string[] words
---@return integer known
---@return integer found
function M.words(binary, classes)
  local seen, words = {}, {}
  for word in binary:gmatch("[a-z][a-z0-9_]+") do
    -- Longer runs are names without a space between them.
    if #word <= 24 and not seen[word] then
      seen[word] = true
      words[#words + 1] = word
    end
  end
  local stubs = {}
  for name in pairs(classes) do
    for field in pairs(M.fields_of(classes, name)) do
      stubs[field] = true
    end
  end
  local known, found = 0, 0
  for _, field in ipairs(sorted_keys(stubs)) do
    known = known + 1
    if seen[field] then
      found = found + 1
    else
      words[#words + 1] = field
    end
  end
  words[#words + 1] = M.SENTINEL
  return words, known, found
end

--- What `tools/rex_api_probe.lua` found: the output of its script, then for each probe a
--- `unit CLASS PART` line and what `rex config check` printed.
---@param text string
---@return RexApiProbe
function M.parse_probe(text)
  ---@type RexApiProbe
  local probe = { names = {}, open = {}, members = {}, rejected = {}, takes = {}, units = 0, failed = {} }
  local class, answered, failed = nil, true, {}
  local function finish()
    if class and not answered and not failed[class] then
      failed[class] = true
      probe.failed[#probe.failed + 1] = class
    end
  end
  for line in lines(text) do
    local unit = line:match("^unit (%S+)")
    if unit then
      finish()
      class, answered = unit, false
      probe.units = probe.units + 1
      probe.rejected[class] = probe.rejected[class] or {}
      probe.takes[class] = probe.takes[class] or {}
    elseif class then
      local field = line:match('unknown %a+ "([%w_]+)"') or line:match('"([%w_]+)" is not supported by this version')
      if field then
        probe.rejected[class][field] = true
        answered = answered or field == M.SENTINEL
      else
        local name, takes = line:match('([%w_]+)"? must be (.-), got ')
        if name then
          probe.takes[class][name] = takes
        end
      end
    else
      local path, kind = line:match("^name (%S+) (%S+)$")
      local open = line:match("^open (%S+)$")
      local handle = line:match("^handle (%S+)$")
      local owner, member = line:match("^member (%S+) (%S+) %S+$")
      if path then
        probe.names[path] = kind
      elseif open then
        probe.open[open] = true
      elseif handle then
        probe.members[handle] = probe.members[handle] or {}
      elseif owner then
        probe.members[owner] = probe.members[owner] or {}
        probe.members[owner][member] = true
      end
    end
  end
  finish()
  return probe
end

--- Whether the stubs declare a field only to say that the function doesn't take it.
---@param info RexApiField
---@return boolean
local function declared_nil(info)
  return info.type:match("^%S+") == "nil"
end

--- The names under `rex` that the stubs declare, by path.
---@param classes table<string, RexApiClass>
---@return table<string, {optional: boolean, parent: string}>
local function declared_names(classes)
  local names = {}
  for field, info in pairs(M.fields_of(classes, "Rex")) do
    local path = "rex." .. field
    names[path] = { optional = info.optional, parent = "rex" }
    local class = info.type:match("^Rex[%w_]*")
    if class then
      for member, member_info in pairs(M.fields_of(classes, class)) do
        names[path .. "." .. member] = { optional = member_info.optional, parent = path }
      end
    end
  end
  return names
end

--- The differences between the stubs and what a Rex answered, one line each.
---@param classes table<string, RexApiClass>
---@param probe RexApiProbe
---@param words string[]
---@return string[]
function M.compare(classes, probe, words)
  local out = {}
  local function add(...)
    out[#out + 1] = string.format(...)
  end

  local declared = declared_names(classes)
  if next(probe.names) == nil or probe.units == 0 then
    add("Rex didn't answer the probe, so nothing was compared")
    return out
  end
  for _, path in ipairs(sorted_keys(probe.names)) do
    if not declared[path] then
      add("%s: missing from the stubs (a %s)", path, probe.names[path])
    end
  end
  for _, path in ipairs(sorted_keys(declared)) do
    local info = declared[path]
    if not probe.names[path] and not info.optional and not probe.open[info.parent] then
      add("%s: this Rex doesn't have it", path)
    end
  end

  for _, class in ipairs(sorted_keys(probe.members)) do
    local fields, members = M.fields_of(classes, class), probe.members[class]
    for _, member in ipairs(sorted_keys(members)) do
      if not fields[member] then
        add("%s.%s: missing from the stubs", class, member)
      end
    end
    for _, field in ipairs(sorted_keys(fields)) do
      if not members[field] and not fields[field].optional then
        add("%s.%s: this Rex doesn't have it", class, field)
      end
    end
  end

  local failed = {}
  for _, class in ipairs(probe.failed) do
    failed[class] = true
    add("%s: couldn't check its fields, because Rex didn't report one that doesn't exist", class)
  end
  for _, class in ipairs(sorted_keys(probe.rejected)) do
    if not failed[class] then
      local fields, rejected = M.fields_of(classes, class), probe.rejected[class]
      local taken, ignored = {}, M.NOT_FIELDS[class] or {}
      for _, word in ipairs(words) do
        if not rejected[word] and not ignored[word] and (not fields[word] or declared_nil(fields[word])) then
          taken[word] = true
        end
      end
      for _, word in ipairs(sorted_keys(taken)) do
        local takes = probe.takes[class][word]
        local problem = fields[word] and "nil in the stubs, but this Rex takes it" or "missing from the stubs"
        add("%s.%s: %s%s", class, word, problem, takes and (" (must be " .. takes .. ")") or "")
      end
      for _, field in ipairs(sorted_keys(fields)) do
        if rejected[field] and not declared_nil(fields[field]) then
          add("%s.%s: this Rex doesn't take it", class, field)
        end
      end
    end
  end
  return out
end

---@param message string
local function fail(message)
  io.stderr:write(message .. "\n")
  os.exit(1)
end

---@param path string
---@return string
local function read(path)
  local file, err = io.open(path, "rb")
  if not file then
    fail(tostring(err))
    return ""
  end
  local text = file:read("*a")
  file:close()
  return text
end

---@param argv string[]
local function main(argv)
  if argv[1] == "words" and argv[3] then
    local words, known, found = M.words(read(argv[2]), M.parse_stubs(read(argv[3])))
    io.write(table.concat(words, "\n"), "\n")
    io.stderr:write(
      ("looking for new fields among %d names in the Rex binary (it has %d of the %d in the stubs)\n"):format(
        #words,
        found,
        known
      )
    )
  elseif argv[1] == "report" and argv[4] then
    local words = {}
    for word in lines(read(argv[2])) do
      words[#words + 1] = word
    end
    local differences = M.compare(M.parse_stubs(read(argv[4])), M.parse_probe(read(argv[3])), words)
    local version = argv[5] or "this Rex"
    if #differences > 0 then
      fail("meta/rex_api.lua differs from " .. version .. ":\n  " .. table.concat(differences, "\n  "))
    end
    io.stderr:write("meta/rex_api.lua matches " .. version .. "\n")
  else
    io.stderr:write(
      "usage: tools/rex_api_check.lua words REX_BINARY STUBS > WORDS\n"
        .. '       tools/rex_api_check.lua report WORDS PROBE_OUTPUT STUBS ["rex VERSION"]\n'
    )
    os.exit(2)
  end
end

-- Run as a script (not loaded with `require`): `arg[0]` is this file.
if type(arg) == "table" and type(arg[0]) == "string" and arg[0]:match("rex_api_check%.lua$") then
  main(arg)
end

return M
