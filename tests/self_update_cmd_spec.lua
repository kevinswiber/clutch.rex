-- Tests for `bin/clutch.lua cmd=self-update`. Split from tests/self_update_pin_spec.lua to keep
-- each file well under Rex's config-load limit.
--
--   rex config check tests/self_update_cmd_spec.lua
--   luajit tests/self_update_cmd_spec.lua
--   lua5.4 tests/self_update_cmd_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fixture = require("helpers.me_fixture")
local Fs = require("clutch.core.fs")
local Job = require("clutch.manage.job")
local Script = require("clutch.script")
local Util = require("clutch.core.util")
local clutch = require("clutch")

local passed, failed = 0, 0

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    error(
      (msg or "Assertion failed") .. "\n  expected: " .. Util.inspect(expected) .. "\n  actual:   " .. Util.inspect(actual),
      2
    )
  end
end

local function assert_true(val, msg)
  if not val then
    error(msg or "Expected truthy value", 2)
  end
end

local function test(name, fn)
  local ok, err = xpcall(fn, function(e)
    return debug.traceback(tostring(e), 2)
  end)
  if ok then
    passed = passed + 1
    io.stderr:write("  PASS  " .. name .. "\n")
  else
    failed = failed + 1
    io.stderr:write("  FAIL  " .. name .. "\n" .. tostring(err) .. "\n")
  end
end

math.randomseed(os.time() + math.floor((os.clock() * 1000000) % 1000000))
local tmp_root = "/tmp/clutch_rex_self_cmd_test_" .. tostring(os.time()) .. "_" .. tostring(math.random(10000, 99999))
Fs.mkdir_p(tmp_root)
local fx = Fixture.new(tmp_root)
local real_me = Config.me

local up = fx.upstream("clutch.rex")
local plug = fx.upstream("plug-a")

io.stderr:write("Running clutch.rex self-update pin tests in " .. _VERSION .. "...\n")

test("cmd=self-update updates only clutch.rex and reloads", function()
  assert_true(Job.COMMANDS["self-update"], "bin/clutch.lua accepts self-update")
  assert_true(Script.USAGE:find("self-update", 1, true))
  local opts = fx.options(Util.join(tmp_root, "script"))
  up.commit("return 2\n", "second")
  local me_dir = fx.clone(up.url, Util.join(opts.root, "clutch.rex"), up.first)
  plug.commit("return 2\n", "plug second")
  local plug_dir = fx.clone(plug.url, Util.join(opts.root, "plug-a"), plug.first)
  Config.me = me_dir

  local cfg = Util.join(opts.config_dir, "init.lua")
  Fs.write_file(
    cfg,
    ("require('clutch').setup({ { url = %q, name = 'plug-a' }, { %q } }, %s)\n"):format(
      plug.url,
      up.url,
      Util.inspect(opts)
    )
  )
  local out = {}
  local reloads = 0
  local function run()
    out = {}
    return Script.main({ cmd = "self-update", config = cfg }, {
      print = function(s)
        out[#out + 1] = s
      end,
      reload = function()
        reloads = reloads + 1
        return { reloaded = true }
      end,
    })
  end

  local code = run()
  local text = table.concat(out, "\n")
  assert_eq(code, 0, text)
  assert_true(text:find("updated    clutch.rex", 1, true), text)
  assert_eq(reloads, 1, "a changed clutch.rex reloads the config")
  assert_eq(fx.head(me_dir), fx.head(up.work))
  assert_eq(fx.head(plug_dir), plug.first, "other plugins are left alone")

  -- Skipped: the reason is printed, nothing reloads, and it isn't a failure.
  Fs.write_file(Util.join(me_dir, "lua", "marker.lua"), "return 'edited'\n")
  code = run()
  text = table.concat(out, "\n")
  assert_eq(code, 0, text)
  assert_true(text:find("skipped    clutch.rex: ", 1, true) and text:find("local changes", 1, true), text)
  assert_eq(reloads, 1)
end)

Config.me = real_me
Fs.rm_rf(tmp_root)

io.stderr:write(string.format("\nResults: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  error("clutch.rex self-update pin test suite failed (" .. tostring(failed) .. " failure(s))", 0)
end
