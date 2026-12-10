-- security.strict_lockfile: the recheck of each module a plugin reads after it
-- loaded, during the config load and after it.
-- (tests/helpers/strict.lua explains how these suites tell the config load from later.)
--
--   rex config check tests/strict_read_spec.lua
--   luajit tests/strict_read_spec.lua
--   lua5.4 tests/strict_read_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local TestGit = require("helpers.git")
local clutch = require("clutch")
local T = require("helpers.strict").new("strict_read")

io.stderr:write("Running clutch.rex strict_lockfile module read tests in " .. _VERSION .. "...\n")

-- Module reads during the config load --------------------------------------------------------

T.test("during the config load, a module read compares HEAD and starts no git process", function()
  local dir, load, main = T.fixture("cfgload")
  load()
  T.assert_true(Config.plugins.cfgload._.loaded ~= nil)
  local calls = T.git_calls(function()
    T.assert_eq(require(main .. ".extra").v, 1)
  end)
  T.assert_eq(#calls, 0, "git calls for a read inside the config chunk: " .. Util.inspect(calls))

  -- HEAD moved after the plugin loaded: refused without a git process.
  load()
  Fs.write_file(Util.join(dir, "lua", main, "extra.lua"), "_G.__cfgload_ran = true\nreturn { v = 3 }\n")
  TestGit.run(dir, { "commit", "-q", "-am", "drift" })
  local ok, err = pcall(require, main .. ".extra")
  T.assert_true(not ok, "a module from a moved HEAD must not load")
  T.assert_true(tostring(err):find("strict_lockfile", 1, true), tostring(err))
  T.assert_eq(_G.__cfgload_ran, nil)
end)

-- Module reads after the config load ---------------------------------------------------------

T.test("after the config load, each new module read from an active plugin is checked", function()
  local dir, load, main = T.fixture("active")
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
  T.assert_eq(#calls, 1, "one git call per new module read: " .. Util.inspect(calls))

  -- A tracked module edited after the plugin loaded.
  load()
  Fs.write_file(extra, "_G.__active_extra_ran = true\nreturn { v = 2 }\n")
  local ok, err = T.at_runtime(require, main .. ".extra")
  T.assert_true(not ok, "an edited module must not load")
  T.assert_true(tostring(err):find("strict_lockfile", 1, true), tostring(err))
  T.assert_eq(_G.__active_extra_ran, nil, "the edited module must not run")
  T.assert_true(Config.plugins.active._.error ~= nil, "the plugin records the error")
  TestGit.run(dir, { "checkout", "-q", "--", "." })

  -- An edited module whose index entry says to assume it unchanged.
  load()
  TestGit.run(dir, { "update-index", "--assume-unchanged", "lua/" .. main .. "/extra.lua" })
  Fs.write_file(extra, "_G.__active_extra_ran = true\nreturn { v = 4 }\n")
  ok = T.at_runtime(require, main .. ".extra")
  T.assert_true(not ok, "an assume-unchanged module that was edited must not load")
  T.assert_eq(_G.__active_extra_ran, nil)
  TestGit.run(dir, { "update-index", "--no-assume-unchanged", "lua/" .. main .. "/extra.lua" })
  TestGit.run(dir, { "checkout", "-q", "--", "." })

  -- A module that isn't in the locked commit.
  load()
  Fs.write_file(Util.join(dir, "lua", main, "planted.lua"), "_G.__planted_ran = true\nreturn {}\n")
  ok = T.at_runtime(require, main .. ".planted")
  T.assert_true(not ok, "an untracked module must not load")
  T.assert_eq(_G.__planted_ran, nil)
  os.remove(Util.join(dir, "lua", main, "planted.lua"))
end)

T.test("after the config load, a lazy activation checks the module that starts it", function()
  local dir, load, main = T.fixture("lazyfirst", { lazy = true })
  -- An untracked directory link: no Lua file for the load-time check to see, but the module
  -- read through it isn't in the locked commit.
  local outside = Util.join(T.tmp, "lazyfirst", "outside")
  Fs.mkdir_p(outside)
  Fs.write_file(Util.join(outside, "evil.lua"), "_G.__lazyfirst_ran = true\nreturn {}\n")
  local r = Process.exec({ "ln", "-s", outside, Util.join(dir, "lua", main, "sub") }, { timeout = 5 })
  T.assert_true(r and r.ok, "ln -s")
  load()
  local ok, err = T.at_runtime(require, main .. ".sub.evil")
  T.assert_true(not ok, "a module outside the locked commit must not start a lazy activation")
  T.assert_true(tostring(err):find("strict_lockfile", 1, true), tostring(err))
  T.assert_eq(_G.__lazyfirst_ran, nil, "the module must not run")
  T.assert_true(Config.plugins.lazyfirst._.loaded == nil)
end)

T.test("after the config load, modules read while a lazy activation runs are checked", function()
  local dir, load, main = T.fixture("nested", {
    lazy = true,
    init = "if _G.__nested_between then _G.__nested_between() end\n"
      .. "local extra = require('nested_main.extra')\n"
      .. "return { setup = function() end, extra = extra }\n",
  })
  local extra = Util.join(dir, "lua", "nested_main", "extra.lua")
  load()
  _G.__nested_between = function()
    Fs.write_file(extra, "_G.__nested_extra_ran = true\nreturn { v = 2 }\n")
  end
  local ok, err = T.at_runtime(require, main)
  _G.__nested_between = nil
  T.assert_true(not ok, "a module edited during the activation must not load")
  T.assert_true(tostring(err):find("strict_lockfile", 1, true), tostring(err))
  T.assert_eq(_G.__nested_extra_ran, nil, "the edited module must not run")
end)

T.test("after the config load, plugin/*.lua files are checked when a plugin loads", function()
  local helper_dir = Util.join(T.tmp, "plugdir-helper")
  Fs.mkdir_p(helper_dir)
  local target
  local dir, load = T.fixture("plugdir", {
    lazy = true,
    files = { ["plugin/auto.lua"] = "_G.__plugdir_auto = (_G.__plugdir_auto or 0) + 1\n" },
    extra_specs = {
      {
        dir = helper_dir,
        name = "plugdir-helper",
        lazy = true,
        config = function()
          if target then
            Fs.write_file(target, "_G.__plugdir_evil = true\n")
          end
        end,
      },
    },
  })
  -- Unchanged, the file is sourced.
  load()
  local ok, err = T.at_runtime(clutch.load, "plugdir")
  T.assert_true(ok, tostring(err))
  T.assert_eq(_G.__plugdir_auto, 1, "a clean plugin/*.lua file is sourced")
  T.assert_true(Config.plugins.plugdir._.error == nil, tostring(Config.plugins.plugdir._.error))

  load()
  Config.plugins.plugdir.dependencies = { "plugdir-helper" }
  -- The dependency loads after the plugin's own check and edits its plugin/ file.
  target = Util.join(dir, "plugin", "auto.lua")
  ok, err = T.at_runtime(clutch.load, "plugdir")
  T.assert_true(ok, tostring(err))
  T.assert_eq(_G.__plugdir_evil, nil, "an edited plugin/*.lua file must not be sourced")
  T.assert_true(tostring(Config.plugins.plugdir._.error):find("strict_lockfile", 1, true), tostring(Config.plugins.plugdir._.error))
  _G.__plugdir_auto = nil
end)

T.finish()
