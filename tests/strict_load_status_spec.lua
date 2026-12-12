-- security.strict_lockfile: a failed working tree check.
-- (tests/helpers/strict.lua explains how these suites tell the config load from later.)
--
-- clutch-test: config-load (tests/run.sh runs this file with `rex config check`; see AGENTS.md)
--
--   rex config check tests/strict_load_status_spec.lua
--   luajit tests/strict_load_status_spec.lua
--   lua5.4 tests/strict_load_status_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.strict").new("strict_load_status")

io.stderr:write("Running clutch.rex strict_lockfile load tests in " .. _VERSION .. "...\n")

T.test("strict_lockfile treats a failed git status as unknown, not clean", function()
  local dir, load = T.fixture("nostatus", { lazy = true })
  Fs.write_file(Util.join(dir, ".git", "index"), "not an index")
  load()
  local ok, err = pcall(require, "nostatus_main")
  T.assert_true(not ok, "require() must fail when the working tree can't be checked")
  T.assert_true(tostring(err):find("strict_lockfile", 1, true), tostring(err))
  T.assert_true(Config.plugins.nostatus._.loaded == nil)
  clutch.load("nostatus")
  T.assert_true(Config.plugins.nostatus._.loaded == nil, "clutch.load refuses it too")
end)

T.finish()
