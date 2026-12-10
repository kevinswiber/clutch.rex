-- Tests for pinning clutch.rex: pin, tag, and version. A commit pin is in
-- tests/self_update_commit_spec.lua and `cmd=self-update` in tests/self_update_cmd_spec.lua; the
-- rest of the self-update tests are in tests/self_update_spec.lua and
-- tests/self_update_swap_spec.lua (which covers verify_signature).
--
--   tests/run.sh rex tests/self_update_pin_spec.lua
--   luajit tests/self_update_pin_spec.lua
--   lua5.4 tests/self_update_pin_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fixture = require("helpers.me_fixture")
local Fs = require("clutch.core.fs")
local TestGit = require("helpers.git")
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

local function contains(list, value)
  for _, v in ipairs(list or {}) do
    if v == value then
      return true
    end
  end
  return false
end

math.randomseed(os.time() + math.floor((os.clock() * 1000000) % 1000000))
local tmp_root = "/tmp/clutch_rex_self_pin_test_" .. tostring(os.time()) .. "_" .. tostring(math.random(10000, 99999))
Fs.mkdir_p(tmp_root)
local fx = Fixture.new(tmp_root)
local real_me = Config.me

local up = fx.upstream("clutch.rex")

io.stderr:write("Running clutch.rex self-update pin tests in " .. _VERSION .. "...\n")

test("pin, tag, and version apply to clutch.rex", function()
  local opts = fx.options(Util.join(tmp_root, "pins"))
  TestGit.run(up.work, { "tag", "v0.1.0" })
  local v02 = up.commit("return 'v0.2.0'\n", "v0.2.0", "v0.2.0")
  local me_dir = fx.clone(up.url, Util.join(opts.root, "clutch.rex"), v02)
  up.commit("return 'newest'\n", "newest")
  Config.me = me_dir

  local function update_with(spec)
    clutch.setup({ spec }, opts)
    return clutch.update()
  end

  local upd = update_with({ up.url, pin = true })
  assert_true(contains(upd.pinned, "clutch.rex"), Util.inspect(upd))
  assert_true(contains(clutch.check().pinned, "clutch.rex"))
  assert_eq(fx.head(me_dir), v02)

  upd = update_with({ up.url, tag = "v0.1.0" })
  assert_eq(#upd.failed, 0, Util.inspect(upd.failed))
  assert_eq(fx.head(me_dir), up.first)

  update_with({ up.url, version = "^0.2" })
  assert_eq(fx.head(me_dir), v02)
end)

Config.me = real_me
Fs.rm_rf(tmp_root)

io.stderr:write(string.format("\nResults: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  error("clutch.rex self-update pin test suite failed (" .. tostring(failed) .. " failure(s))", 0)
end
