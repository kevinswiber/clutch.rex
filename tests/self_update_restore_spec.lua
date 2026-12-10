-- clutch.rex updating itself: restore and verify include clutch.rex, and restore rolls it back
-- to the locked commit after the plugins. Split from tests/self_update_spec.lua to keep each file
-- well under Rex's config-load limit.
--
--   tests/run.sh rex tests/self_update_restore_spec.lua
--   luajit tests/self_update_restore_spec.lua
--   lua5.4 tests/self_update_restore_spec.lua
--
-- A fake clutch.rex checkout stands in for the real one by pointing `Config.me` at it (see
-- tests/helpers/me_fixture.lua); the real working tree is never touched.

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fixture = require("helpers.me_fixture")
local Fs = require("clutch.core.fs")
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

local function names(list)
  local out = {}
  for _, item in ipairs(list or {}) do
    out[#out + 1] = type(item) == "table" and item.name or item
  end
  return out
end

math.randomseed(os.time() + math.floor((os.clock() * 1000000) % 1000000))
local tmp_root = "/tmp/clutch_rex_self_restore_test_" .. tostring(os.time()) .. "_" .. tostring(math.random(10000, 99999))
Fs.mkdir_p(tmp_root)
local fx = Fixture.new(tmp_root)
local real_me = Config.me

-- The fake clutch.rex upstream; its repo name makes `{ url }` a spec for clutch.rex itself.
local up = fx.upstream("clutch.rex")
local plug = fx.upstream("plug-a")

io.stderr:write("Running clutch.rex self-update tests in " .. _VERSION .. "...\n")

test("restore and verify include clutch.rex, and restore rolls it back last", function()
  local opts = fx.options(Util.join(tmp_root, "life"))
  local me_dir = fx.clone(up.url, Util.join(opts.root, "clutch.rex"))
  Config.me = me_dir
  clutch.setup({ { url = plug.url, name = "plug-a" }, { up.url } }, opts)

  local inst = clutch.install()
  assert_eq(#inst.failed, 0, Util.inspect(inst.failed))
  local saved_lock = Fs.read_file(opts.lockfile)

  local up_second = up.commit("return 2\n", "second")
  plug.commit("return 2\n", "plug second")
  local upd = clutch.update()
  assert_eq(#upd.failed, 0, Util.inspect(upd.failed))
  assert_eq(fx.head(me_dir), up_second)

  -- Restore rolls clutch.rex back to the locked commit, last.
  Fs.write_file(opts.lockfile, saved_lock)
  local rest = clutch.restore()
  assert_eq(#rest.failed, 0, Util.inspect(rest.failed))
  assert_eq(table.concat(names(rest.restored), ","), "plug-a,clutch.rex")
  assert_eq(fx.head(me_dir), up.first)

  local ver = clutch.verify()
  assert_true(ver.ok, Util.inspect(ver.issues))
  assert_true(contains(names(ver.verified), "clutch.rex"))

  assert_true(#(clutch.log({ plugins = "clutch.rex" })["clutch.rex"] or {}) >= 1)
end)

Config.me = real_me
Fs.rm_rf(tmp_root)

io.stderr:write(string.format("\nResults: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  error("clutch.rex self-update test suite failed (" .. tostring(failed) .. " failure(s))", 0)
end
