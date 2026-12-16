-- The operation lock (`clutch.manage.oplock`): an OS file lock held by a helper process for the
-- operation's lifetime, and the fence that stops an operation that lost it.
--
--   tests/run.sh rex tests/oplock_spec.lua
--   luajit tests/oplock_spec.lua
--   lua5.4 tests/oplock_spec.lua
--
-- Other processes are played by fresh copies of the module (each has its own helper process and
-- re-entrancy depth), so they contend for the lock exactly as separate processes do. A crash is
-- staged by killing a holder's helper process.

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Oplock = require("clutch.manage.oplock")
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

--- Another process: a separate copy of the module, with its own helper and depth.
local function other_process()
  local saved = package.loaded["clutch.manage.oplock"]
  package.loaded["clutch.manage.oplock"] = nil
  local copy = require("clutch.manage.oplock")
  package.loaded["clutch.manage.oplock"] = saved
  return copy
end

local kill_holder = require("helpers.oplock").kill_holder

local function raises_lost(fn)
  local ok, err = pcall(fn)
  assert_true(not ok, "expected the operation to stop")
  assert_true(tostring(err):find(Oplock.LOST, 1, true), tostring(err))
end

T.test("listeners hear each fresh acquisition and its release, with the line in the lock file", function()
  local _, lock = lock_setup("listener")
  local B = other_process()
  local heard, released = {}, {}
  local function busy(err)
    error("busy: " .. err, 0)
  end
  local function nothing()
    return true
  end
  --- The holder's line as others read it (on Windows it ends with a carriage return).
  local function lock_line()
    return (assert(Fs.read_file(lock)):match("^([^\r\n]*)"):gsub("%s+$", ""))
  end
  Oplock.on_acquire = function(identity)
    heard[#heard + 1] = identity
  end
  Oplock.on_release = function(identity)
    released[#released + 1] = { identity = identity, held = (B.held()) }
  end
  local ok, err = pcall(function()
    Oplock.with_lock(function()
      assert_eq(#heard, 1)
      assert_eq(heard[1], lock_line(), "the holder's line in the lock file")
      Oplock.with_lock(nothing, busy)
      assert_eq(#heard, 1, "re-entry isn't an acquisition")
      assert_eq(#released, 0, "and leaving it isn't a release")
      local held, age, line = B.held()
      assert_eq(held, true)
      assert_true(age and age >= 0, "with its age")
      assert_eq(line, heard[1], "another process reads the same line")
      return true
    end, busy)
    local held, _, line = B.held()
    assert_eq(held, false)
    assert_eq(line, nil, "no holder once it is released")
    assert_eq(#released, 1)
    assert_eq(released[1].identity, heard[1])
    assert_eq(released[1].held, true, "the release listener ran while the lock was still held")

    Oplock.with_lock(nothing, busy)
    assert_eq(#heard, 2)
    assert_true(heard[2] ~= heard[1], "each acquisition has a line of its own")
    assert_eq(#released, 2)
    assert_eq(released[2].identity, heard[2])
    -- An operation that raises releases too.
    local raised = pcall(Oplock.with_lock, function()
      error("stop", 0)
    end, busy)
    assert_eq(raised, false)
    assert_eq(#heard, 3)
    assert_eq(#released, 3)

    -- Listeners that raise fail neither the acquisition nor the release.
    Oplock.on_acquire = function()
      error("boom")
    end
    Oplock.on_release = function()
      error("boom")
    end
    assert_eq(
      Oplock.with_lock(function()
        return "ran"
      end, busy),
      "ran"
    )
    assert_eq((B.held()), false, "released all the same")

    -- Nobody listens to another process's acquisitions.
    assert_true(B.acquire())
    B.release()
    assert_eq(#heard, 3)
    assert_eq(#released, 3)
  end)
  Oplock.on_acquire, Oplock.on_release = nil, nil
  assert_true(ok, err)
end)

T.test("one holder at a time; re-entrant within a process; released on release", function()
  local _, lock = lock_setup("basic")
  local B = other_process()
  assert_true(Oplock.acquire())
  assert_true(Oplock.acquire(), "re-entrant")
  assert_eq(Oplock.held(), false, "our own lock isn't busy for us")
  local held, age = B.held()
  assert_true(held, "others see it held")
  assert_true(age and age >= 0, "with its age")
  local ok, err = B.acquire()
  assert_true(not ok, "a second process can't acquire")
  assert_true(err and err:find("Another clutch.rex operation", 1, true), tostring(err))
  Oplock.release()
  assert_true(not B.acquire(), "still held after the inner release")
  Oplock.release()
  assert_eq(B.held(), false, "free after the outer release")
  assert_true(B.acquire(), "and another process can take it")
  B.release()
  assert_true(Fs.exists(lock), "the lock file is never removed")
end)

T.test("a lock file that is a link is refused, and what it leads to is left alone", function()
  local _, lock = lock_setup("linked")
  -- A junction leads to a directory; a file's link needs special rights on Windows.
  local windows = require("clutch.core.platform").windows
  local target = Util.join(T.tmp, "linked-target")
  local kept = windows and Util.join(target, "kept.txt") or target
  assert_true(Fs.write_file(kept, "keep me\n"))
  require("helpers.host").dir_link(target, lock)
  local ok, err = Oplock.acquire()
  assert_true(not ok, "the holder's line would replace the target's content")
  assert_true(tostring(err):find("is a link", 1, true), tostring(err))
  assert_eq(Fs.read_file(kept), "keep me\n")
  assert_true(Fs.rm_rf(lock))
  assert_eq(Fs.read_file(kept), "keep me\n")
  assert_true(Oplock.acquire())
  Oplock.release()
end)

T.test("a crashed holder's lock is free at once, with nothing to expire or clean up", function()
  local _, lock = lock_setup("crash")
  local dead = other_process()
  assert_true(dead.acquire())
  kill_holder(lock)
  local ok, err = Oplock.acquire()
  assert_true(ok, err)
  Oplock.release()
end)

T.test("a live holder is never displaced, however many contenders try (review 3, case 1)", function()
  -- Formerly: a stalled stale-lock claimant resumed, renamed a replacement lock away, and a
  -- third caller acquired the vacant path. With an OS lock nothing is ever taken over or moved.
  local _, lock = lock_setup("three")
  local B = other_process()
  assert_true(B.acquire())
  local before = Fs.read_file(lock)
  for _ = 1, 3 do
    assert_true(not other_process().acquire(), "a contender can't acquire")
  end
  assert_true(not Oplock.acquire(), "nor can we")
  assert_eq(Fs.read_file(lock), before, "the holder's record is untouched")
  assert_true(B.ensure(), "and the holder still holds it")
  B.release()
end)

T.test("an earlier version's lock directory with exhausted claims doesn't block (review 3, case 2)", function()
  local root = lock_setup("claims")
  local legacy = Util.join(root, ".lock")
  Fs.mkdir_p(legacy)
  Fs.write_file(Util.join(legacy, "started"), tostring(os.time() - 100000) .. " dead-token\n")
  for level = 1, 5 do
    Fs.mkdir(Util.join(legacy, ("reap-dead-token-%d"):format(level)))
  end
  local ok, err = Oplock.acquire()
  assert_true(ok, err)
  Oplock.release()
end)

T.test("an owner whose helper died stops before its next change once another process holds the lock", function()
  local root, lock = lock_setup("fence")
  local victim = Util.join(root, "victim.rex")
  Fs.mkdir_p(victim)
  assert_true(Oplock.acquire())
  assert_true(Oplock.ensure(), "held")
  kill_holder(lock)
  local B = other_process()
  local ok, err = B.acquire()
  assert_true(ok, err)
  raises_lost(Oplock.ensure)
  -- A real operation: clean would delete `victim.rex`. It re-enters the lock we think we hold,
  -- and must stop before removing anything.
  Config.to_clean = { { name = "victim.rex", dir = victim } }
  local Manage = require("clutch.manage")
  raises_lost(function()
    return Manage.clean()
  end)
  assert_true(Fs.is_dir(victim), "nothing was removed after the loss")
  local Lock = require("clutch.manage.lock")
  raises_lost(Lock.update)
  assert_true(not Fs.exists(Config.options.lockfile), "the lockfile wasn't written")
  Config.to_clean = {}
  Oplock.release()
  assert_true(B.ensure(), "our release leaves B's lock alone")
  B.release()
end)

T.test("an owner stops if its lock file was replaced behind its back", function()
  local root, lock = lock_setup("replaced")
  assert_true(Oplock.acquire())
  -- Something outside the protocol moves the lock file away; a third process then creates a
  -- new one and locks it.
  local moved = Util.join(root, "moved")
  if require("clutch.core.platform").windows then
    -- cmd's handle prevents replacement until the helper exits. The owner
    -- still believes it holds the lock when the replacement appears.
    assert_true(not os.rename(lock, moved), "Windows must deny a rename while held")
    assert_true(Oplock.ensure())
    kill_holder(lock)
  end
  assert_true(os.rename(lock, moved))
  local C = other_process()
  local ok, err = C.acquire()
  assert_true(ok, err)
  raises_lost(Oplock.ensure)
  Oplock.release()
  C.release()
end)

T.test("ensure does nothing without the lock", function()
  lock_setup("nolock")
  assert_eq(Oplock.ensure(), nil)
end)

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

--- Our helper is killed and process B takes the lock: from here on we are a former owner.
local function lose_to(lock)
  kill_holder(lock)
  local B = other_process()
  local ok, err = B.acquire()
  assert_true(ok, err)
  return B
end

--- Paths under `dir` whose names start with `prefix`.
local function entries(dir, prefix)
  local out = {}
  for _, e in ipairs(Fs.list_dir(dir)) do
    if e.name:sub(1, #prefix) == prefix then
      out[#out + 1] = e.path
    end
  end
  return out
end

T.test("the staging sweep fences each removal (review 4)", function()
  -- A former owner that listed the root before losing the lock must not go on to delete the
  -- staging directories of the new owner.
  local root, lock = lock_setup("sweep")
  Config.plugins = {}
  for i = 1, 3 do
    Fs.mkdir_p(Util.join(root, ".staging-p" .. i .. "-1-1"))
  end
  local B
  local unpatch = patch(Fs, "rm_rf", function(orig, path)
    local ok, err = orig(path)
    if not B and Util.basename(path):sub(1, 9) == ".staging-" then
      B = lose_to(lock)
    end
    return ok, err
  end)
  local Manage = require("clutch.manage")
  local pok, perr = pcall(Manage.install)
  unpatch()
  assert_true(B, "the loss was staged")
  assert_true(not pok and tostring(perr):find(Oplock.LOST, 1, true), tostring(perr))
  assert_eq(#entries(root, ".staging-"), 2, "only the directory removed before the loss is gone")
  B.release()
end)

T.test("self-update recovery fences each removal and its rename (review 4)", function()
  local root, lock = lock_setup("recover")
  local Me = require("clutch.manage.me")
  local live = Me.live_dir()
  Fs.mkdir_p(live)
  for i = 1, 3 do
    Fs.mkdir_p(Util.join(root, Me.OLD_PREFIX .. i .. "-1"))
  end
  assert_true(Oplock.acquire())
  local B
  local unpatch = patch(Fs, "rm_rf", function(orig, path)
    local ok, err = orig(path)
    if not B and Util.basename(path):sub(1, #Me.OLD_PREFIX) == Me.OLD_PREFIX then
      B = lose_to(lock)
    end
    return ok, err
  end)
  local pok, perr = pcall(Me.recover)
  unpatch()
  assert_true(B, "the loss was staged")
  assert_true(not pok and tostring(perr):find(Oplock.LOST, 1, true), tostring(perr))
  assert_eq(#entries(root, Me.OLD_PREFIX), 2, "only the directory removed before the loss is gone")
  B.release()
  Oplock.release()

  -- A new owner is mid-swap (its live checkout renamed aside): a former owner must not rename
  -- the aside directory back.
  assert_true(Oplock.acquire())
  Fs.rm_rf(live)
  B = lose_to(lock)
  pok, perr = pcall(Me.recover)
  assert_true(not pok and tostring(perr):find(Oplock.LOST, 1, true), tostring(perr))
  assert_true(not Fs.exists(live), "nothing was renamed into the live path")
  B.release()
  Oplock.release()
end)

T.test("promote fences removing the old install marker (review 4)", function()
  lock_setup("promote")
  local base = Util.join(T.tmp, "promote")
  local repo = T.make_repo("promote", "promplug")
  local opts = T.options(base)
  clutch.setup({ { url = repo.url, name = "promplug" } }, opts)
  local dir = Util.join(opts.root, "promplug")
  local marker = dir .. ".cloning"
  Fs.write_file(marker, "")
  local B
  local unpatch = patch(Fs, "rename_noreplace", function(orig, from, to)
    local ok, err = orig(from, to)
    if not B and to == dir then
      B = lose_to(Oplock.path())
    end
    return ok, err
  end)
  local Manage = require("clutch.manage")
  local pok, perr = pcall(Manage.install)
  unpatch()
  assert_true(B, "the loss was staged")
  assert_true(not pok and tostring(perr):find(Oplock.LOST, 1, true), tostring(perr))
  assert_true(Fs.exists(marker), "the former owner removed nothing after the loss")
  B.release()
end)

-- Rex can stop an action without unwinding its Lua stack, so with_lock never releases. Staged
-- here with a coroutine that yields inside with_lock and is resumed only later; its helper is
-- killed, as Rex kills what a stopped action started. GopherLua can't yield across with_lock's
-- pcall, so under Rex this runs only in tests/action_timeout_spec.lua, with a real action on a
-- scratch server.
local test_interrupted = type(rex) == "table"
    and function(name, _fn)
      io.stderr:write(
        "  SKIP  " .. name .. ": GopherLua can't yield across pcall (see tests/action_timeout_spec.lua)\n"
      )
    end
  or T.test
test_interrupted("a with_lock call that never returned doesn't poison the next one (review 4)", function()
  local _, lock = lock_setup("interrupted")
  local after
  local co = coroutine.create(function()
    return Oplock.with_lock(function()
      coroutine.yield("holding")
      after = "resumed"
      Oplock.ensure()
      ---@diagnostic disable-next-line: missing-return -- on_busy gives with_lock's result a type; this fn never returns
      after = "changed something"
    end, function(err)
      return "busy: " .. err
    end)
  end)
  local ok, state = coroutine.resume(co)
  assert_true(ok and state == "holding", tostring(state))
  kill_holder(lock)
  -- The next operation, from another invocation, takes the lock anew.
  local res = Oplock.with_lock(function()
    assert_true(Oplock.ensure(), "the new hold is ours")
    return "acquired"
  end, function(err)
    return "busy: " .. err
  end)
  assert_eq(res, "acquired")
  assert_eq(Oplock.held(), false, "and released it")
  -- The interrupted operation resumes while yet another operation holds the lock: it stops.
  local B = other_process()
  assert_true(B.acquire())
  local rok, rerr = coroutine.resume(co)
  assert_true(not rok and tostring(rerr):find(Oplock.LOST, 1, true), tostring(rerr))
  assert_eq(after, "resumed", "it stopped at its fence")
  assert_true(B.ensure(), "B's lock is untouched")
  B.release()
  -- Even with the lock free, a resumed retired operation can't re-enter or start a nested one.
  local co2 = coroutine.create(function()
    return Oplock.with_lock(function()
      coroutine.yield("holding")
      return Oplock.with_lock(function()
        return "nested"
      end, function(err)
        return "busy: " .. err
      end)
    end, function(err)
      return "busy: " .. err
    end)
  end)
  ok, state = coroutine.resume(co2)
  assert_true(ok and state == "holding", tostring(state))
  kill_holder(lock)
  assert_eq(
    Oplock.with_lock(function()
      return "again"
    end, function(err)
      return err
    end),
    "again"
  )
  rok, rerr = coroutine.resume(co2)
  assert_true(not rok and tostring(rerr):find(Oplock.LOST, 1, true), tostring(rerr))
end)

-- Outside Rex the holder can't tell cheaply whether its helper runs, and that unknown used to
-- count as dead: a second caller retired a live hold and took the lock (review 5).
test_interrupted("a with_lock call that yielded while its helper still holds the lock keeps it (review 5)", function()
  lock_setup("yielded")
  local co = coroutine.create(function()
    return Oplock.with_lock(function()
      coroutine.yield("holding")
      assert_true(Oplock.ensure(), "still ours after the other caller")
      return "finished"
    end, function(err)
      return "busy: " .. err
    end)
  end)
  local ok, state = coroutine.resume(co)
  assert_true(ok and state == "holding", tostring(state))
  local res = Oplock.with_lock(function()
    return "acquired"
  end, function(err)
    return "busy: " .. err
  end)
  assert_true(tostring(res):find("^busy: Another clutch.rex operation"), tostring(res))
  local rok, rres = coroutine.resume(co)
  assert_true(rok and rres == "finished", tostring(rres))
  assert_eq(Oplock.held(), false, "released when it finished")
  local C = other_process()
  assert_true(C.acquire(), "and free for others")
  C.release()
end)

test_interrupted("a with_lock call that yielded keeps its lock when the probe fails", function()
  local _, lock = lock_setup("yielded_unknown")
  local co = coroutine.create(function()
    return Oplock.with_lock(function()
      coroutine.yield("holding")
      assert_true(Oplock.ensure(), "still ours after the other caller")
      return "finished"
    end, function(err)
      return "busy: " .. err
    end)
  end)
  local ok, state = coroutine.resume(co)
  assert_true(ok and state == "holding", tostring(state))
  local restore = require("helpers.oplock").unreadable(lock)
  local tried, res = pcall(Oplock.with_lock, function()
    return "acquired"
  end, function(err)
    return "busy: " .. err
  end)
  restore()
  assert_true(tried and tostring(res):find("^busy: Could not tell whether another clutch.rex operation"), tostring(res))
  local rok, rres = coroutine.resume(co)
  assert_true(rok and rres == "finished", tostring(rres))
  assert_eq(Oplock.held(), false, "released when it finished")
end)

T.test("re-entry belongs to the with_lock call: nested operations still re-enter", function()
  lock_setup("nested")
  local depth_ok = Oplock.with_lock(function()
    return Oplock.with_lock(function()
      return Oplock.ensure() == true and Oplock.held() == false
    end, function()
      return false
    end)
  end, function()
    return false
  end)
  assert_true(depth_ok, "a nested with_lock re-enters the outer hold")
  local C = other_process()
  assert_true(C.acquire(), "and everything was released")
  C.release()
end)

T.finish()
