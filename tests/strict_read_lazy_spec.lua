-- after the config load, a lazy activation checks the module that starts it.
-- clutch-test: config-load

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Host = require("helpers.host")
local Util = require("clutch.core.util")
local T = require("helpers.strict").new("strict_read_lazy")
local marks = _G --[[@as table<string, any>]] -- markers set by plugin code that tests load

T.test("after the config load, a lazy activation checks the module that starts it", function()
  local dir, load, main = T.fixture("lazyfirst", { lazy = true })
  -- An untracked directory link: no Lua file for the load-time check to see, but the module
  -- read through it isn't in the locked commit.
  local outside = Util.join(T.tmp, "lazyfirst", "outside")
  Fs.mkdir_p(outside)
  Fs.write_file(Util.join(outside, "evil.lua"), "_G.__lazyfirst_ran = true\nreturn {}\n")
  Host.dir_link(outside, Util.join(dir, "lua", main, "sub"))
  load()
  local ok, err = T.at_runtime(require, main .. ".sub.evil")
  T.assert_true(not ok, "a module outside the locked commit must not start a lazy activation")
  T.assert_true(tostring(err):find("strict_lockfile", 1, true), tostring(err))
  T.assert_eq(marks.__lazyfirst_ran, nil, "the module must not run")
  T.assert_true(Config.plugins.lazyfirst._.loaded == nil)
end)

T.finish()
