-- The stub check (`tools/rex_api_check.lua`): what it reads out of the hand-written stubs and out of
-- a Rex's answers, and which differences it reports.
--
--   tests/run.sh rex tests/rex_api_check_spec.lua
--   luajit tests/rex_api_check_spec.lua
--   lua5.4 tests/rex_api_check_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. root_dir .. "/tools/?.lua;" .. package.path

local Check = require("rex_api_check")
local Fs = require("clutch.core.fs")
local T = require("helpers.build").new("rex_api_check")

io.stderr:write("Running clutch.rex stub check tests in " .. _VERSION .. "...\n")

local STUBS = [[
---@meta
---@class RexCommon
---@field cwd? string

---@class RexExecOptions: RexCommon
---@field stdin? string
---@field detach? nil Only rex.exec.start takes it.

---@class RexExec
---@overload fun(argv: string[], opts?: RexExecOptions): table?
local RexExec = {}
function RexExec.start(argv, opts) end

---@class RexSession

---@class RexClient
local RexClient = {}
function RexClient.queue(name, args) end

---@class RexMatch
---@field uuid RexMatcher
local RexMatch = {}
function RexMatch.under(dir) end

---@class RexTimer
local RexTimer = {}
function RexTimer:cancel() end

---@class Rex
---@field exec RexExec
---@field session RexSession
---@field client RexClient
---@field match RexMatch
---@field args? table Script only.
rex = {}
function rex.bind(key, action) end
]]

-- What the script of a Rex that matches STUBS prints. `rex.session`, `rex.client`, and `rex.match`
-- make up members when asked, and `rex.match` lists none of its own.
local NAMES = {
  "name rex.bind function",
  "name rex.exec table",
  "name rex.exec.start function",
  "name rex.session table",
  "open rex.session",
  "name rex.client table",
  "open rex.client",
  "name rex.client.queue function",
  "name rex.match table",
  "open rex.match",
  "handle RexTimer",
  "member RexTimer cancel function",
  "probe RexExecOptions 1",
  "probe RexMatch 1",
}
local WORDS = { "cwd", "stdin", "detach", "uuid", "under", "zebra", Check.SENTINEL }

--- What `rex config check` prints when Rex doesn't know the option `field`.
---@param field string
---@return string
local function unknown(field)
  return 'warning p.lua:1: rex.exec: option "' .. field .. '" is not supported by this version of Rex and was ignored'
end

--- One probe's output, in which Rex reports each of `words` as unknown but those in `taken`.
---@param class string
---@param part integer
---@param taken string[]
---@param words? string[]
---@return string[]
local function unit(class, part, taken, words)
  local takes = {}
  for _, word in ipairs(taken) do
    takes[word] = true
  end
  local out = { "unit " .. class .. " " .. part }
  for _, word in ipairs(words or WORDS) do
    if not takes[word] then
      out[#out + 1] = unknown(word)
    end
  end
  return out
end

---@param ... string[] lists of lines
---@return string
local function output(...)
  local all = {}
  for _, list in ipairs({ ... }) do
    for _, line in ipairs(list) do
      all[#all + 1] = line
    end
  end
  return table.concat(all, "\n") .. "\n"
end

---@param list string[]
---@param line string
---@return string[]
local function without(list, line)
  local out = {}
  for _, item in ipairs(list) do
    if item ~= line then
      out[#out + 1] = item
    end
  end
  T.assert_true(#out == #list - 1, "not one line of the list: " .. line)
  return out
end

---@param probe string
---@param words? string[]
---@param stubs? string
---@return string
local function compare(probe, words, stubs)
  return table.concat(Check.compare(Check.parse_stubs(stubs or STUBS), Check.parse_probe(probe), words or WORDS), "\n")
end

---@param want string
---@param got string
local function same(want, got)
  T.assert_true(want == got, "want:\n" .. want .. "\ngot:\n" .. got)
end

local EXEC = unit("RexExecOptions", 1, { "cwd", "stdin", "detach" })
local MATCH = unit("RexMatch", 1, { "uuid", "under" })

T.test("stubs that match what Rex answers have no differences", function()
  same("", compare(output(NAMES, EXEC, MATCH)))
end)

T.test("a function the stubs don't have is reported, and so is one Rex doesn't have", function()
  local names = { "name rex.plugin table", "name rex.plugin.restart function" }
  same(
    "rex.plugin: missing from the stubs (a table)\nrex.plugin.restart: missing from the stubs (a function)",
    compare(output(names, NAMES, EXEC, MATCH))
  )
  local fewer = without(without(NAMES, "name rex.bind function"), "name rex.exec.start function")
  same(
    "rex.bind: this Rex doesn't have it\nrex.exec.start: this Rex doesn't have it",
    compare(output(fewer, EXEC, MATCH))
  )
end)

T.test("a function written by hand on a table that makes up its members is still compared", function()
  -- `rex.client.anything` is a function, but Rex lists `queue` by name, so a helper it doesn't
  -- list isn't one of its own.
  same(
    "rex.client.queue: this Rex doesn't have it",
    compare(output(without(NAMES, "name rex.client.queue function"), EXEC, MATCH))
  )
  local stubs = STUBS:gsub("function RexClient.queue", "function RexClient.bogus() end\n%0")
  same("rex.client.bogus: this Rex doesn't have it", compare(output(NAMES, EXEC, MATCH), nil, stubs))
end)

T.test("the members of a table that lists none are compared by its probe", function()
  same("", compare(output(NAMES, EXEC, MATCH)))
  same(
    "RexMatch.zebra: missing from the stubs\nRexMatch.under: this Rex doesn't take it",
    compare(output(NAMES, EXEC, unit("RexMatch", 1, { "uuid", "zebra" })))
  )
  -- Without the probe nothing says what the table has.
  same(
    "rex.match.under: this Rex doesn't have it\nrex.match.uuid: this Rex doesn't have it",
    compare(output(without(NAMES, "probe RexMatch 1"), EXEC))
  )
end)

T.test("a method of a handle is compared in both directions", function()
  local names = without(NAMES, "member RexTimer cancel function")
  names[#names + 1] = "member RexTimer pause function"
  same(
    "RexTimer.pause: missing from the stubs\nRexTimer.cancel: this Rex doesn't have it",
    compare(output(names, EXEC, MATCH))
  )
end)

T.test("a field Rex takes and the stubs don't have is reported with what it takes", function()
  local takes = "warning p.lua:1: rex.exec: stdout must be true, false or a function, got thread"
  local words = { "cwd", "stdin", "stdout", "quiet", "uuid", "under", Check.SENTINEL }
  local exec = unit("RexExecOptions", 1, { "cwd", "stdin", "stdout", "quiet" }, words)
  exec[#exec + 1] = takes
  same(
    "RexExecOptions.quiet: missing from the stubs\n"
      .. "RexExecOptions.stdout: missing from the stubs (must be true, false or a function)",
    compare(output(NAMES, exec, unit("RexMatch", 1, { "uuid", "under" }, words)), words)
  )
end)

T.test("a field Rex doesn't take is reported, also an inherited one, but not one of type nil", function()
  same(
    "RexExecOptions.cwd: this Rex doesn't take it",
    compare(output(NAMES, unit("RexExecOptions", 1, { "stdin" }), MATCH))
  )
end)

T.test("a field the stubs say is nil is reported when Rex takes it", function()
  local stubs = STUBS:gsub("stdin%? string", "stdin? nil It isn't taken.")
  local exec = unit("RexExecOptions", 1, { "cwd", "stdin", "detach" })
  exec[#exec + 1] = "warning p.lua:1: rex.exec: stdin must be a string or true, got thread"
  -- `detach` is nil too and Rex doesn't report it, but only to say which function takes it.
  same(
    "RexExecOptions.stdin: nil in the stubs, but this Rex takes it (must be a string or true)",
    compare(output(NAMES, exec, MATCH), nil, stubs)
  )
end)

T.test("what Rex knows without taking it can't be declared as taken", function()
  local stubs = STUBS:gsub("detach%? nil", "detach? boolean")
    .. "---@class RexExecStartOptions: RexCommon\n---@field detach? boolean\n"
    .. "---@class RexMatchOptions\n---@field prefix? string\n---@field args? string\n---@field match? string\n"
  local words = { "cwd", "stdin", "detach", "uuid", "under", "prefix", "args", "match", Check.SENTINEL }
  local probe = output(
    NAMES,
    { "probe RexExecStartOptions 1", "probe RexMatchOptions 1" },
    unit("RexExecOptions", 1, { "cwd", "stdin", "detach" }, words),
    unit("RexMatch", 1, { "uuid", "under" }, words),
    unit("RexExecStartOptions", 1, { "cwd", "detach" }, words),
    -- Rex refuses the whole matcher for `args` or `match`, without naming it as unknown.
    unit("RexMatchOptions", 1, { "prefix", "args", "match" }, words)
  )
  same(
    "RexExecOptions.detach: this Rex doesn't take it\n"
      .. "RexMatchOptions.args: this Rex doesn't take it\n"
      .. "RexMatchOptions.match: this Rex doesn't take it",
    compare(probe, words, stubs)
  )
  -- Left out, or nil, they are right. `rex.exec.start` does take `detach`.
  stubs = stubs:gsub("detach%? boolean", "detach? nil", 1):gsub("%-%-%-@field args%? string\n", "")
  same("RexMatchOptions.match: this Rex doesn't take it", compare(probe, words, stubs))
end)

T.test("a probe that doesn't report the field no Rex has is no answer", function()
  local message = "RexExecOptions: couldn't check its fields, because Rex didn't report one that doesn't exist"
  same(message, compare(output(NAMES, { "unit RexExecOptions 1", "Error: context deadline exceeded" }, MATCH)))
  -- One part of several is enough, whichever it is.
  local names = { "probe RexExecOptions 2" }
  local second = unit("RexExecOptions", 2, { "cwd", "stdin", "detach" })
  same(message, compare(output(NAMES, names, { "unit RexExecOptions 1" }, second, MATCH)))
  same(message, compare(output(NAMES, names, EXEC, { "unit RexExecOptions 2", unknown("zebra") }, MATCH)))
  same("", compare(output(NAMES, names, EXEC, second, MATCH)))
end)

T.test("a probe that was planned and didn't run is no answer", function()
  -- The field it would have found goes unnoticed otherwise.
  local stubs = STUBS:gsub("%-%-%-@field stdin%? string\n", "")
  same("RexExecOptions.stdin: missing from the stubs", compare(output(NAMES, EXEC, MATCH), nil, stubs))
  same(
    "RexExecOptions: couldn't check its fields, because its probe 1 didn't run",
    compare(output(NAMES, MATCH), nil, stubs)
  )
  local names = { "probe RexExecOptions 2", "probe RexExecOptions 3" }
  local second = unit("RexExecOptions", 2, { "cwd", "stdin", "detach" })
  same(
    "RexExecOptions: couldn't check its fields, because its probe 3 didn't run",
    compare(output(NAMES, names, EXEC, second, MATCH))
  )
  -- One part in another's place.
  same(
    "RexExecOptions: couldn't check its fields, because its probe 2 ran 2 times and its probe 3 didn't run",
    compare(output(NAMES, names, EXEC, second, second, MATCH))
  )
  same(
    "RexExecOptions: couldn't check its fields, because its probe 2 wasn't planned",
    compare(output(NAMES, EXEC, second, MATCH))
  )
end)

T.test("a Rex that answered nothing isn't a match", function()
  local message = "Rex didn't answer the probe, so nothing was compared"
  same(message, compare(""))
  same(message, compare(output(NAMES)))
  same(message, compare(output(EXEC)))
end)

T.test("each way Rex says that it doesn't know a field is read", function()
  local probe = Check.parse_probe(output({
    "unit RexPluginSpec 1",
    'warning p.lua:1: rex.plugin: unknown member "a1", which this version of Rex does not know, so plugin "p1" is kept',
    'warning p.lua:1: rex.plugin: member "env" must be a table of strings, got thread, so this entry is ignored',
    "unit RexUIPickItem 1",
    'warning p.lua:1: rex.ui.pick: item field "b2" is not supported by this version of Rex and was ignored',
    "unit RexBindingFilter 1",
    'error p.lua:1: rex.bindings: unknown field "c3"',
    "unit RexMatch 1",
    'warning p.lua:1: setting: resume.trust.p1: command: element 2: unknown matcher "d4" (the rule may be written)',
    "unit RexMatchOptions 1",
    'warning p.lua:1: setting: resume.trust.p1: command: element 2: rex.match.uuid has unknown member "e5" (the rule)',
  }))
  T.assert_true(probe.rejected.RexPluginSpec.a1, "rex.plugin")
  T.assert_true(not probe.rejected.RexPluginSpec.p1, "the plugin's name isn't a field")
  T.assert_true(probe.takes.RexPluginSpec.env == "a table of strings", "what env takes")
  T.assert_true(probe.rejected.RexUIPickItem.b2, "rex.ui.pick items")
  T.assert_true(probe.rejected.RexBindingFilter.c3, "rex.bindings")
  T.assert_true(probe.rejected.RexMatch.d4, "a matcher")
  T.assert_true(probe.rejected.RexMatchOptions.e5, "a matcher's options")
end)

T.test("inherited fields are found, and a class that inherits from itself is an error", function()
  local classes = Check.parse_stubs(STUBS)
  T.assert_true(Check.fields_of(classes, "RexExecOptions").cwd ~= nil, "an inherited field")
  T.assert_true(Check.fields_of(classes, "RexCommon").stdin == nil, "not the other way around")
  for what, stubs in pairs({
    RexCommon = STUBS:gsub("%-%-%-@class RexCommon", "%0: RexCommon"),
    RexExecOptions = STUBS:gsub("%-%-%-@class RexCommon", "%0: RexExecOptions"),
  }) do
    local cyclic = Check.parse_stubs(stubs)
    local ok, err = pcall(Check.fields_of, cyclic, "RexExecOptions")
    T.assert_true(not ok, what .. ": the walk ended without an error")
    same("the class RexExecOptions inherits from itself, through " .. what, tostring(err))
    ok, err = pcall(Check.words, "", cyclic)
    T.assert_true(not ok and tostring(err):find("inherits from itself", 1, true) ~= nil, "words: " .. tostring(err))
  end
end)

T.test(
  "the words are the binary's names, the stubs' own, the ones it is known to lack, and the one no Rex has",
  function()
    local classes = Check.parse_stubs(STUBS)
    local words, known, found = Check.words("\0cwd\1rex.bind\255cwd x stdin" .. ("z"):rep(25), classes)
    same(
      "cwd rex bind args cancel client detach exec match queue session start stdin under uuid "
        .. "clear_env close_stdin timed_out "
        .. Check.SENTINEL,
      table.concat(words, " ")
    )
    same("14 2", known .. " " .. found)
    words = Check.words("clear_env close_stdin", Check.parse_stubs(""))
    same("clear_env close_stdin timed_out " .. Check.SENTINEL, table.concat(words, " "))
  end
)

--- Runs `tools/rex_api_probe.lua` as a script in a Rex that starts commands with `start`.
---@param start fun(argv: string[]): table?, string?
---@param words? string[] the words it reads
---@return boolean ok
---@return string result what it printed, or the error
local function run_probe(start, words)
  local text = Fs.read_file(root_dir .. "/tools/rex_api_probe.lua")
  T.assert_true(type(text) == "string", "tools/rex_api_probe.lua exists")
  local chunk = assert((loadstring or load)("local rex, os, io, print = ...\n" .. tostring(text)))
  local printed = {}
  local ok, err = pcall(chunk, {
    exec = { start = start },
    after = function()
      return { cancel = function() end }
    end,
  }, {
    getenv = function(name)
      return name == "CLUTCH_WORDS" and "words" or nil
    end,
  }, {
    lines = function()
      return table.concat(words or { "wait", "cancel", Check.SENTINEL }, " "):gmatch("%S+")
    end,
  }, function(line)
    printed[#printed + 1] = line
  end)
  return ok, ok and table.concat(printed, "\n") or tostring(err)
end

T.test("the probe fails when it can't get a handle to look at", function()
  local ok, printed = run_probe(function()
    return { wait = function() end }
  end)
  T.assert_true(ok, printed)
  T.assert_true(printed:find("member RexExecHandle wait function", 1, true) ~= nil, "the handle is probed: " .. printed)
  local failed, err = run_probe(function()
    return nil, "true: no such file or directory"
  end)
  T.assert_true(not failed, "a probe without an exec handle must not pass")
  T.assert_true(err:find("no such file or directory", 1, true) ~= nil, "Rex's reason is kept: " .. err)
end)

T.test("a handle is asked about a method that neither the binary nor the stubs name", function()
  -- Rex's binary has no `close_stdin` as a word of its own, so without the stubs' the handle
  -- was never asked about it.
  local stubs = "---@class RexExecHandle\nlocal RexExecHandle = {}\nfunction RexExecHandle:wait() end\n"
  local ok, printed = run_probe(function()
    return { wait = function() end, close_stdin = function() end }
  end, (Check.words("wait", Check.parse_stubs(stubs))))
  T.assert_true(ok, printed)
  local found = Check.compare(Check.parse_stubs(stubs), Check.parse_probe(printed .. "\nprobe X 1\nunit X 1\n"), {})
  same(
    "RexExecHandle.close_stdin: missing from the stubs",
    table.concat(found, "\n"):match("RexExecHandle[^\n]*") or ""
  )
end)

T.test("the committed stubs are read whole", function()
  local text = Fs.read_file(root_dir .. "/meta/rex_api.lua")
  T.assert_true(type(text) == "string", "meta/rex_api.lua exists")
  ---@cast text string
  local classes = Check.parse_stubs(text)
  T.assert_true(classes.Rex.fields.bind.type == "function", "rex.bind")
  T.assert_true(classes.Rex.fields.plugin.type == "RexPlugin", "rex.plugin")
  T.assert_true(Check.fields_of(classes, "RexUIPickOptions").title ~= nil, "an inherited field")
  T.assert_true(classes.RexExecHandle.fields.close_stdin ~= nil, "a method")
end)

T.finish()
