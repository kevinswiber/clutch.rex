-- after the config load, plugin/*.lua files are checked when a plugin loads.
-- clutch-test: config-load

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.strict").new("strict_read_plugin")
local marks = _G --[[@as table<string, any>]] -- markers set by plugin code that tests load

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
