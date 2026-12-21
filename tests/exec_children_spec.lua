-- Rex ends what a command started, not only the command: when `rex.exec` times out, on
-- `handle:kill()`, and when the action that started it ends. Rex 1.0.1 and 1.1.0-preview.1 end
-- only the command. On Windows clutch.rex puts the native helper's `exec` in front of a command
-- because of that (docs/decisions.md 41). This is about Rex alone: nothing here goes through
-- `clutch.core.process` or a helper but the test's own tools.
--
--   tests/run.sh rex tests/exec_children_spec.lua
--   python tests/run-windows.py exec_children_spec.lua
--
-- The commands run in actions of a scratch server, since that is what the fix covers and where
-- clutch.rex uses the prefix. On macOS a `rex do` script of Rex 1.1.0-preview.2 still leaves the
-- children running, so calling `rex.exec` from this file would test something else.
--
-- A Rex older than the fix is skipped. CLUTCH_TEST_EXEC_CHILDREN=1 runs the tests there too, and
-- they fail.

local script_path = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("\\", "/")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local Win = require("clutch.core.win")
local Server = require("helpers.server")
local T = require("helpers.build").new("exec_children")
require("helpers.native").off()

io.stderr:write("Running clutch.rex exec children tests in " .. _VERSION .. "...\n")

local assert_true = T.assert_true

-- Rex 1.1.0-preview.2 (API revision 64) is the first with the fix. Nothing in Rex's Lua tells
-- the two behaviors apart but the behavior itself, and a test that skips when children survive
-- could never fail. So the version decides whether this runs, and the children whether it
-- passes. The API revision stands for the version: a preview and a snapshot of the same build
-- have different version strings (docs/decisions.md 44).
local FIXED = 64

local WINDOWS = os.getenv("SystemRoot") or "C:\\Windows"

--- How long the child runs when nothing ends it, in seconds: longer than this file takes, and
--- short enough that one nobody could end is soon gone.
local CHILD_SECONDS = 60
--- How long Rex may take to end a child, and how late a call may come back from its timeout.
local GRACE = 3
local LATE = 5
--- The timeouts to try. The child has to be running before the timeout, and Windows PowerShell
--- can be slow to start: the longer one is only for when it wasn't.
local TIMEOUTS = Platform.windows and { 5, 20 } or { 1, 10 }

--- A command that starts one child, waits for it, and leaves it the command's output. The
--- child's process ID goes to the file `CLUTCH_CHILD` names, with a newline.
---@return string[] argv
---@return table<string, string> env
local function command()
  if not Platform.windows then
    return { "/bin/sh", "-c", ('sleep %d & echo $! >"$CLUTCH_CHILD"; wait'):format(CHILD_SECONDS) }, {}
  end
  -- `cmd` can't tell the ID of what it starts, so the child is a program that knows its own.
  local script = ("[IO.File]::WriteAllText($env:CLUTCH_CHILD, [string]$PID + [char]10); Start-Sleep %d"):format(
    CHILD_SECONDS
  )
  local argv, env = Win.command("!PS! -NoProfile -NonInteractive -Command !SCRIPT!", {
    PS = WINDOWS .. "\\System32\\WindowsPowerShell\\v1.0\\powershell.exe",
  }, { values = { SCRIPT = assert(Win.arg(script)) } })
  ---@cast env table<string, string>
  return assert(argv), env
end

--- The file the child of case `name` writes its process ID to.
local function child_file(name)
  return Util.join(T.tmp, name .. ".pid")
end

--- The server's config: one action for each way a command can end.
local function write_config()
  local argv, env = command()
  local words, settings = {}, {}
  for i, word in ipairs(argv) do
    words[i] = ("%q"):format(word)
  end
  for name, value in pairs(env) do
    settings[#settings + 1] = ("[%q] = %q"):format(name, value)
  end
  local path = Util.join(T.tmp, "init.lua")
  assert(Fs.write_file(
    path,
    table.concat({
      "local argv = { " .. table.concat(words, ", ") .. " }",
      "local function options(file, more)",
      "  local env = { " .. table.concat(settings, ", ") .. " }",
      "  env.CLUTCH_CHILD = file",
      "  more.env = env",
      "  return more",
      "end",
      -- Rex 1.0.1 has no `rex.sleep` here, so the wait is one for the command.
      "local function start(file)",
      "  local handle = assert(rex.exec.start(argv, options(file, {})))",
      "  for _ = 1, 200 do",
      "    local f = io.open(file, 'r')",
      "    local text = f and f:read('*a') or ''",
      "    if f then f:close() end",
      "    if text:find('^%d+\\n') then return handle end",
      "    local res = handle:wait(0.1)",
      "    if res then error('the command ended by itself: ' .. res.code .. ' ' .. res.stderr, 0) end",
      "  end",
      "  error('the child did not start', 0)",
      "end",
      "local function action(name, run)",
      "  rex.action({ name = name, title = name, run = function(_, args) return run(args) end })",
      "end",
      "action('timeout', function(args)",
      "  local t0 = os.clock()", -- real time in GopherLua
      "  local res, err = rex.exec(argv, options(args.file, { timeout = args.seconds }))",
      "  res = res or { stderr = tostring(err) }",
      "  return { seconds = os.clock() - t0, timed_out = res.timed_out, stderr = res.stderr }",
      "end)",
      "action('kill', function(args)",
      "  local handle = start(args.file)",
      "  handle:kill()",
      "  return { ended = handle:wait(10) ~= nil }",
      "end)",
      "action('finish', function(args)",
      "  start(args.file)",
      "  return {}",
      "end)",
      "action('detach', function(args)",
      "  assert(rex.exec.start(argv, options(args.file, { detach = true, stdout = false, stderr = false })))",
      "  return {}",
      "end)",
      "",
    }, "\n")
  ))
  return path
end

--- The process ID of the child of case `name`, once it has written it, or nil after `seconds`.
---@return string?
local function child_of(name, seconds)
  local stop = os.time() + seconds
  repeat
    local pid = (Fs.read_file(child_file(name)) or ""):match("^(%d+)\n")
    if pid then
      return pid
    end
    Server.pause(0.05)
  until os.time() > stop
  return nil
end

--- Whether the child `pid` is running, or nil when that can't be told. Windows soon gives an ID
--- to another process, so there only a PowerShell counts, here and in `kill`.
---@return boolean?
local function running(pid)
  if Platform.windows then
    local res = Process.exec({
      WINDOWS .. "\\System32\\tasklist.exe",
      "/FI",
      "PID eq " .. pid,
      "/FI",
      "IMAGENAME eq powershell.exe",
      "/FO",
      "CSV",
      "/NH",
    }, { timeout = 10 })
    if res and res.ok then
      return res.stdout:find('"' .. pid .. '"', 1, true) ~= nil
    end
    return nil
  end
  local res = Process.exec(
    { "/bin/sh", "-c", 'kill -0 "$1" 2>/dev/null && echo yes || echo no', "sh", pid },
    { timeout = 5 }
  )
  if res and res.ok then
    return Util.trim(res.stdout) == "yes"
  end
  return nil
end

--- Wait up to `GRACE` seconds for the child `pid` to be gone. Raises when that can't be told.
---@return boolean
local function gone(pid)
  local stop = os.time() + GRACE
  while true do
    local state = running(pid)
    if state == false then
      return true
    end
    if os.time() > stop then
      assert(state ~= nil, "can't tell whether child " .. pid .. " is running")
      return false
    end
    Server.pause(0.05)
  end
end

--- End a child that outlived its command, by the ID it wrote. Its command waits for it, so that
--- ends too.
local function kill(pid)
  if Platform.windows then
    Process.exec({
      WINDOWS .. "\\System32\\taskkill.exe",
      "/F",
      "/FI",
      "PID eq " .. pid,
      "/FI",
      "IMAGENAME eq powershell.exe",
    }, { timeout = 10 })
  else
    Process.exec({ "/bin/sh", "-c", 'kill -9 "$1"', "sh", pid }, { timeout = 5 })
  end
end

local function note(text)
  io.stderr:write("        " .. text .. "\n")
end

--- The Rex the scratch server will be: what it is called, and its API revision.
local function version_of(rex_bin)
  local res = assert(Process.exec({ rex_bin, "version", "--json" }, { timeout = 20 }))
  local version = Util.json_decode(res.stdout)
  assert(type(version) == "table" and tonumber(version.api_revision), "rex version: " .. res.stdout .. res.stderr)
  return ("Rex %s (API revision %d) on %s"):format(version.rex_version, version.api_revision, version.platform),
    version.api_revision
end

local function run_cases(server, name)
  -- The cases whose child isn't known to be gone.
  local left = {}

  --- Run `action` for case `case` and return its child's ID, its result and what the CLI said.
  local function run(action, case, seconds, timeout)
    left[case] = true
    local fields = Util.json_encode({ file = child_file(case), seconds = seconds })
    local result, text = server.action(action, { timeout = timeout, fields = ',"args":' .. fields })
    return child_of(case, action == "detach" and 20 or 0), result, text
  end

  --- Fail when the child of case `case` is still there, and end it.
  local function check(case, pid, when)
    if gone(pid) then
      left[case] = nil
      note(("%s, its child %s is gone"):format(when, pid))
      return
    end
    kill(pid)
    error(("CHILD SURVIVED: %s, its child %s was still running. %s ended only the command."):format(when, pid, name), 0)
  end

  -- Started first and looked at last. It also shows that a child that is there is seen.
  local detached, _, detach_text = run("detach", "detach", nil, 20)

  T.test("handle:kill() ends the command's child", function()
    local pid, result, text = run("kill", "kill", nil, 30)
    assert_true(pid, "the child did not start: " .. text)
    check("kill", pid, "after kill() on a command")
    assert_true(result and result.ended, "the command did not end within 10 seconds of kill(): " .. text)
  end)

  T.test("the end of an action ends the child of a command it started", function()
    local pid, _, text = run("finish", "finish", nil, 30)
    assert_true(pid, "the child did not start: " .. text)
    check("finish", pid, "after the action that started a command")
  end)

  T.test("a rex.exec timeout ends the command's child, which holds its output", function()
    local pid, result, text, seconds
    for _, limit in ipairs(TIMEOUTS) do
      seconds = limit
      pid, result, text = run("timeout", "timeout" .. limit, limit, limit + LATE)
      if pid then
        break
      end
    end
    assert_true(pid, ("the child did not start within %d seconds: %s"):format(seconds, text))
    local when = result and ("a %d second timeout came back after %.1f"):format(seconds, result.seconds)
      or ("rex.exec did not return within %d seconds of its %d second timeout"):format(LATE, seconds)
    check("timeout" .. seconds, pid, when)
    assert_true(result and result.timed_out == true, when .. ": " .. text)
  end)

  T.test("a detached command and its child outlive the action", function()
    assert_true(detached, "the child did not start: " .. detach_text)
    assert_true(running(detached), "the detached command's child is gone")
    kill(detached)
    assert_true(gone(detached), ("could not end child %s"):format(detached))
    left.detach = nil
    note(("the detached command's child %s was still running, and is ended now"):format(detached))
  end)

  -- A test that failed on the way may have left its child.
  for case in pairs(left) do
    local pid = child_of(case, 0)
    if pid and running(pid) ~= false then
      kill(pid)
    end
  end
end

local rex_bin, why_not = Server.find_rex({ inside = true })
if not rex_bin then
  io.stderr:write("  SKIP  exec children: " .. why_not .. "\n")
else
  local name, revision = version_of(rex_bin)
  if revision < FIXED and os.getenv("CLUTCH_TEST_EXEC_CHILDREN") ~= "1" then
    io.stderr:write(
      ("  SKIP  exec children: %s is older than the fix (Rex 1.1.0-preview.2, API revision %d)\n"):format(name, FIXED)
    )
  else
    note("the server is " .. name)
    T.test("a scratch server runs the commands", function()
      Server.with({ rex = rex_bin, base = T.tmp, config = write_config() }, function(server)
        run_cases(server, name)
      end)
    end)
  end
end

T.finish()
