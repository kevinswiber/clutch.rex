-- The operation lock (`clutch.manage.oplock`): expiry, ownership, and races between processes.
--
--   rex config check tests/oplock_spec.lua
--   luajit tests/oplock_spec.lua
--   lua5.4 tests/oplock_spec.lua
--
-- Other processes are played by fresh copies of the module (each has its own token and depth),
-- run from hooks wrapped around the filesystem calls the lock makes, so every interleaving is
-- staged deterministically.

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Oplock = require("clutch.manage.oplock")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("oplock")

io.stderr:write("Running clutch.rex operation lock tests in " .. _VERSION .. "...\n")

local assert_eq, assert_true = T.assert_eq, T.assert_true

local function lock_setup(name)
  local base = Util.join(T.tmp, name)
  local o = {
    root = Util.join(base, "data"),
    config_dir = Util.join(base, "config"),
    lockfile = Util.join(base, "config", "clutch-lock.json"),
    state_dir = Util.join(base, "state"),
    git = { filter = false },
    actions = { enabled = false },
    install = { missing = false },
  }
  clutch.setup({}, o)
  Fs.mkdir_p(o.root)
  return o.root, Oplock.path()
end

--- Another process: a separate copy of the module, with its own token and depth.
local function other_process()
  local saved = package.loaded["clutch.manage.oplock"]
  package.loaded["clutch.manage.oplock"] = nil
  local copy = require("clutch.manage.oplock")
  package.loaded["clutch.manage.oplock"] = saved
  return copy
end

local function age_dir(path)
  local res = Process.exec({ "/usr/bin/touch", "-t", "202001010000", path }, { timeout = 5 })
  assert_true(res and res.ok, Util.inspect(res))
end

local function started(lock)
  return Fs.read_file(Util.join(lock, "started"))
end

--- Entries of `dir` other than `keep`.
local function extra_entries(dir, keep)
  local names = {}
  for _, e in ipairs(Fs.list_dir(dir)) do
    if not keep[e.name] then
      names[#names + 1] = e.name
    end
  end
  return names
end

--- Make the lock at `lock` look abandoned: its `started` time far in the past, same token.
local function make_stale(lock)
  local raw = started(lock)
  local tok = raw:match("^%s*%d+%s*(%S*)")
  local f = io.open(Util.join(lock, "started"), "w")
  f:write(tostring(os.time() - 100000) .. " " .. tok .. "\n")
  f:close()
end

--- Wrap `tbl[key]` with `wrapper(orig, ...)` and return a function that restores it.
local function patch(tbl, key, wrapper)
  local orig = tbl[key]
  tbl[key] = function(...)
    return wrapper(orig, ...)
  end
  return function()
    tbl[key] = orig
  end
end

T.test("a lock with no `started` expires by its age", function()
  local _, lock = lock_setup("nostart")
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

T.test("an old-format lock (time only, no token) is live until stale, then taken over", function()
  local root, lock = lock_setup("legacy")
  Fs.mkdir(lock)
  Fs.write_file(Util.join(lock, "started"), tostring(os.time()) .. "\n")
  assert_true(not Oplock.acquire(), "a fresh old-format lock is respected")
  Fs.write_file(Util.join(lock, "started"), tostring(os.time() - 100000) .. "\n")
  local ok, err = Oplock.acquire()
  assert_true(ok, err)
  Oplock.release()
  assert_true(not Fs.exists(lock), "released")
  assert_eq(#extra_entries(root, {}), 0, "nothing left behind: " .. table.concat(extra_entries(root, {}), ","))
end)

T.test("release only removes our own lock", function()
  local _, lock = lock_setup("owner")
  assert_true(Oplock.acquire())
  -- Someone took the lock over (we were presumed dead) and holds it now.
  Fs.rm_rf(lock)
  Fs.mkdir(lock)
  Fs.write_file(Util.join(lock, "started"), tostring(os.time()) .. " someone-else\n")
  Oplock.release()
  assert_true(Fs.is_dir(lock), "release must not remove another process's lock")
  assert_true(started(lock):find("someone-else", 1, true))
  Fs.rm_rf(lock)
end)

T.test("a stale-lock contender can't displace a replacement another contender acquired", function()
  -- Three processes. A and B both find the same stale lock. B takes it over and acquires a
  -- fresh lock. A then acts on what it saw; if it ever moves the lock path away, C (a third
  -- caller) immediately tries to acquire the vacant path.
  local root, lock = lock_setup("three")
  local dead = other_process()
  assert_true(dead.acquire())
  make_stale(lock)
  local stale_raw = started(lock)
  local B, C = other_process(), other_process()
  local b_ok, b_raw, c_ok
  local phase = "A sees the stale lock"
  local unpatch_read = patch(Fs, "read_file", function(orig, path)
    local content, err = orig(path)
    if phase == "A sees the stale lock" and path == Util.join(lock, "started") and content == stale_raw then
      phase = "B takes over"
      b_ok = B.acquire()
      b_raw = started(lock)
      phase = "A continues"
    end
    return content, err
  end)
  local unpatch_rename = patch(os, "rename", function(orig, src, dst)
    local r1, r2 = orig(src, dst)
    if phase == "A continues" and src == lock and r1 then
      phase = "C acquires"
      c_ok = C.acquire()
      phase = "done"
    end
    return r1, r2
  end)
  local pok, a_ok, a_err = pcall(Oplock.acquire)
  unpatch_read()
  unpatch_rename()
  assert_true(pok, tostring(a_ok))
  assert_true(phase ~= "A sees the stale lock", "the race was staged")
  assert_true(b_ok, "B took the stale lock over")
  if a_ok then
    Oplock.release()
  end
  assert_true(not a_ok, "A must not acquire while B holds the lock")
  assert_true(a_err and a_err:find("Another clutch.rex operation", 1, true), tostring(a_err))
  assert_true(not c_ok, "C must not acquire while B holds the lock")
  assert_eq(started(lock), b_raw, "B's lock is still in place")
  assert_eq(#extra_entries(root, { [".lock"] = true }), 0, "nothing stranded aside: " .. table.concat(extra_entries(root, { [".lock"] = true }), ","))
  B.release()
  assert_true(not Fs.exists(lock), "B released its own lock")
end)

T.test("release can't delete a lock that replaced ours while it was releasing", function()
  -- We hold the lock but stalled past the stale window. As we release, another process takes
  -- the lock over and acquires a fresh one.
  local root, lock = lock_setup("release_race")
  assert_true(Oplock.acquire())
  make_stale(lock)
  local X = other_process()
  local x_ok, x_raw
  local fired = false
  local unpatch = patch(Fs, "read_file", function(orig, path)
    local content, err = orig(path)
    if not fired and path == Util.join(lock, "started") then
      fired = true
      x_ok = X.acquire()
      x_raw = started(lock)
    end
    return content, err
  end)
  local pok, perr = pcall(Oplock.release)
  unpatch()
  assert_true(pok, tostring(perr))
  assert_true(fired, "the race was staged")
  if x_ok then
    assert_true(Fs.is_dir(lock), "X's lock survives our release")
    assert_eq(started(lock), x_raw, "and it is X's")
    X.release()
  end
  assert_true(not Fs.exists(lock), "no lock left over")
  assert_eq(#extra_entries(root, {}), 0, "nothing left aside: " .. table.concat(extra_entries(root, {}), ","))
end)

T.test("a heartbeat keeps a long-running owner from being judged stale", function()
  local _, lock = lock_setup("heartbeat")
  assert_true(Oplock.acquire())
  make_stale(lock)
  local X = other_process()
  assert_eq(X.held(), false, "without a heartbeat the old start time looks stale")
  assert_true(Oplock.heartbeat(true), "heartbeat while holding the lock")
  assert_true(X.held(), "after a heartbeat the lock is live")
  local ok = X.acquire()
  assert_true(not ok, "a contender can't take over a live owner")
  assert_eq(#extra_entries(lock, { started = true }) > 0, true, "the heartbeat is recorded in the lock")
  for _, name in ipairs(extra_entries(lock, { started = true })) do
    assert_true(name:sub(1, 5) == "beat-", "only the heartbeat is in the lock: " .. name)
  end
  Oplock.release()
  assert_true(not Fs.exists(lock), "released")
end)

T.test("a contender that judged the lock stale withdraws when the owner turns out alive", function()
  local root, lock = lock_setup("withdraw")
  assert_true(Oplock.acquire())
  make_stale(lock)
  local X = other_process()
  local fired = false
  -- The owner writes a heartbeat right after X has read the stale start time.
  local unpatch = patch(Fs, "read_file", function(orig, path)
    local content, err = orig(path)
    if not fired and path == Util.join(lock, "started") then
      fired = true
      assert_true(Oplock.heartbeat(true), "owner heartbeat")
    end
    return content, err
  end)
  local pok, x_ok = pcall(X.acquire)
  unpatch()
  assert_true(pok, tostring(x_ok))
  assert_true(fired, "the race was staged")
  assert_true(not x_ok, "X doesn't take a live owner's lock")
  assert_true(Fs.is_dir(lock), "the owner's lock is in place")
  for _, name in ipairs(extra_entries(lock, { started = true })) do
    assert_true(name:sub(1, 5) == "beat-", "X withdrew its claim: " .. name)
  end
  Oplock.release()
  assert_true(not Fs.exists(lock), "the owner releases normally")
  assert_eq(#extra_entries(root, {}), 0, "nothing left behind: " .. table.concat(extra_entries(root, {}), ","))
end)

T.test("a heartbeat after losing the lock doesn't touch the new owner's lock", function()
  local _, lock = lock_setup("beat_lost")
  assert_true(Oplock.acquire())
  make_stale(lock)
  local X = other_process()
  assert_true(X.acquire(), "X takes the stale lock over")
  local x_raw = started(lock)
  assert_eq(Oplock.heartbeat(true), false, "the heartbeat reports the lock lost")
  assert_eq(started(lock), x_raw, "X's start time and token are unchanged")
  assert_eq(X.held(), false, "X does not see its own lock as busy")
  assert_true(other_process().held(), "others still see X's lock as live")
  Oplock.release()
  assert_true(Fs.is_dir(lock), "our release leaves X's lock alone")
  X.release()
  assert_true(not Fs.exists(lock))
end)

T.test("a takeover claim left by a crashed contender expires", function()
  local root, lock = lock_setup("claim")
  local dead = other_process()
  assert_true(dead.acquire())
  make_stale(lock)
  -- A contender claimed this lock for removal and died before finishing.
  local claims = {}
  local unpatch = patch(Fs, "mkdir", function(orig, path)
    local ok, err = orig(path)
    if ok and Util.dirname(path) == lock then
      claims[#claims + 1] = path
    end
    return ok, err
  end)
  local probe = other_process()
  -- Stop the probe right after it claims, as if it crashed there.
  local unpatch_read = patch(Fs, "read_file", function(orig, path)
    if #claims > 0 then
      error("crash", 0)
    end
    return orig(path)
  end)
  pcall(probe.acquire)
  unpatch_read()
  unpatch()
  assert_eq(#claims, 1, "the crashed contender left one claim: " .. Util.inspect(claims))
  local ok = Oplock.acquire()
  assert_true(not ok, "a fresh claim is respected")
  age_dir(claims[1])
  local ok2, err2 = Oplock.acquire()
  assert_true(ok2, err2)
  Oplock.release()
  assert_eq(#extra_entries(root, {}), 0, "nothing left behind: " .. table.concat(extra_entries(root, {}), ","))
end)

T.finish()
