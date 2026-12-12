-- after the config load, modules read while a lazy activation runs are checked.
-- clutch-test: config-load

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Util = require("clutch.core.util")
local T = require("helpers.strict").new("strict_read_nested")
local marks = _G --[[@as table<string, any>]] -- markers set by plugin code that tests load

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

T.finish()
