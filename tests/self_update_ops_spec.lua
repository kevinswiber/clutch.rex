-- clutch.rex updating itself: check, update, the lockfile, status, and clean include clutch.rex.
-- Restore and verify are in tests/self_update_restore_spec.lua. Split from
-- tests/self_update_spec.lua to keep each file well under Rex's config-load limit.
--
--   rex config check tests/self_update_ops_spec.lua
--   luajit tests/self_update_ops_spec.lua
--   lua5.4 tests/self_update_ops_spec.lua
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
local tmp_root = "/tmp/clutch_rex_self_ops_test_" .. tostring(os.time()) .. "_" .. tostring(math.random(10000, 99999))
Fs.mkdir_p(tmp_root)
local fx = Fixture.new(tmp_root)
local real_me = Config.me

-- The fake clutch.rex upstream; its repo name makes `{ url }` a spec for clutch.rex itself.
local up = fx.upstream("clutch.rex")
local plug = fx.upstream("plug-a")

io.stderr:write("Running clutch.rex self-update tests in " .. _VERSION .. "...\n")

test("check, update, lockfile, status, and clean include clutch.rex", function()
  local opts = fx.options(Util.join(tmp_root, "life"))
  local me_dir = fx.clone(up.url, Util.join(opts.root, "clutch.rex"))
  Config.me = me_dir
  clutch.setup({ { url = plug.url, name = "plug-a" }, { up.url } }, opts)

  local inst = clutch.install()
  assert_eq(table.concat(names(inst.installed), ","), "plug-a", "install never touches clutch.rex")
  local lock = fx.read_lock(opts)
  assert_eq(lock["clutch.rex"].commit, up.first, "the lockfile records clutch.rex")
  assert_eq(lock["clutch.rex"].url, up.url)

  local up_second = up.commit("return 2\n", "second")
  plug.commit("return 2\n", "plug second")

  local chk = clutch.check()
  assert_eq(table.concat(names(chk.updates), ","), "plug-a,clutch.rex", Util.inspect(chk))
  assert_eq(fx.head(me_dir), up.first, "check changes nothing")

  local upd = clutch.update()
  assert_eq(#upd.failed, 0, Util.inspect(upd.failed))
  assert_eq(table.concat(names(upd.updated), ","), "plug-a,clutch.rex", "clutch.rex updates last")
  assert_eq(fx.head(me_dir), up_second)
  assert_eq(fx.read_lock(opts)["clutch.rex"].commit, up_second)

  -- Status and clean.
  local st = clutch.status()
  local me_st = st.plugins[#st.plugins]
  assert_true(me_st.me and me_st.managed and me_st.loaded, Util.inspect(me_st))
  assert_eq(me_st.full_commit, up_second)
  assert_true(me_st.needs_build == nil and me_st.build == nil, "clutch.rex has no build to track")
  local builds = Util.json_decode(Fs.read_file(Util.join(opts.state_dir, "builds.json")) or "{}") or {}
  assert_true(builds["plug-a"] and builds["clutch.rex"] == nil, "build records cover plugins, not clutch.rex")
  assert_true(not contains(clutch.clean({ dry_run = true }).removed, "clutch.rex"))
end)

Config.me = real_me
Fs.rm_rf(tmp_root)

io.stderr:write(string.format("\nResults: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  error("clutch.rex self-update test suite failed (" .. tostring(failed) .. " failure(s))", 0)
end
