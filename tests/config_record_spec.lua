-- A config load gives Rex what it did for plugins. Older Rex servers hash files only,
-- and whether a plugin gets its declared actions and keys depends on more (is it installed,
-- built, wanted). So the load has Rex's module searcher read a file named after the SHA-256
-- of what it did (docs/decisions.md 32). This is the loader's side of it, which only happens
-- while Rex loads a config; `Source.publish` itself is tests/source_spec.lua's, and what a
-- server's hash then says is tests/config_hash_spec.lua's.
--
-- clutch-test: config-load (tests/run.sh runs this file with `rex config check`; see AGENTS.md)
--
--   rex config check tests/config_record_spec.lua
--   luajit tests/config_record_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Loader = require("clutch.core.loader")
local Process = require("clutch.core.process")
local Source = require("clutch.core.source")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("config_record")

io.stderr:write("Running clutch.rex config record tests in " .. _VERSION .. "...\n")

T.test("a config load has Rex read a file named after what it did for plugins", function()
  local base = Util.join(T.tmp, "did")
  local dir = Util.join(base, "decl")
  local other = Util.join(base, "other")
  Fs.mkdir_p(dir)
  Fs.mkdir_p(other)
  local opts = T.options(base)
  local spec = {
    dir = dir,
    name = "decl",
    lazy = true,
    actions = { { name = "decl_act", title = "Decl", run = function() end } },
    keys = { { "ctrl+cmd+2", "decl_act" } },
  }
  --- Whether the file for what the load did so far is there.
  local function recorded()
    return Fs.fast_file_exists(Util.join(Loader.did_dir(), Source.digest() .. ".lua"))
  end

  clutch.setup({ spec, { dir = other, name = "other", lazy = true } }, opts)
  T.assert_eq(Loader.did_dir(), Util.join(base, "state", "config-load"))
  if type(rex) ~= "table" then
    -- A standalone Lua has no hash to feed: nothing is written.
    T.assert_eq(recorded(), false)
    T.assert_eq(Source.pending(), true, "what was recorded stays owed")
    return
  end
  local registered = Source.digest()
  T.assert_true(recorded(), "the action and the key of an installed plugin")
  T.assert_eq(Source.pending(), false, "Rex has it")

  -- A load the config asks for after setup() is part of the config load too.
  clutch.load("decl")
  T.assert_true(Source.digest() ~= registered, "loading the plugin is something else")
  T.assert_true(recorded(), "and Rex was given that")
  T.assert_eq(Source.pending(), false)

  -- So is one in a coroutine the config starts.
  local again = Source.digest()
  coroutine.wrap(function()
    clutch.load("other")
  end)()
  T.assert_true(Source.digest() ~= again, "the coroutine loaded the other plugin")
  T.assert_true(recorded(), "and Rex was given that too")
  T.assert_eq(Source.pending(), false)

  -- The same load again: the same file, and no command started for it.
  local real_exec, real_start = Process.exec, Process.start
  local started = 0
  ---@diagnostic disable-next-line: duplicate-set-field -- counts the commands a load starts
  Process.exec = function(...)
    started = started + 1
    return real_exec(...)
  end
  ---@diagnostic disable-next-line: duplicate-set-field
  Process.start = function(...)
    started = started + 1
    return real_start(...)
  end
  local ok, err = pcall(clutch.setup, { spec }, opts)
  local with_record = started
  started = 0
  -- The same load with nothing to record, to see what the rest of a load starts.
  local ok2, err2 = pcall(clutch.setup, { { dir = dir, name = "decl", lazy = true } }, opts)
  local without_record = started
  Process.exec, Process.start = real_exec, real_start
  T.assert_true(ok, tostring(err))
  T.assert_true(ok2, tostring(err2))
  T.assert_eq(with_record, without_record, "giving Rex a record that is there starts no command")

  -- The plugin's directory is gone: nothing is registered, and Rex is given nothing.
  Fs.rm_rf(dir)
  clutch.setup({ spec }, opts)
  T.assert_eq(#Source._did, 0, "nothing was recorded")
  T.assert_eq(recorded(), false, "a load that did nothing for plugins writes no file")
end)

T.finish()
