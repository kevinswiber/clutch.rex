-- security.strict_lockfile: new module reads from an active plugin after config load.
-- See tests/helpers/strict.lua for how the test leaves the config stack.
--
-- clutch-test: config-load

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Util = require("clutch.core.util")
local TestGit = require("helpers.git")
local T = require("helpers.strict").new("strict_read_active")
local marks = _G --[[@as table<string, any>]] -- markers set by plugin code that tests load

io.stderr:write("Running clutch.rex strict_lockfile module read tests in " .. _VERSION .. "...\n")

T.test("after the config load, each new module read from an active plugin is checked", function()
  local dir, load, main = T.fixture("active", { files = { ["lua/active_main/more.lua"] = "return { v = 5 }\n" } })
  local extra = Util.join(dir, "lua", main, "extra.lua")

  load()
  local vok, v
  local calls = T.git_calls(function()
    vok, v = T.at_runtime(function()
      return require(main .. ".extra").v
    end)
  end)
  T.assert_true(vok, tostring(v))
  T.assert_eq(v, 1)
  -- The locked commit's tree once per plugin, then one git call per new module read.
  T.assert_eq(table.concat(calls, " "), "ls-tree cat-file", Util.inspect(calls))
  calls = T.git_calls(function()
    vok, v = T.at_runtime(function()
      return require(main .. ".more").v
    end)
  end)
  T.assert_true(vok, tostring(v))
  T.assert_eq(v, 5)
  T.assert_eq(table.concat(calls, " "), "cat-file", Util.inspect(calls))

  -- A tracked module edited after the plugin loaded.
  load()
  Fs.write_file(extra, "_G.__active_extra_ran = true\nreturn { v = 2 }\n")
  local ok, err = T.at_runtime(require, main .. ".extra")
  T.assert_true(not ok, "an edited module must not load")
  T.assert_true(tostring(err):find("strict_lockfile", 1, true), tostring(err))
  T.assert_eq(marks.__active_extra_ran, nil, "the edited module must not run")
  T.assert_true(Config.plugins.active._.error ~= nil, "the plugin records the error")
  TestGit.run(dir, { "checkout", "-q", "--", "." })

  -- An edited module whose index entry says to assume it unchanged.
  load()
  TestGit.run(dir, { "update-index", "--assume-unchanged", "lua/" .. main .. "/extra.lua" })
  Fs.write_file(extra, "_G.__active_extra_ran = true\nreturn { v = 4 }\n")
  ok = T.at_runtime(require, main .. ".extra")
  T.assert_true(not ok, "an assume-unchanged module that was edited must not load")
  T.assert_eq(marks.__active_extra_ran, nil)
  TestGit.run(dir, { "update-index", "--no-assume-unchanged", "lua/" .. main .. "/extra.lua" })
  TestGit.run(dir, { "checkout", "-q", "--", "." })

  -- A module that isn't in the locked commit.
  load()
  Fs.write_file(Util.join(dir, "lua", main, "planted.lua"), "_G.__planted_ran = true\nreturn {}\n")
  ok = T.at_runtime(require, main .. ".planted")
  T.assert_true(not ok, "an untracked module must not load")
  T.assert_eq(marks.__planted_ran, nil)
  os.remove(Util.join(dir, "lua", main, "planted.lua"))
end)

T.finish()
