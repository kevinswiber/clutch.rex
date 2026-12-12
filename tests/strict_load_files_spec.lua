-- security.strict_lockfile: untracked and ignored Lua files.
-- (tests/helpers/strict.lua explains how these suites tell the config load from later.)
--
-- clutch-test: config-load (tests/run.sh runs this file with `rex config check`; see AGENTS.md)
--
--   rex config check tests/strict_load_files_spec.lua
--   luajit tests/strict_load_files_spec.lua
--   lua5.4 tests/strict_load_files_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Util = require("clutch.core.util")
local T = require("helpers.strict").new("strict_load_files")
local marks = _G --[[@as table<string, any>]] -- markers set by plugin code that tests load

io.stderr:write("Running clutch.rex strict_lockfile load tests in " .. _VERSION .. "...\n")

T.test("strict_lockfile refuses a plugin with an untracked or ignored Lua file when it loads", function()
  local dir, load = T.fixture("planted", { files = { ["plugin/ok.lua"] = "_G.__planted_ok = true\n" } })
  load()
  T.assert_true(Config.plugins.planted._.loaded ~= nil, "clean plugin loads")
  T.assert_eq(_G.__planted_ok, true)

  -- An untracked plugin/*.lua file, which loading the plugin would source.
  local evil = Util.join(dir, "plugin", "evil.lua")
  Fs.write_file(evil, "_G.__planted_evil = true\n")
  load()
  T.assert_true(Config.plugins.planted._.loaded == nil, "a plugin with an untracked Lua file must not load")
  T.assert_true(
    tostring(Config.plugins.planted._.error):find("strict_lockfile", 1, true),
    tostring(Config.plugins.planted._.error)
  )
  T.assert_eq(marks.__planted_evil, nil, "the planted file must not run")
  os.remove(evil)

  -- An ignored module, which require() could still reach through the repo root.
  Fs.mkdir_p(Util.join(dir, ".git", "info"))
  Fs.write_file(Util.join(dir, ".git", "info", "exclude"), "cache/\n")
  Fs.mkdir_p(Util.join(dir, "cache"))
  Fs.write_file(Util.join(dir, "cache", "x.lua"), "return {}\n")
  load()
  T.assert_true(Config.plugins.planted._.loaded == nil, "a plugin with an ignored Lua file must not load")
  Fs.rm_rf(Util.join(dir, "cache"))

  -- Untracked files that aren't Lua don't count.
  Fs.write_file(Util.join(dir, "notes.txt"), "x\n")
  load()
  T.assert_true(Config.plugins.planted._.loaded ~= nil, "non-Lua untracked files are allowed")
  _G.__planted_ok = nil
end)

T.finish()
