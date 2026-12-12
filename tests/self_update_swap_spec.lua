-- Tests for how clutch.rex replaces its own checkout: staging, the swap, and recovery from a
-- swap that stopped halfway. The rest of the self-update tests are in tests/self_update_spec.lua
-- and tests/self_update_pin_spec.lua.
--
--   tests/run.sh rex tests/self_update_swap_spec.lua
--   luajit tests/self_update_swap_spec.lua
--   lua5.4 tests/self_update_swap_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fixture = require("helpers.me_fixture")
local TestLock = require("helpers.oplock")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Process = require("clutch.core.process")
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

math.randomseed(os.time() + math.floor((os.clock() * 1000000) % 1000000))
local tmp_root = require("helpers.tmp").root("self_swap")
Fs.mkdir_p(tmp_root)
local fx = Fixture.new(tmp_root)
local real_me = Config.me

local up = fx.upstream("clutch.rex")
-- Let the fixture serve partial clones, as GitHub does for the bootstrap's --filter=blob:none.
TestGit.run(up.work, { "config", "uploadpack.allowFilter", "true" })

--- Every file under `dir` (including .git) with its content, as one string.
local function snapshot(dir)
  local res =
    assert(Process.exec({ assert(require("helpers.host").tool("find")), dir, "-type", "f" }, { timeout = 10 }))
  local files = {}
  for line in res.stdout:gmatch("[^\n]+") do
    files[#files + 1] = line
  end
  table.sort(files)
  local parts = {}
  for _, f in ipairs(files) do
    parts[#parts + 1] = f .. "\0" .. tostring(Fs.read_file(f))
  end
  return table.concat(parts, "\0\0")
end

--- Names in the plugin root that clutch.rex uses for staging and swaps.
local function leftovers(root)
  local out = {}
  for _, e in ipairs(Fs.list_dir(root)) do
    if e.name:sub(1, 9) == ".staging-" or e.name:sub(1, 5) == ".old-" then
      out[#out + 1] = e.name
    end
  end
  return out
end

io.stderr:write("Running clutch.rex self-update swap tests in " .. _VERSION .. "...\n")

test("Fs.swap_dir puts the old directory back when the move fails", function()
  local base = Util.join(tmp_root, "swapdir")
  local to, aside = Util.join(base, "live"), Util.join(base, ".aside")
  Fs.write_file(Util.join(to, "f"), "old")
  local ok, err = Fs.swap_dir(Util.join(base, "missing"), to, aside)
  assert_true(not ok and err, "moving a missing directory fails")
  assert_eq(Fs.read_file(Util.join(to, "f")), "old")
  assert_true(not Fs.exists(aside))
  Fs.write_file(Util.join(base, "new", "f"), "new")
  assert_true(Fs.swap_dir(Util.join(base, "new"), to, aside))
  assert_eq(Fs.read_file(Util.join(to, "f")), "new")
  assert_true(not Fs.exists(aside) and not Fs.exists(Util.join(base, "new")))
end)

test("a staging failure leaves the live checkout byte-identical", function()
  local opts = fx.options(Util.join(tmp_root, "fail"))
  local me_dir = fx.clone(up.url, Util.join(opts.root, "clutch.rex"))
  Config.me = me_dir
  up.commit("return 'next'\n", "next")
  local before = snapshot(me_dir)

  -- An unsigned target is refused.
  clutch.setup({ { up.url, verify_signature = true } }, opts)
  local upd = clutch.update()
  assert_true(upd.failed[1] and upd.failed[1].error:find("Signature verification failed", 1, true), Util.inspect(upd))
  assert_eq(snapshot(me_dir), before, "the live checkout must not change")
  assert_eq(#leftovers(opts.root), 0, Util.inspect(leftovers(opts.root)))

  -- A locked commit that doesn't exist.
  clutch.setup({ { up.url } }, opts)
  Fs.write_file(opts.lockfile, '{ "clutch.rex": { "branch": "main", "commit": "' .. string.rep("0", 40) .. '" } }\n')
  local rest = clutch.restore()
  assert_true(rest.failed[1] and rest.failed[1].error:find("Locked commit not found", 1, true), Util.inspect(rest))
  assert_eq(snapshot(me_dir), before, "the live checkout must not change")
  assert_eq(#leftovers(opts.root), 0)

  -- Untracked files would be lost in a swap, so they block it.
  Fs.write_file(Util.join(me_dir, "notes.txt"), "mine\n")
  upd = clutch.update()
  assert_true(upd.self_skipped and upd.self_skipped:find("untracked files", 1, true), Util.inspect(upd))
  assert_eq(Fs.read_file(Util.join(me_dir, "notes.txt")), "mine\n")
end)

test("an update swaps in a staged checkout and keeps the repo's settings", function()
  local opts = fx.options(Util.join(tmp_root, "swap"))
  local me_dir = Util.join(opts.root, "clutch.rex")
  Fs.mkdir_p(opts.root)
  -- A partial clone, as the bootstrap makes.
  TestGit.run(tmp_root, { "clone", "-q", "--filter=blob:none", up.url, me_dir })
  TestGit.run(me_dir, { "config", "clutch.test", "kept" })
  Config.me = me_dir
  local tip = up.commit("return 'swapped'\n", "swapped")
  local old_git = Fs.read_file(Util.join(me_dir, ".git", "HEAD"))
  Fs.write_file(Util.join(me_dir, ".git", "swap-marker"), "live")

  clutch.setup({ { up.url } }, opts)
  local upd = clutch.update()
  assert_eq(#upd.failed, 0, Util.inspect(upd.failed))
  assert_eq(upd.updated[1] and upd.updated[1].name, "clutch.rex", Util.inspect(upd))
  assert_eq(fx.head(me_dir), tip)
  assert_eq(Fs.read_file(Util.join(me_dir, "lua", "marker.lua")), "return 'swapped'\n")
  assert_true(
    not Fs.exists(Util.join(me_dir, ".git", "swap-marker")),
    "the directory was replaced, not checked out in place"
  )
  assert_eq(Fs.read_file(Util.join(me_dir, ".git", "HEAD")), old_git, "still on main")
  assert_eq(#leftovers(opts.root), 0, Util.inspect(leftovers(opts.root)))

  assert_eq(Git.get_origin(me_dir), up.url)
  assert_eq(TestGit.run(me_dir, { "config", "clutch.test" }), "kept")
  assert_eq(TestGit.run(me_dir, { "rev-parse", "--abbrev-ref", "main@{upstream}" }), "origin/main")
  assert_eq(TestGit.run(me_dir, { "status", "--porcelain" }), "", "a clean checkout")
  assert_eq(Util.json_decode(assert(Fs.read_file(opts.lockfile)))["clutch.rex"].commit, tip)
end)

test("an interrupted swap is recovered at the start of the next operation", function()
  local opts = fx.options(Util.join(tmp_root, "recover"))
  local me_dir = fx.clone(up.url, Util.join(opts.root, "clutch.rex"))
  Config.me = me_dir
  clutch.setup({ { up.url } }, opts)

  -- The run died after moving clutch.rex aside: the newest `.old-` copy goes back.
  local older = Util.join(opts.root, ".old-clutch.rex-100-5")
  Fs.write_file(Util.join(older, "stale"), "older\n")
  assert_true(os.rename(me_dir, Util.join(opts.root, ".old-clutch.rex-200-1")))
  local upd = clutch.update()
  assert_eq(#upd.failed, 0, Util.inspect(upd))
  assert_true(Git.is_repo(me_dir) and not Fs.exists(Util.join(me_dir, "stale")), "the newest copy is restored")
  assert_eq(#leftovers(opts.root), 0, Util.inspect(leftovers(opts.root)))

  -- clutch.rex is there (say the bootstrap cloned it again): stale copies are just removed.
  Fs.write_file(Util.join(opts.root, ".old-clutch.rex-300-1", "stale"), "x\n")
  local before = snapshot(me_dir)
  clutch.update()
  assert_eq(snapshot(me_dir), before)
  assert_eq(#leftovers(opts.root), 0)
end)

test("a swap that loses the lock halfway leaves the backup for the next owner (review 5)", function()
  local opts = fx.options(Util.join(tmp_root, "lost"))
  local me_dir = fx.clone(up.url, Util.join(opts.root, "clutch.rex"))
  Config.me = me_dir
  local tip = up.commit("return 'after loss'\n", "after loss")
  clutch.setup({ { up.url } }, opts)
  local Me = require("clutch.manage.me")
  local Oplock = require("clutch.manage.oplock")
  local real_rename = os.rename
  local lost = false
  -- Right after the live checkout is moved aside, another process takes over the lock file.
  ---@diagnostic disable-next-line: duplicate-set-field -- wraps os.rename on purpose
  os.rename = function(from, to)
    local ok, err = real_rename(from, to)
    if ok and from == me_dir and Util.basename(to):sub(1, #Me.OLD_PREFIX) == Me.OLD_PREFIX then
      lost = true
      if require("clutch.core.platform").windows then
        TestLock.kill_holder(Oplock.path())
      end
      local f = assert(io.open(Oplock.path(), "w"))
      f:write("someone-else 1\n")
      f:close()
    end
    return ok, err
  end
  local pok, res = pcall(clutch.update)
  os.rename = real_rename
  assert_true(lost, "the loss was staged")
  local text = pok and Util.inspect(res) or tostring(res)
  assert_true(text:find("lost the operation lock", 1, true), text)
  assert_true(not Fs.exists(me_dir), "the former owner didn't move the staged checkout in")
  local olds = {}
  for _, e in ipairs(Fs.list_dir(opts.root)) do
    if e.name:sub(1, #Me.OLD_PREFIX) == Me.OLD_PREFIX then
      olds[#olds + 1] = e.path
    end
  end
  assert_eq(#olds, 1, "the backup is left for recovery")
  assert_true(Git.is_repo(olds[1]))

  -- The next owner recovers it and updates.
  local upd = clutch.update()
  assert_eq(#upd.failed, 0, Util.inspect(upd))
  assert_eq(fx.head(me_dir), tip)
  assert_eq(#leftovers(opts.root), 0, Util.inspect(leftovers(opts.root)))
end)

test("Fs.swap_dir's guard runs before each step and leaves the backup when it stops the swap", function()
  local base = Util.join(tmp_root, "swapguard")
  local to, aside, from = Util.join(base, "live"), Util.join(base, ".aside"), Util.join(base, "new")
  local function reset()
    Fs.rm_rf(base)
    Fs.write_file(Util.join(to, "f"), "old")
    Fs.write_file(Util.join(from, "f"), "new")
  end
  --- A guard that raises on its `n`th call.
  local function stop_at(n)
    local calls = 0
    return function()
      calls = calls + 1
      if calls == n then
        error("stop", 0)
      end
    end
  end
  -- Stopped before moving the new one in: the old one stays aside.
  reset()
  assert_true(not pcall(Fs.swap_dir, from, to, aside, stop_at(2)))
  assert_true(not Fs.exists(to) and Fs.read_file(Util.join(aside, "f")) == "old" and Fs.exists(from))
  -- Stopped before removing the backup.
  reset()
  assert_true(not pcall(Fs.swap_dir, from, to, aside, stop_at(3)))
  assert_eq(Fs.read_file(Util.join(to, "f")), "new")
  assert_eq(Fs.read_file(Util.join(aside, "f")), "old")
  -- The move fails, and the guard stops the rename back.
  reset()
  Fs.rm_rf(from)
  assert_true(not pcall(Fs.swap_dir, from, to, aside, stop_at(3)))
  assert_true(not Fs.exists(to) and Fs.read_file(Util.join(aside, "f")) == "old")
end)

test("a staging directory removed behind the run is not recreated by the config copy (review 9)", function()
  local opts = fx.options(Util.join(tmp_root, "gone"))
  local me_dir = fx.clone(up.url, Util.join(opts.root, "clutch.rex"))
  Config.me = me_dir
  up.commit("return 'gone'\n", "gone")
  local before = snapshot(me_dir)
  clutch.setup({ { up.url } }, opts)
  local clone_local, sync_origin = Git.clone_local, Git.sync_origin
  local staged, reached
  -- Another process removes the staging clone right after it is made.
  Git.clone_local = function(from, to)
    local a, b = clone_local(from, to)
    staged = to
    Fs.rm_rf(to)
    return a, b
  end
  Git.sync_origin = function(...)
    reached = Fs.exists(staged)
    return sync_origin(...)
  end
  local ok, upd = pcall(clutch.update)
  Git.clone_local, Git.sync_origin = clone_local, sync_origin
  assert_true(ok, tostring(upd))
  assert_eq(reached, nil, "the run went on with a recreated staging directory")
  assert_true(upd.failed[1] and upd.failed[1].error:find("Could not copy git config", 1, true), Util.inspect(upd))
  assert_true(not Fs.exists(staged), "the staging directory stays gone")
  assert_eq(snapshot(me_dir), before, "the live checkout must not change")
end)

Config.me = real_me
Fs.rm_rf(tmp_root)

io.stderr:write(string.format("\nResults: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  error("clutch.rex self-update swap test suite failed (" .. tostring(failed) .. " failure(s))", 0)
end
