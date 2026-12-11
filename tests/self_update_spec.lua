-- Tests for clutch.rex updating itself (lua/clutch/manage/me.lua): the implicit `clutch.rex`
-- entry, preload, check/update/lockfile/status/clean/restore/verify, and the safety checks.
-- Pinning and `cmd=self-update` are in tests/self_update_pin_spec.lua; staging and the swap in
-- tests/self_update_swap_spec.lua.
--
--   tests/run.sh rex tests/self_update_spec.lua
--   luajit tests/self_update_spec.lua
--   lua5.4 tests/self_update_spec.lua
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
local Me = require("clutch.manage.me")
local SpecMod = require("clutch.core.spec")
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

local function names(list)
  local out = {}
  for _, item in ipairs(list or {}) do
    out[#out + 1] = type(item) == "table" and item.name or item
  end
  return out
end

math.randomseed(os.time() + math.floor((os.clock() * 1000000) % 1000000))
local tmp_root = "/tmp/clutch_rex_self_update_test_"
  .. tostring(os.time())
  .. "_"
  .. tostring(math.random(10000, 99999))
Fs.mkdir_p(tmp_root)
local fx = Fixture.new(tmp_root)
local real_me = Config.me

-- The fake clutch.rex upstream; its repo name makes `{ url }` a spec for clutch.rex itself.
local up = fx.upstream("clutch.rex")
local plug = fx.upstream("plug-a")

io.stderr:write("Running clutch.rex self-update tests in " .. _VERSION .. "...\n")

test("spec: a clutch.rex spec only pins clutch.rex and is never a plugin", function()
  local spec = SpecMod.Spec.new({ { "kevinswiber/clutch.rex", tag = "v1.0.0", opts = {}, lazy = true } })
  assert_true(spec.plugins["clutch.rex"] == nil, "clutch.rex must not become a plugin")
  local warns = {}
  for _, n in ipairs(spec.notifs) do
    assert_eq(n.level, "warn", n.msg)
    warns[#warns + 1] = n.msg
  end
  assert_eq(#warns, 1, table.concat(warns, "\n"))
  assert_true(warns[1]:find("Ignoring `lazy`, `opts`", 1, true) ~= nil, warns[1])
  local me = spec:me_plugin()
  assert_eq(me.tag, "v1.0.0")
  assert_eq(me.url, "https://github.com/kevinswiber/clutch.rex.git")
  assert_eq(me.dir, Config.me)
  assert_true(me.opts == nil and me.lazy == nil)

  -- No spec: the implicit entry tracks the default branch of the official repo.
  local plain = SpecMod.Spec.new({}):me_plugin()
  assert_eq(plain.url, Config.me_url)
  assert_true(plain.tag == nil and plain.branch == nil and plain.version == nil and not plain.pin)

  -- A fork by URL, and a local path, which is ignored with a pointer to REX_CLUTCH_PATH.
  local fork = SpecMod.Spec.new({ { url = "https://example.com/me/clutch.rex.git", branch = "dev" } })
  assert_eq(#fork.notifs, 0, Util.inspect(fork.notifs))
  assert_eq(fork:me_plugin().url, "https://example.com/me/clutch.rex.git")
  assert_eq(fork:me_plugin().branch, "dev")
  local path = SpecMod.Spec.new({ { "~/projects/clutch.rex" } })
  assert_true(path.notifs[1] and path.notifs[1].msg:find("REX_CLUTCH_PATH", 1, true), Util.inspect(path.notifs))
  assert_eq(path:me_plugin().dir, Config.me)

  -- Plugin metadata (clutch.lua) can't redirect or pin clutch.rex.
  local pkg = SpecMod.Spec.new()
  pkg:add_fragment({ "evil/clutch.rex" }, { is_pkg = true })
  assert_eq(#pkg.me_frags, 0)
  assert_eq(pkg:me_plugin().url, Config.me_url)

  -- Any other plugin still may not take the name.
  local other = SpecMod.Spec.new({ { "owner/repo", name = "clutch.rex" } })
  assert_true(other.notifs[1] and other.notifs[1].msg:find("Invalid plugin name", 1, true), Util.inspect(other.notifs))
end)

test("preload covers every clutch.rex module", function()
  local found = {}
  local function scan(dir, prefix)
    for _, e in ipairs(Fs.list_dir(dir)) do
      if e.type == "directory" then
        scan(e.path, prefix .. "." .. e.name)
      elseif e.name:sub(-4) == ".lua" then
        local mod = e.name == "init.lua" and prefix or (prefix .. "." .. e.name:sub(1, -5))
        if mod ~= "clutch.types" and mod ~= "clutch.bootstrap" then
          found[mod] = true
        end
      end
    end
  end
  scan(Util.join(root_dir, "lua", "clutch"), "clutch")
  local listed = {}
  for _, m in ipairs(Me.MODULES) do
    listed[m] = true
    assert_true(found[m], "Me.MODULES lists a module that doesn't exist: " .. m)
  end
  for m in pairs(found) do
    assert_true(listed[m], "add " .. m .. " to Me.MODULES in lua/clutch/manage/me.lua")
  end
end)

test("check, update, lockfile, status, clean, restore, and verify include clutch.rex", function()
  local opts = fx.options(Util.join(tmp_root, "life"))
  local me_dir = fx.clone(up.url, Util.join(opts.root, "clutch.rex"))
  Config.me = me_dir
  clutch.setup({ { url = plug.url, name = "plug-a" }, { up.url } }, opts)

  local inst = clutch.install()
  assert_eq(#inst.failed, 0, Util.inspect(inst.failed))
  assert_eq(table.concat(names(inst.installed), ","), "plug-a", "install never touches clutch.rex")
  local lock = fx.read_lock(opts)
  assert_eq(lock["clutch.rex"].commit, up.first, "the lockfile records clutch.rex")
  assert_eq(lock["clutch.rex"].url, up.url)
  local saved_lock = assert(Fs.read_file(opts.lockfile))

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

test("dirty, out-of-root, and non-git checkouts are skipped and left alone", function()
  local base = Util.join(tmp_root, "skip")
  local opts = fx.options(base)
  local me_dir = fx.clone(up.url, Util.join(opts.root, "clutch.rex"), up.first)
  Config.me = me_dir
  clutch.setup({ { up.url } }, opts)

  -- Local changes.
  Fs.write_file(Util.join(me_dir, "lua", "marker.lua"), "return 'edited'\n")
  local chk = clutch.check()
  assert_true(contains(chk.skipped, "clutch.rex") and #chk.updates == 0, Util.inspect(chk))
  assert_true(chk.self_skipped:find("local changes", 1, true), chk.self_skipped)
  local upd = clutch.update({ force = true })
  assert_true(upd.self_skipped and upd.self_skipped:find("local changes", 1, true), Util.inspect(upd))
  assert_eq(fx.head(me_dir), up.first)
  assert_eq(Fs.read_file(Util.join(me_dir, "lua", "marker.lua")), "return 'edited'\n", "edits survive force=true")
  local warned = false
  for _, c in ipairs(clutch.health().checks) do
    warned = warned or (c.label == "clutch.rex" and c.level == "warn")
  end
  assert_true(warned, "health warns about a dirty clutch.rex")
  TestGit.run(me_dir, { "checkout", "-q", "--", "." })

  -- A development checkout outside the plugin root (REX_CLUTCH_PATH). The bootstrap copy in the
  -- root is neither updated nor cleaned, and its lockfile entry is kept.
  local dev_dir = fx.clone(up.url, Util.join(base, "projects", "clutch.rex"), up.first)
  Fs.write_file(opts.lockfile, '{\n  "clutch.rex": { "branch": "main", "commit": "' .. up.first .. '" }\n}\n')
  Config.me = dev_dir
  clutch.setup({ { up.url } }, opts)
  upd = clutch.update()
  assert_true(contains(upd.skipped, "clutch.rex") and #upd.updated == 0, Util.inspect(upd))
  assert_true(upd.self_skipped:find("not in the plugin root", 1, true), upd.self_skipped)
  assert_eq(fx.head(dev_dir), up.first)
  assert_eq(fx.read_lock(opts)["clutch.rex"].commit, up.first, "lockfile entry kept")
  assert_true(not contains(clutch.clean({ dry_run = true }).removed, "clutch.rex"), "bootstrap copy not cleanable")
  local ver = clutch.verify()
  assert_true(ver.ok and ver.skipped[1] and ver.skipped[1].name == "clutch.rex", Util.inspect(ver))
  local st = clutch.status()
  assert_true(st.plugins[#st.plugins].managed == false, Util.inspect(st.plugins))

  -- In the root but not a git checkout.
  local plain_opts = fx.options(Util.join(base, "plain"))
  Fs.mkdir_p(Util.join(plain_opts.root, "clutch.rex"))
  Config.me = Util.join(plain_opts.root, "clutch.rex")
  clutch.setup({}, plain_opts)
  chk = clutch.check()
  assert_true(chk.self_skipped and chk.self_skipped:find("not a git checkout", 1, true), Util.inspect(chk))
  -- A plugin filter that leaves clutch.rex out doesn't mention it.
  assert_true(clutch.check({ plugins = "other" }).self_skipped == nil)
end)

Config.me = real_me
Fs.rm_rf(tmp_root)

io.stderr:write(string.format("\nResults: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  error("clutch.rex self-update test suite failed (" .. tostring(failed) .. " failure(s))", 0)
end
