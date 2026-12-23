-- Asks a Rex which Lua functions it has and which fields its option tables take.
-- `tools/update-rex-meta.sh` runs it and gives what it prints to `tools/rex_api_check.lua`.
--
-- Run as a script (`rex do`), it prints the names under `rex`, the members of the handles, and one
-- `probe UNIT` line for each question about fields. Each UNIT is then a config load of this file:
--
--   CLUTCH_PROBE=UNIT rex config check tools/rex_api_probe.lua
--
-- Rex reports each field it doesn't know by name, so a field without such a report is one it has.
-- `$CLUTCH_WORDS` names the file with the fields to try, one per line.

-- A value no field takes. Rex refuses a field it knows because of it, saying what the field takes,
-- and nothing a probe names is ever started or declared.
local WRONG = coroutine.create(function() end)

-- Never started: every call that takes it is refused or only declares it. It doesn't exist either.
local ARGV = { "/nonexistent/clutch-probe" }

---@param base table
---@param field string
---@param value? any
---@return any
local function with(base, field, value)
  base[field] = value == nil and WRONG or value
  return base
end

--- One call per probe, by the class in `meta/rex_api.lua` it is about: `has` says whether this Rex
--- has the function, `try` passes it the field, with `i` to make names unique. Rex stops a config
--- load after 5 seconds, so a slow probe is split into `parts` loads.
---@type {class: string, parts?: integer, has: (fun(): any), try: fun(field: string, i: integer)}[]
local PROBES = {
  {
    class = "RexAction",
    has = function()
      return rex.action
    end,
    try = function(field, i)
      rex.action(with({ name = "p" .. i, title = "t", run = function() end }, field))
    end,
  },
  {
    class = "RexPluginSpec",
    has = function()
      return rex.plugin
    end,
    try = function(field, i)
      rex.plugin(with({ name = "p" .. i, command = ARGV }, field))
    end,
  },
  {
    class = "RexHostSpec",
    has = function()
      return rex.host
    end,
    try = function(field, i)
      rex.host(with({ label = "p" .. i, endpoints = { "ssh://p" } }, field))
    end,
  },
  {
    class = "RexModeOptions",
    has = function()
      return rex.mode
    end,
    try = function(field, i)
      rex.mode("p" .. i, with({}, field))
    end,
  },
  {
    class = "RexBindingFilter",
    has = function()
      return rex.bindings
    end,
    try = function(field)
      rex.bindings(with({}, field))
    end,
  },
  -- A field Rex doesn't know is only a warning, and the command would start. `detach` is what Rex
  -- looks at last, so a wrong one stops that and still lets Rex say what another field takes.
  {
    class = "RexExecOptions",
    has = function()
      return rex.exec
    end,
    try = function(field)
      rex.exec(ARGV, with({ detach = WRONG }, field))
    end,
  },
  {
    class = "RexExecStartOptions",
    has = function()
      return rex.exec.start
    end,
    try = function(field)
      rex.exec.start(ARGV, with({ detach = WRONG }, field))
    end,
  },
  {
    class = "RexExecSessionOptions",
    has = function()
      return rex.exec.session
    end,
    try = function(field)
      rex.exec.session(ARGV, with({}, field))
    end,
  },
  {
    class = "RexUIInputOptions",
    has = function()
      return rex.ui.input
    end,
    try = function(field)
      rex.ui.input(with({ title = "t" }, field))
    end,
  },
  {
    class = "RexUIPickOptions",
    has = function()
      return rex.ui.pick
    end,
    try = function(field)
      rex.ui.pick(with({ title = "t", items = { "a" } }, field))
    end,
  },
  {
    class = "RexUIPickItem",
    has = function()
      return rex.ui.pick
    end,
    try = function(field)
      rex.ui.pick({ title = "t", items = { with({ id = "a" }, field) } })
    end,
  },
  -- `rex.fs` names only the first unknown option of a load and `rex.json.decode` none, so their
  -- options can't be probed. `meta/rex_api_strings.txt` shows a new one.
  {
    class = "RexProfileStartOptions",
    has = function()
      return rex.profile and rex.profile.start
    end,
    try = function(field)
      pcall(rex.profile.start, with({}, field))
      rex.profile.stop()
    end,
  },
  -- Rex raises this one instead of reporting it, and looks at the options before it looks for the
  -- block, so no probe asks a server.
  {
    class = "RexBlockOptions",
    has = function()
      local mt = getmetatable(rex.block)
      return type(mt) == "table" and mt.__call
    end,
    try = function(field)
      local ok, err = pcall(rex.block, "clutch-probe", with({}, field))
      print(ok and "" or tostring(err))
    end,
  },
  -- A matcher is only looked at once it is in a setting, and a setting can't hold WRONG. Adding a
  -- rule takes longer the more there are.
  {
    class = "RexMatchOptions",
    parts = 8,
    has = function()
      return rex.match
    end,
    try = function(field, i)
      rex.set("resume.trust.p" .. i, { command = { "p", rex.match.uuid(with({}, field, 1)) } })
    end,
  },
  {
    class = "RexMatch",
    parts = 8,
    has = function()
      return rex.match
    end,
    try = function(field, i)
      rex.set("resume.trust.p" .. i, { command = { "p", rex.match[field] } })
    end,
  },
}

---@param path string
---@return string[]
local function read_words(path)
  local words = {}
  for word in io.lines(path) do
    words[#words + 1] = word
  end
  return words
end

--- Tries the words of one part. Every part ends with the last word of the file, a name no Rex has:
--- a load that doesn't report it was stopped early, or says it in words we don't know.
---@param unit string
---@param words string[]
local function run(unit, words)
  local class, part = unit:match("^(%S+) (%d+)$")
  for _, probe in ipairs(PROBES) do
    if probe.class == class then
      for i = tonumber(part) or 1, #words - 1, probe.parts or 1 do
        pcall(probe.try, words[i], i)
      end
      pcall(probe.try, words[#words], #words)
    end
  end
end

--- Prints `name PATH TYPE` for what is under `rex`, and `open PATH` for a table that makes up its
--- members when they are looked up (`rex.session`), where a name that isn't listed may still work.
local function print_names()
  for name, value in pairs(rex) do
    print("name rex." .. name .. " " .. type(value))
    if type(value) == "table" and name ~= "args" then
      local mt = getmetatable(value)
      if type(mt) == "table" and mt.__index ~= nil then
        print("open rex." .. name)
      end
      for member, member_value in pairs(value) do
        print("name rex." .. name .. "." .. tostring(member) .. " " .. type(member_value))
      end
    end
  end
end

--- Prints `member CLASS NAME TYPE` for what a handle answers to. A block handle isn't here: any name
--- is one of the block's methods to it. Without a handle the script has to fail: the check only
--- compares the handles it is told about.
---@param words string[]
local function print_members(words)
  local command = assert(rex.exec.start({ "true" }))
  local timer = assert(rex.after(60, function() end))
  local handles = { RexTimer = timer, RexExecHandle = command }
  for class, handle in pairs(handles) do
    print("handle " .. class)
    for _, word in ipairs(words) do
      local ok, value = pcall(function()
        return handle[word]
      end)
      if ok and value ~= nil then
        print("member " .. class .. " " .. word .. " " .. type(value))
      end
    end
  end
  timer:cancel()
end

local words = read_words(assert(os.getenv("CLUTCH_WORDS"), "CLUTCH_WORDS is not set"))
local unit = os.getenv("CLUTCH_PROBE")
if unit then
  run(unit, words)
else
  print_names()
  print_members(words)
  for _, probe in ipairs(PROBES) do
    local ok, has = pcall(probe.has)
    if ok and has then
      for part = 1, probe.parts or 1 do
        print("probe " .. probe.class .. " " .. part)
      end
    end
  end
end
