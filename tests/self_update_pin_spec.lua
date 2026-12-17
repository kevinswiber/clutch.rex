-- Tests for pinning clutch.rex and for `bin/clutch.lua cmd=self-update`. The rest of the
-- self-update tests are in tests/self_update_spec.lua and tests/self_update_swap_spec.lua
-- (which covers verify_signature).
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
local Job = require("clutch.manage.job")
local Script = require("clutch.script")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")

local passed, failed = 0, 0

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    error(
      (msg or "Assertion failed")
        .. "\n  expected: "
        .. Util.inspect(expected)
        .. "\n  actual:   "
        .. Util.inspect(actual),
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
local tmp_root = require("helpers.tmp").root("self_pin")
Fs.mkdir_p(tmp_root)
local fx = Fixture.new(tmp_root)
local real_me = Config.me

local up = fx.upstream("clutch.rex")
local plug = fx.upstream("plug-a")

io.stderr:write("Running clutch.rex self-update pin tests in " .. _VERSION .. "...\n")

test("pin, tag, version, and commit apply to clutch.rex, and dropping them tracks the default branch", function()
  local opts = fx.options(Util.join(tmp_root, "pins"))
  TestGit.run(up.work, { "tag", "v0.1.0" })
  local v02 = up.commit("return 'v0.2.0'\n", "v0.2.0", "v0.2.0")
  local me_dir = fx.clone(up.url, Util.join(opts.root, "clutch.rex"), v02)
  local newest = up.commit("return 'newest'\n", "newest")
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

  upd = update_with({ up.url, commit = up.first:sub(1, 10) })
  assert_eq(#upd.failed, 0, Util.inspect(upd.failed))
  assert_eq(fx.head(me_dir), up.first)

  update_with({ up.url })
  assert_eq(fx.head(me_dir), newest, "back to tracking the default branch")

  -- The staging clone sees the live checkout's branches as origin/*.
  -- Its private release fetch must still prune a conflicting old branch.
  TestGit.run(me_dir, { "branch", "topic" })
  TestGit.run(up.work, { "branch", "topic/new" })
  local v03 = up.commit("return 'v0.3.0'\n", "v0.3.0", "v0.3.0")
  upd = update_with({ up.url, version = "*" })
  assert_eq(#upd.failed, 0, Util.inspect(upd.failed))
  assert_eq(fx.head(me_dir), v03)
  assert_eq(TestGit.run(me_dir, { "rev-parse", "refs/remotes/origin/topic/new" }), newest)
end)

test("the staging clone cannot redirect a branch through a copied fetch mapping", function()
  local opts = fx.options(Util.join(tmp_root, "mapping"))
  local me_dir = fx.clone(up.url, Util.join(opts.root, "clutch.rex"))
  Config.me = me_dir
  up.commit("return 'other'\n", "other")
  TestGit.run(up.work, { "branch", "other" })
  local chosen = up.commit("return 'chosen'\n", "chosen")
  local mapping = "+refs/heads/other:refs/remotes/origin/main"
  TestGit.run(me_dir, { "config", "remote.origin.fetch", mapping })
  clutch.setup({ { up.url, branch = "main" } }, opts)
  local result = clutch.update()
  assert_eq(#result.failed, 0, Util.inspect(result.failed))
  assert_eq(fx.head(me_dir), chosen)
  assert_eq(fx.read_lock(opts)["clutch.rex"].commit, chosen)
  assert_eq(TestGit.run(me_dir, { "config", "remote.origin.fetch" }), mapping)
  assert_eq(TestGit.run(me_dir, { "config", "branch.main.merge" }), "refs/heads/main")
  assert_eq(TestGit.run(me_dir, { "for-each-ref", "refs/clutch/check/" }), "")
end)

test("self-update infers the default from the live origin/HEAD even on another local branch", function()
  local opts = fx.options(Util.join(tmp_root, "default"))
  local me_dir = fx.clone(up.url, Util.join(opts.root, "clutch.rex"))
  Config.me = me_dir
  TestGit.run(me_dir, { "checkout", "-q", "-b", "release" })
  up.commit("return 'release'\n", "release")
  TestGit.run(up.work, { "branch", "release" })
  local chosen = up.commit("return 'default'\n", "default")
  clutch.setup({ { up.url } }, opts)
  assert_eq(clutch.check().updates[1].target, chosen:sub(1, 7))
  local result = clutch.update()
  assert_eq(#result.failed, 0, Util.inspect(result.failed))
  assert_eq(fx.head(me_dir), chosen)
  assert_eq(TestGit.run(me_dir, { "symbolic-ref", "refs/remotes/origin/HEAD" }), "refs/remotes/origin/main")
end)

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
