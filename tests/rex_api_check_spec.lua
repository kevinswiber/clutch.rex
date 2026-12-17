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

---@class RexTimer
local RexTimer = {}
function RexTimer:cancel() end

---@class Rex
---@field exec RexExec
---@field session RexSession
---@field args? table Script only.
rex = {}
function rex.bind(key, action) end
]]

-- What a Rex that matches STUBS answers.
local NAMES = {
  "name rex.bind function",
  "name rex.exec table",
  "name rex.exec.start function",
  "name rex.session table",
  "open rex.session",
  "handle RexTimer",
  "member RexTimer cancel function",
  "probe RexExecOptions 1",
}
local WORDS = { "cwd", "stdin", "detach", "zebra", Check.SENTINEL }

--- What `rex config check` prints when Rex doesn't know the option `field`.
---@param field string
---@return string
local function unknown(field)
  return 'warning p.lua:1: rex.exec: option "' .. field .. '" is not supported by this version of Rex and was ignored'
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

---@param probe string
---@param words? string[]
---@return string
local function compare(probe, words)
  return table.concat(Check.compare(Check.parse_stubs(STUBS), Check.parse_probe(probe), words or WORDS), "\n")
end

---@param want string
---@param got string
local function same(want, got)
  T.assert_true(want == got, "want:\n" .. want .. "\ngot:\n" .. got)
end

local FIELDS = { "unit RexExecOptions 1", unknown("zebra"), unknown(Check.SENTINEL) }

T.test("stubs that match what Rex answers have no differences", function()
  same("", compare(output(NAMES, FIELDS)))
end)

T.test("a function the stubs don't have is reported, and so is one Rex doesn't have", function()
  local names = { "name rex.plugin table", "name rex.plugin.restart function" }
  same(
    "rex.plugin: missing from the stubs (a table)\nrex.plugin.restart: missing from the stubs (a function)",
    compare(output(names, NAMES, FIELDS))
  )
  local without = { "name rex.exec table", "name rex.session table", "open rex.session" }
  same("rex.bind: this Rex doesn't have it\nrex.exec.start: this Rex doesn't have it", compare(output(without, FIELDS)))
end)

T.test("a method of a handle is compared in both directions", function()
  local names = { "name rex.bind function", "name rex.exec table", "name rex.exec.start function" }
  local other = { "name rex.session table", "handle RexTimer", "member RexTimer pause function" }
  same(
    "RexTimer.pause: missing from the stubs\nRexTimer.cancel: this Rex doesn't have it",
    compare(output(names, other, FIELDS))
  )
end)

T.test("a field Rex takes and the stubs don't have is reported with what it takes", function()
  local takes = "warning p.lua:1: rex.exec: stdout must be true, false or a function, got thread"
  local words = { "cwd", "stdin", "stdout", "quiet", Check.SENTINEL }
  same(
    "RexExecOptions.quiet: missing from the stubs\n"
      .. "RexExecOptions.stdout: missing from the stubs (must be true, false or a function)",
    compare(output(NAMES, { "unit RexExecOptions 1", takes, unknown(Check.SENTINEL) }), words)
  )
end)

T.test("a field Rex doesn't take is reported, also an inherited one, but not one of type nil", function()
  same(
    "RexExecOptions.cwd: this Rex doesn't take it",
    compare(
      output(NAMES, FIELDS, { "unit RexExecOptions 2", unknown("cwd"), unknown("detach"), unknown(Check.SENTINEL) })
    )
  )
end)

T.test("a field the stubs say is nil is reported when Rex takes it", function()
  local stubs = STUBS:gsub("stdin%? string", "stdin? nil It isn't taken.")
  local takes = "warning p.lua:1: rex.exec: stdin must be a string or true, got thread"
  local probe = Check.parse_probe(output(NAMES, FIELDS, { takes }))
  -- `detach` is nil too and Rex doesn't report it, but only to say which function takes it.
  same(
    "RexExecOptions.stdin: nil in the stubs, but this Rex takes it (must be a string or true)",
    table.concat(Check.compare(Check.parse_stubs(stubs), probe, WORDS), "\n")
  )
end)

T.test("a probe that doesn't report the field no Rex has is no answer", function()
  local message = "RexExecOptions: couldn't check its fields, because Rex didn't report one that doesn't exist"
  same(message, compare(output(NAMES, { "unit RexExecOptions 1", "Error: context deadline exceeded" })))
  -- One part of several is enough, whichever it is.
  same(message, compare(output(NAMES, { "unit RexExecOptions 1" }, FIELDS)))
  same(message, compare(output(NAMES, FIELDS, { "unit RexExecOptions 2", unknown("cwd") })))
end)

T.test("a Rex that answered nothing isn't a match", function()
  local message = "Rex didn't answer the probe, so nothing was compared"
  same(message, compare(""))
  same(message, compare(output(NAMES)))
  same(message, compare(output(FIELDS)))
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

T.test("the words are the binary's names, then the stubs' own, then the one no Rex has", function()
  local classes = Check.parse_stubs(STUBS)
  local words, known, found = Check.words("\0cwd\1rex.bind\255cwd x stdin" .. ("z"):rep(25), classes)
  same("cwd rex bind args cancel detach exec session start stdin " .. Check.SENTINEL, table.concat(words, " "))
  same("9 2", known .. " " .. found)
end)

--- Runs `tools/rex_api_probe.lua` as a script in a Rex that starts commands with `start`.
---@param start fun(argv: string[]): table?, string?
---@return boolean ok
---@return string result what it printed, or the error
local function run_probe(start)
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
      return ("wait cancel " .. Check.SENTINEL):gmatch("%S+")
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
