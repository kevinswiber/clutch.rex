-- The operation lock's helpers: `flock(1)`, `lockf(1)`, and `perl`, each forced in turn, and
-- every pair of installed helpers excluding each other (they must all take `flock(2)` locks).
-- A helper that isn't installed is skipped with a note.
--
--   tests/run.sh rex tests/oplock_helpers_spec.lua
--   luajit tests/oplock_helpers_spec.lua
--   lua5.4 tests/oplock_helpers_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Oplock = require("clutch.manage.oplock")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("oplock_helpers")

io.stderr:write("Running clutch.rex operation lock helper tests in " .. _VERSION .. "...\n")

local assert_eq, assert_true = T.assert_eq, T.assert_true

local function lock_setup(name)
  local base = Util.join(T.tmp, name)
  clutch.setup({}, {
    root = Util.join(base, "data"),
    config_dir = Util.join(base, "config"),
    lockfile = Util.join(base, "config", "clutch-lock.json"),
    state_dir = Util.join(base, "state"),
    git = { filter = false },
    actions = { enabled = false },
    install = { missing = false },
  })
  Fs.mkdir_p(Util.join(base, "data"))
  return Oplock.path()
end

--- A separate process using only helper `name`: a fresh copy of the module.
local function process_with(name)
  local saved = package.loaded["clutch.manage.oplock"]
  package.loaded["clutch.manage.oplock"] = nil
  local copy = require("clutch.manage.oplock")
  package.loaded["clutch.manage.oplock"] = saved
  copy.set_helpers({ name })
  assert_eq(copy.helper() and copy.helper().name, name, "forced helper")
  return copy
end

local function kill_holder(lock)
  local pid = (Fs.read_file(lock) or ""):match("^%S+ (%d+)")
  assert_true(pid, "the lock file names its holder: " .. tostring(Fs.read_file(lock)))
  local res = Process.exec({ "/bin/kill", "-KILL", pid }, { timeout = 5 })
  assert_true(res and res.ok, Util.inspect(res))
end

local installed = {}
for _, name in ipairs({ "flock", "lockf", "perl" }) do
  if Oplock.available(name) then
    installed[#installed + 1] = name
  else
    io.stderr:write("  SKIP  " .. name .. ": not installed\n")
  end
end

for _, name in ipairs(installed) do
  T.test(name .. ": acquire, busy, held(), release, and crash release", function()
    local lock = lock_setup("one_" .. name)
    local A, B = process_with(name), process_with(name)
    assert_eq(B.held(), false, "free before anyone holds it")
    local ok, err = A.acquire()
    assert_true(ok, err)
    local line = Fs.read_file(lock) or ""
    assert_true(line:match("^%S+ %d+\n$"), "the holder recorded `<id> <pid>`: " .. line)
    assert_true(A.ensure(), "A holds it")
    assert_true(B.held(), "B sees it held")
    local ok2, err2 = B.acquire()
    assert_true(not ok2, "B can't acquire while A holds it")
    assert_true(err2 and err2:find("Another clutch.rex operation", 1, true), tostring(err2))
    A.release()
    assert_true(Fs.fast_file_exists(lock), "release keeps the lock file")
    assert_eq(B.held(), false, "free after release")
    assert_true(B.acquire(), "B acquires after release")
    kill_holder(lock)
    local ok3, err3 = A.acquire()
    assert_true(ok3, "a crashed holder's lock is free: " .. tostring(err3))
    local still_held = pcall(B.ensure)
    assert_true(not still_held, "B notices it lost the lock")
    A.release()
    B.release()
    assert_true(Fs.fast_file_exists(lock), "the lock file stays")
  end)
end

for _, a in ipairs(installed) do
  for _, b in ipairs(installed) do
    if a ~= b then
      T.test(a .. " and " .. b .. " exclude each other", function()
        lock_setup("cross_" .. a .. "_" .. b)
        local A, B = process_with(a), process_with(b)
        local ok, err = A.acquire()
        assert_true(ok, err)
        assert_true(B.held(), b .. " sees " .. a .. "'s lock")
        assert_true(not B.acquire(), b .. " can't acquire while " .. a .. " holds it")
        A.release()
        assert_eq(B.held(), false)
        assert_true(B.acquire(), b .. " acquires after release")
        B.release()
      end)
    end
  end
end

T.test("with no helper installed, acquire explains what's missing", function()
  lock_setup("none")
  local saved = package.loaded["clutch.manage.oplock"]
  package.loaded["clutch.manage.oplock"] = nil
  local copy = require("clutch.manage.oplock")
  package.loaded["clutch.manage.oplock"] = saved
  copy.set_helpers({ "no-such-lock-helper" })
  local ok, err = copy.acquire()
  assert_true(not ok)
  assert_true(tostring(err):find("`flock`, `lockf`, or `perl`", 1, true), tostring(err))
  assert_eq(copy.held(), false)
end)

T.finish()
