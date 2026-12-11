-- security.strict_lockfile after the config load: the modules a lazy activation reads, and
-- plugin/*.lua files, are rechecked. Split from tests/strict_read_spec.lua to keep each file well
-- under Rex's config-load limit. (tests/helpers/strict.lua explains how these suites tell the
-- config load from later.)
--
-- clutch-test: config-load (tests/run.sh runs this file with `rex config check`; see AGENTS.md)
--
--   rex config check tests/strict_read_lazy_spec.lua
--   luajit tests/strict_read_lazy_spec.lua
--   lua5.4 tests/strict_read_lazy_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.strict").new("strict_read_lazy")
local marks = _G --[[@as table<string, any>]] -- markers set by plugin code that tests load

io.stderr:write("Running clutch.rex strict_lockfile module read tests in " .. _VERSION .. "...\n")

-- Module reads during the config load --------------------------------------------------------

-- Module reads after the config load ---------------------------------------------------------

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
  T.assert_eq(marks.__lazyfirst_ran, nil, "the module must not run")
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
  T.assert_eq(marks.__nested_extra_ran, nil, "the edited module must not run")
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
  T.assert_eq(marks.__plugdir_evil, nil, "an edited plugin/*.lua file must not be sourced")
  T.assert_true(
    tostring(Config.plugins.plugdir._.error):find("strict_lockfile", 1, true),
    tostring(Config.plugins.plugdir._.error)
  )
  _G.__plugdir_auto = nil
end)

T.finish()
