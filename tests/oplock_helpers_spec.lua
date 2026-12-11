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

---------------------------------------------------------------------------
-- Process.hold outside Rex (review 4). Inside Rex, `rex.exec.start` holds the helper instead.
---------------------------------------------------------------------------

--- This interpreter, to start another Lua process with.
local function interpreter()
  return arg and arg[-1]
end

local function alive(pid)
  local res = Process.exec({ "/bin/kill", "-0", tostring(pid) }, { timeout = 5 })
  return res and res.ok
end

--- Wait up to `seconds` for `fn()` to be true.
local function eventually(seconds, fn)
  local deadline = os.time() + seconds
  while os.time() <= deadline do
    if fn() then
      return true
    end
    Process.exec({ "sleep", "0.2" }, { timeout = 5 })
  end
  return fn()
end

local plain = type(rex) ~= "table"
local function test_plain(name, fn)
  if plain then
    T.test(name, fn)
  else
    io.stderr:write("  SKIP  " .. name .. ": plain Lua only (inside Rex, rex.exec.start holds the helper)\n")
  end
end

test_plain("the lock goes when its owner exits, even if a child inherited the helper's input", function()
  local lock = lock_setup("owner_exit")
  local root = Util.dirname(lock)
  local base = Util.dirname(root)
  local owner = Util.join(base, "owner.lua")
  local pidfile = Util.join(base, "child.pid")
  -- The owner takes the lock, starts a child that inherits all its descriptors (os.execute),
  -- and exits without releasing.
  Fs.write_file(
    owner,
    table.concat({
      ("package.path = %q .. package.path"):format(root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;"),
      "local Config = require('clutch.core.config')",
      ("Config.options.root = %q"):format(root),
      "local Oplock = require('clutch.manage.oplock')",
      "assert(Oplock.acquire())",
      ("os.execute(%q)"):format("sleep 120 >/dev/null 2>&1 & echo $! >'" .. pidfile .. "'"),
      "os.exit(0)",
      "",
    }, "\n")
  )
  -- The owner's output goes to a file, not to a pipe this process reads to the end, so a
  -- process that outlives the owner holding its standard output can't stall this run.
  local out = Util.join(base, "owner.out")
  local res = Process.exec({
    "/bin/sh", "-c", '"$1" "$2" >"$3" 2>&1 </dev/null', "sh", interpreter(), owner, out,
  }, { timeout = 30 })
  assert_true(res and res.ok, Util.inspect(res) .. (Fs.read_file(out) or ""))
  local child = Util.trim(Fs.read_file(pidfile) or "")
  assert_true(child:match("^%d+$") and alive(child), "the inheriting child runs: " .. child)
  local ok = eventually(5, function()
    return not Oplock.held()
  end)
  Process.exec({ "/bin/kill", child }, { timeout = 5 })
  assert_true(ok, "the lock is released once its owner is gone, while the child still runs")
end)

test_plain("release is bounded even while a child holds the helper's input (review 5)", function()
  local lock = lock_setup("release_child")
  local base = Util.dirname(Util.dirname(lock))
  local pidfile = Util.join(base, "child.pid")
  assert_true(Oplock.acquire())
  -- The child inherits this process's end of the helper's pipe and keeps it for 20 seconds.
  os.execute("sleep 20 >/dev/null 2>&1 & echo $! >'" .. pidfile .. "'")
  local child = Util.trim(Fs.read_file(pidfile) or "")
  assert_true(child:match("^%d+$") and alive(child), "the inheriting child runs: " .. child)
  local t0 = os.time()
  Oplock.release()
  local took = os.time() - t0
  local free = not Oplock.held()
  local child_alive = alive(child)
  Process.exec({ "/bin/kill", child }, { timeout = 5 })
  assert_true(took <= 3, "release returned after " .. took .. "s")
  assert_true(free, "the lock is free after release")
  assert_true(child_alive, "the unrelated child was left alone")
end)

test_plain("a TMPDIR whose name has spaces works (review 5)", function()
  local lock = lock_setup("tmpdir_space")
  local root = Util.dirname(lock)
  local base = Util.dirname(root)
  local tmpdir = Util.join(base, "tmp dir  with spaces")
  Fs.mkdir_p(tmpdir)
  local script = Util.join(base, "spaced.lua")
  Fs.write_file(
    script,
    table.concat({
      ("package.path = %q .. package.path"):format(root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;"),
      "local Config = require('clutch.core.config')",
      ("Config.options.root = %q"):format(root),
      "local Oplock = require('clutch.manage.oplock')",
      "local ok, err = Oplock.acquire()",
      "if not ok then io.stderr:write(tostring(err), '\\n'); os.exit(1) end",
      "assert(Oplock.ensure())",
      "Oplock.release()",
      "os.exit(0)",
      "",
    }, "\n")
  )
  local out = Util.join(base, "spaced.out")
  local res = Process.exec({
    "/bin/sh", "-c", 'TMPDIR="$1" "$2" "$3" >"$4" 2>&1 </dev/null', "sh", tmpdir, interpreter(), script, out,
  }, { timeout = 30 })
  assert_true(res and res.ok, "acquire with TMPDIR=" .. tmpdir .. ": " .. tostring(Fs.read_file(out)))
  assert_eq(Oplock.held(), false, "released")
  local left = Process.exec({ "/bin/sh", "-c", 'ls -A "$1"', "sh", tmpdir }, { timeout = 5 })
  assert_eq(Util.trim(left.stdout), "", "nothing left in TMPDIR")
end)

test_plain("waiting for a helper's first line is bounded, and a helper that never answers is stopped", function()
  local base = Util.join(T.tmp, "hold_hang")
  Fs.mkdir_p(base)
  local pidfile = Util.join(base, "helper.pid")
  local t0 = os.time()
  local line, holder, err = Process.hold({ "/bin/sh", "-c", 'echo $$ >"$1"; exec sleep 20', "sh", pidfile }, 1)
  local took = os.time() - t0
  assert_eq(line, nil)
  assert_eq(holder, nil)
  assert_true(tostring(err):find("Timed out", 1, true), tostring(err))
  assert_true(took <= 4, "returned after " .. took .. "s")
  local pid = Util.trim(Fs.read_file(pidfile) or "")
  assert_true(pid:match("^%d+$"), "the helper started")
  assert_true(not alive(pid), "and was stopped")
end)

test_plain("a helper that exits without a line is reported at once", function()
  local t0 = os.time()
  local line, holder, err = Process.hold({ "/bin/sh", "-c", "exit 3" }, 10)
  assert_eq(line, nil)
  assert_eq(holder, nil)
  assert_true(tostring(err):find("without output", 1, true), tostring(err))
  assert_true(os.time() - t0 <= 2, "not after the timeout")
  local busy = Process.hold({ "/bin/sh", "-c", "echo busy; exit 75" }, 10)
  assert_eq(busy, "busy", "a helper's refusal is passed on")
end)

-- A reader that starts reading late (review 6). The child process delays its read through
-- `Process._before_hold_read`; it runs under a bound of its own, so a reader that blocks forever
-- fails the test instead of hanging the suite.

--- Run Lua `body` in a separate interpreter (with TMPDIR=`tmpdir` when given) and return what it
--- printed, or nil and "hung" if it didn't finish within `bound` seconds (it is then killed).
local function run_late_reader(name, body, bound, tmpdir)
  local base = Util.join(T.tmp, name)
  Fs.mkdir_p(base)
  local script = Util.join(base, "child.lua")
  local out = Util.join(base, "child.out")
  Fs.write_file(
    script,
    table.concat({
      ("package.path = %q .. package.path"):format(root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;"),
      "local Process = require('clutch.core.process')",
      "local function delay(s) Process.exec({ 'sleep', tostring(s) }) end",
      body,
      ("local done = assert(io.open(%q, 'w')); done:close()"):format(out .. ".done"),
      "",
    }, "\n")
  )
  local res = Process.exec({
    "/bin/sh",
    "-c",
    [[
if [ -n "$5" ]; then TMPDIR=$5; export TMPDIR; fi
"$1" "$2" >"$3" 2>&1 </dev/null &
p=$!
i=0
while [ ! -e "$3.done" ] && [ "$i" -lt "$4" ]; do sleep 0.1; i=$((i + 1)); done
if [ -e "$3.done" ]; then wait "$p"; else kill -KILL "$p" 2>/dev/null; echo hung; fi
]],
    "sh", interpreter(), script, out, tostring(bound * 10), tmpdir or "",
  }, { timeout = bound + 5 })
  local printed = Fs.read_file(out) or ""
  if res and res.stdout:find("hung", 1, true) then
    return nil, "hung after " .. bound .. "s; printed: " .. printed
  end
  return printed
end

test_plain("a reader 250 ms late still gets `busy` for a held lock (review 6)", function()
  local lock = lock_setup("late_busy")
  local root = Util.dirname(lock)
  assert_true(Oplock.acquire())
  local printed, err = run_late_reader("late_busy_child", table.concat({
    "local Config = require('clutch.core.config')",
    ("Config.options.root = %q"):format(root),
    "local Oplock = require('clutch.manage.oplock')",
    "Process._before_hold_read = function() delay(0.25) end",
    "local t0 = os.time()",
    "local ok, err = Oplock.acquire()",
    "print(tostring(ok) .. ' ' .. tostring(err) .. ' after ' .. (os.time() - t0))",
  }, "\n"), 20)
  Oplock.release()
  assert_true(printed, err)
  assert_true(printed:find("Another clutch.rex operation", 1, true), printed)
  local took = tonumber(printed:match("after (%d+)"))
  assert_true(took and took <= 3, "answered at once: " .. printed)
end)

test_plain("a reader late past the deadline returns the answer, or `timeout`, never hangs (review 6)", function()
  local base = Util.join(T.tmp, "late_deadline")
  local tmpdir = Util.join(base, "tmp dir")
  Fs.mkdir_p(tmpdir)
  local pidfile = Util.join(base, "silent.pid")
  local printed, err = run_late_reader("late_deadline_child", table.concat({
    "Process._before_hold_read = function() delay(2.5) end",
    "local line, holder, why = Process.hold({ '/bin/sh', '-c', 'echo busy; exit 75' }, 1)",
    "print('busy: ' .. tostring(line) .. ' ' .. tostring(holder) .. ' ' .. tostring(why))",
    "line, holder, why = Process.hold({ '/bin/sh', '-c', 'echo $$ >\"$1\"; exec sleep 30', 'sh', "
      .. ("%q"):format(pidfile)
      .. " }, 1)",
    "print('silent: ' .. tostring(line) .. ' ' .. tostring(holder) .. ' ' .. tostring(why))",
  }, "\n"), 15, tmpdir)
  assert_true(printed, err)
  assert_true(printed:find("busy: busy nil nil", 1, true), "the real answer, however late: " .. printed)
  assert_true(printed:find("silent: nil nil Timed out", 1, true), "a helper that never answers times out: " .. printed)
  local pid = Util.trim(Fs.read_file(pidfile) or "")
  assert_true(pid:match("^%d+$"), "the silent helper started")
  assert_true(eventually(3, function()
    return not alive(pid)
  end), "and was stopped")
  local left = Process.exec({ "/bin/sh", "-c", 'ls -A "$1"', "sh", tmpdir }, { timeout = 5 })
  assert_eq(Util.trim(left.stdout), "", "no FIFO directory left")
end)

test_plain("an owner that exits before it reads leaves no helper or FIFO directory (review 6)", function()
  local base = Util.join(T.tmp, "late_exit")
  local tmpdir = Util.join(base, "tmp dir")
  Fs.mkdir_p(tmpdir)
  local pidfile = Util.join(base, "helper.pid")
  local donefile = Util.join(T.tmp, "exit_child", "child.out.done")
  local printed, err = run_late_reader("exit_child", table.concat({
    ("Process._before_hold_read = function() local d = io.open(%q, 'w'); d:close(); os.exit(0) end"):format(donefile),
    "Process.hold({ '/bin/sh', '-c', 'echo $$ >\"$1\"; echo ok; exec cat', 'sh', " .. ("%q"):format(pidfile) .. " }, 1)",
  }, "\n"), 15, tmpdir)
  assert_true(printed, err)
  assert_true(eventually(5, function()
    return Util.trim(Fs.read_file(pidfile) or ""):match("^%d+$") ~= nil
  end), "the helper started")
  local pid = Util.trim(Fs.read_file(pidfile) or "")
  assert_true(eventually(5, function()
    return not alive(pid)
  end), "the helper stopped once its owner was gone")
  assert_true(eventually(5, function()
    local left = Process.exec({ "/bin/sh", "-c", 'ls -A "$1"', "sh", tmpdir }, { timeout = 5 })
    return Util.trim(left.stdout) == ""
  end), "no FIFO directory left")
end)

T.finish()
