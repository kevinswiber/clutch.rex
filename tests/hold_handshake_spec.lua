-- `Process.hold` outside Rex: the handshake that hands the helper's answer back through a FIFO
-- (decision 25). A reader that starts reading late still gets the answer, and the deadline holds
-- whatever happens to the FIFO's directory. Inside Rex, `rex.exec.start` holds the helper instead,
-- so every test here is skipped there.
--
--   tests/run.sh luajit tests/hold_handshake_spec.lua
--   lua5.4 tests/hold_handshake_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Oplock = require("clutch.manage.oplock")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("hold_handshake")

io.stderr:write("Running clutch.rex hold handshake tests in " .. _VERSION .. "...\n")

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
    "sh",
    interpreter(),
    script,
    out,
    tostring(bound * 10),
    tmpdir or "",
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
  local printed, err = run_late_reader(
    "late_busy_child",
    table.concat({
      "local Config = require('clutch.core.config')",
      ("Config.options.root = %q"):format(root),
      "local Oplock = require('clutch.manage.oplock')",
      "Process._before_hold_read = function() delay(0.25) end",
      "local t0 = os.time()",
      "local ok, err = Oplock.acquire()",
      "print(tostring(ok) .. ' ' .. tostring(err) .. ' after ' .. (os.time() - t0))",
    }, "\n"),
    20
  )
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
  local printed, err = run_late_reader(
    "late_deadline_child",
    table.concat({
      "Process._before_hold_read = function() delay(2.5) end",
      "local line, holder, why = Process.hold({ '/bin/sh', '-c', 'echo busy; exit 75' }, 1)",
      "print('busy: ' .. tostring(line) .. ' ' .. tostring(holder) .. ' ' .. tostring(why))",
      "line, holder, why = Process.hold({ '/bin/sh', '-c', 'echo $$ >\"$1\"; exec sleep 30', 'sh', " .. ("%q"):format(
        pidfile
      ) .. " }, 1)",
      "print('silent: ' .. tostring(line) .. ' ' .. tostring(holder) .. ' ' .. tostring(why))",
    }, "\n"),
    15,
    tmpdir
  )
  assert_true(printed, err)
  assert_true(printed:find("busy: busy nil nil", 1, true), "the real answer, however late: " .. printed)
  assert_true(printed:find("silent: nil nil Timed out", 1, true), "a helper that never answers times out: " .. printed)
  local pid = Util.trim(Fs.read_file(pidfile) or "")
  assert_true(pid:match("^%d+$"), "the silent helper started")
  assert_true(
    eventually(3, function()
      return not alive(pid)
    end),
    "and was stopped"
  )
  local left = Process.exec({ "/bin/sh", "-c", 'ls -A "$1"', "sh", tmpdir }, { timeout = 5 })
  assert_eq(Util.trim(left.stdout), "", "no FIFO directory left")
end)

test_plain("an owner that exits before it reads leaves no helper or FIFO directory (review 6)", function()
  local base = Util.join(T.tmp, "late_exit")
  local tmpdir = Util.join(base, "tmp dir")
  Fs.mkdir_p(tmpdir)
  local pidfile = Util.join(base, "helper.pid")
  local donefile = Util.join(T.tmp, "exit_child", "child.out.done")
  local printed, err = run_late_reader(
    "exit_child",
    table.concat({
      ("Process._before_hold_read = function() local d = io.open(%q, 'w'); d:close(); os.exit(0) end"):format(donefile),
      "Process.hold({ '/bin/sh', '-c', 'echo $$ >\"$1\"; echo ok; exec cat', 'sh', "
        .. ("%q"):format(pidfile)
        .. " }, 1)",
    }, "\n"),
    15,
    tmpdir
  )
  assert_true(printed, err)
  assert_true(
    eventually(5, function()
      return Util.trim(Fs.read_file(pidfile) or ""):match("^%d+$") ~= nil
    end),
    "the helper started"
  )
  local pid = Util.trim(Fs.read_file(pidfile) or "")
  assert_true(
    eventually(5, function()
      return not alive(pid)
    end),
    "the helper stopped once its owner was gone"
  )
  assert_true(
    eventually(5, function()
      local left = Process.exec({ "/bin/sh", "-c", 'ls -A "$1"', "sh", tmpdir }, { timeout = 5 })
      return Util.trim(left.stdout) == ""
    end),
    "no FIFO directory left"
  )
end)

test_plain("the timeout arrives even when the FIFO directory turns read-only (review 7)", function()
  local base = Util.join(T.tmp, "readonly_dir")
  local tmpdir = Util.join(base, "tmp dir")
  Fs.mkdir_p(tmpdir)
  local pidfile = Util.join(base, "silent.pid")
  local printed, err = run_late_reader(
    "readonly_child",
    table.concat({
      -- Once the wrapper has made its FIFOs, take write permission away from the directory.
      "Process._before_hold_read = function()",
      "  for _ = 1, 50 do",
      "    local res = Process.exec({ '/bin/sh', '-c',",
      '      \'for d in "$TMPDIR"/clutch-hold.*; do [ -p "$d/out" ] && chmod a-w "$d" && exit 0; done; exit 1\' })',
      "    if res and res.ok then return end",
      "    delay(0.1)",
      "  end",
      "  error('the wrapper never made its FIFOs')",
      "end",
      "local t0 = os.time()",
      "local line, holder, why = Process.hold({ '/bin/sh', '-c', 'echo $$ >\"$1\"; exec sleep 30', 'sh', "
        .. ("%q"):format(pidfile)
        .. " }, 1)",
      "print('silent: ' .. tostring(line) .. ' ' .. tostring(holder) .. ' ' .. tostring(why) .. ' after ' .. (os.time() - t0))",
    }, "\n"),
    10,
    tmpdir
  )
  -- Give the directory back its write permission so it can be cleaned up.
  Process.exec({ "/bin/sh", "-c", 'chmod -R u+w "$1"; rm -rf "$1"/clutch-hold.*', "sh", tmpdir }, { timeout = 5 })
  assert_true(printed, err)
  assert_true(printed:find("silent: nil nil Timed out", 1, true), "the hold timed out: " .. printed)
  local took = tonumber(printed:match("after (%d+)"))
  assert_true(took and took <= 3, "within the deadline and a margin: " .. printed)
  local pid = Util.trim(Fs.read_file(pidfile) or "")
  assert_true(pid:match("^%d+$"), "the silent helper started")
  assert_true(
    eventually(3, function()
      return not alive(pid)
    end),
    "and was stopped"
  )
end)

T.finish()
