-- Trust boundaries: plugin metadata provenance, strict_lockfile on require(), shell hook
-- loaders that run only approved bytes, and the operation lock's ownership.
--
--   rex config check tests/trust_spec.lua
--   luajit tests/trust_spec.lua
--   lua5.4 tests/trust_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Oplock = require("clutch.manage.oplock")
local Process = require("clutch.core.process")
local SpecMod = require("clutch.core.spec")
local Util = require("clutch.core.util")
local TestGit = require("helpers.git")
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
local tmp_root = ("/tmp/clutch_rex_trust_test_%d_%d"):format(os.time(), math.random(10000, 99999))
Fs.mkdir_p(tmp_root)
TestGit.setup(tmp_root)

io.stderr:write("Running clutch.rex trust boundary tests in " .. _VERSION .. "...\n")

local function options(base, extra)
  local o = {
    root = Util.join(base, "data"),
    config_dir = Util.join(base, "config"),
    lockfile = Util.join(base, "config", "clutch-lock.json"),
    state_dir = Util.join(base, "state"),
    git = { filter = false },
    actions = { enabled = false },
    install = { missing = false },
  }
  for k, v in pairs(extra or {}) do
    o[k] = v
  end
  return o
end

-- Operation lock ownership ----------------------------------------------------------------

local function lock_opts(name)
  local base = Util.join(tmp_root, name)
  local o = options(base)
  clutch.setup({}, o)
  Fs.mkdir_p(o.root)
  return o, Oplock.path()
end

local function age_dir(path)
  local res = Process.exec({ "/usr/bin/touch", "-t", "202001010000", path }, { timeout = 5 })
  assert_true(res and res.ok, Util.inspect(res))
end

test("oplock: a lock with no `started` expires by its age", function()
  local _, lock = lock_opts("lock_nostart")
  Fs.mkdir(lock)
  local ok = Oplock.acquire()
  assert_true(not ok, "a fresh lock without `started` is live (its owner may be about to write it)")
  assert_true(Oplock.held(), "held() agrees")
  age_dir(lock)
  assert_true(not Oplock.held(), "an old lock without `started` is stale")
  local ok2, err2 = Oplock.acquire()
  assert_true(ok2, err2)
  Oplock.release()
  assert_true(not Fs.exists(lock), "released")
end)

test("oplock: release only removes our own lock", function()
  local _, lock = lock_opts("lock_owner")
  assert_true(Oplock.acquire())
  -- Someone took the lock over (we were presumed dead) and holds it now.
  Fs.rm_rf(lock)
  Fs.mkdir(lock)
  Fs.write_file(Util.join(lock, "started"), tostring(os.time()) .. " someone-else\n")
  Oplock.release()
  assert_true(Fs.is_dir(lock), "release must not remove another process's lock")
  Fs.rm_rf(lock)
end)

test("oplock: two stale-lock contenders can't remove a fresh replacement", function()
  local _, lock = lock_opts("lock_race")
  Fs.mkdir(lock)
  local stale = tostring(os.time() - 100000) .. "\n"
  Fs.write_file(Util.join(lock, "started"), stale)
  -- Another contender wins the takeover right after we read the stale lock.
  local saved = Fs.read_file
  local swapped = false
  Fs.read_file = function(path)
    local content, err = saved(path)
    if not swapped and path == Util.join(lock, "started") and content == stale then
      swapped = true
      Fs.rm_rf(lock)
      Fs.mkdir(lock)
      Fs.write_file(Util.join(lock, "started"), tostring(os.time()) .. " winner\n")
    end
    return content, err
  end
  local ok_call, ok, err = pcall(Oplock.acquire)
  Fs.read_file = saved
  assert_true(ok_call, ok)
  assert_true(swapped, "the race was staged")
  if ok then
    Oplock.release()
    error("acquired the lock while another process held it")
  end
  assert_true(err and err:find("Another clutch.rex operation", 1, true), tostring(err))
  assert_true(Fs.is_dir(lock), "the winner's lock is still there")
  assert_true((saved(Util.join(lock, "started")) or ""):find("winner", 1, true), "and it is the winner's")
  for _, e in ipairs(Fs.list_dir(Util.dirname(lock))) do
    assert_true(e.name == ".lock", "nothing left aside: " .. e.name)
  end
  Fs.rm_rf(lock)
end)

Fs.rm_rf(tmp_root)

io.stderr:write(string.format("\nResults: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  error("clutch.rex trust test suite failed (" .. tostring(failed) .. " failure(s))", 0)
end
