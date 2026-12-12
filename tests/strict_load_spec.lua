-- security.strict_lockfile: loading a lazy plugin through require().
-- (tests/helpers/strict.lua explains how these suites tell the config load from later.)
--
-- clutch-test: config-load (tests/run.sh runs this file with `rex config check`; see AGENTS.md)
--
--   rex config check tests/strict_load_spec.lua
--   luajit tests/strict_load_spec.lua
--   lua5.4 tests/strict_load_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Util = require("clutch.core.util")
local TestGit = require("helpers.git")
local T = require("helpers.strict").new("strict_load")
local marks = _G --[[@as table<string, any>]] -- markers set by plugin code that tests load

io.stderr:write("Running clutch.rex strict_lockfile load tests in " .. _VERSION .. "...\n")

T.test("strict_lockfile refuses a drifted lazy plugin loaded through require()", function()
  local dir, load, main = T.fixture("drift", { lazy = true })
  Fs.write_file(Util.join(dir, "lua", main, "init.lua"), "_G.__drift_ran = true\nreturn {}\n")
  load()
  local ok, err = pcall(require, main)
  T.assert_true(not ok, "require() must fail for a dirty checkout")
  T.assert_true(tostring(err):find("strict_lockfile", 1, true), tostring(err))
  T.assert_eq(marks.__drift_ran, nil, "the module must not run")
  T.assert_true(Config.plugins.drift._.loaded == nil)
  T.assert_true(Config.plugins.drift._.error ~= nil)

  -- A clean checkout still lazy-loads through require(), during the config load and after it.
  TestGit.run(dir, { "checkout", "-q", "--", "." })
  load()
  T.assert_true(type(require(main).setup) == "function")
  T.assert_true(Config.plugins.drift._.loaded ~= nil)
  load()
  local rok, mod = T.at_runtime(require, main)
  T.assert_true(rok, tostring(mod))
  local vok, v = T.at_runtime(function()
    return require(main .. ".extra").v
  end)
  T.assert_true(vok, tostring(v))
  T.assert_eq(v, 1)
end)

T.finish()
