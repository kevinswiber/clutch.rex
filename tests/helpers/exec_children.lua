-- The Rex side of tests/exec_children_spec.lua: a command with a child, and one case for each way
-- the command can end. A case runs as an action of the scratch server or in a `rex do` script. The
-- spec shares the look at a process and what a command is.
--
-- Nothing here ends a process by its ID, which another process may have by then. A child runs
-- until its stop file is there, and for `CHILD_SECONDS` at most.

local Platform = require("clutch.core.platform")
local Win = require("clutch.core.win")

local M = {}

--- How long a child runs when nothing ends it, in seconds: longer than any one case takes.
M.CHILD_SECONDS = 60
--- How long Rex may take to end a child, in seconds.
M.GRACE = 3

local WINDOWS = os.getenv("SystemRoot") or "C:\\Windows"

--- The file that ends the child which wrote its process ID to `file`.
---@param file string
---@return string
function M.stop_file(file)
  return file .. ".stop"
end

--- A command that starts one child, waits for it, and leaves it the command's output. The child's
--- process ID goes to `file`, with a newline.
---@param file string
---@return string[] argv
---@return table<string, string> env
local function command(file)
  local looks = M.CHILD_SECONDS * 5 -- one every 0.2 seconds
  if not Platform.windows then
    local child = ('n=0; while [ ! -e "$CLUTCH_CHILD.stop" ] && [ $n -lt %d ]; do sleep 0.2; n=$((n + 1)); done'):format(
      looks
    )
    return { "/bin/sh", "-c", "(" .. child .. ') & echo $! >"$CLUTCH_CHILD"; wait' }, { CLUTCH_CHILD = file }
  end
  -- `cmd` can't tell the ID of what it starts, so the child is a program that knows its own.
  local script = "[IO.File]::WriteAllText($env:CLUTCH_CHILD, [string]$PID + [char]10); "
    .. ("for ($n = 0; $n -lt %d -and -not [IO.File]::Exists($env:CLUTCH_CHILD + '.stop'); $n++) "):format(looks)
    .. "{ Start-Sleep -Milliseconds 200 }"
  local argv, env = Win.command("!PS! -NoProfile -NonInteractive -Command !SCRIPT!", {
    PS = WINDOWS .. "\\System32\\WindowsPowerShell\\v1.0\\powershell.exe",
  }, { values = { SCRIPT = assert(Win.arg(script)) } })
  ---@cast env table<string, string>
  env.CLUTCH_CHILD = file
  return assert(argv), env
end

--- The process ID in `file`, once the child has written it.
---@param file string
---@return integer?
function M.child_of(file)
  local f = io.open(file, "r")
  if not f then
    return nil
  end
  local pid = (f:read("*a") or ""):match("^(%d+)\n")
  f:close()
  return tonumber(pid)
end

--- Whether process `pid` is running, or nil when that can't be told. Windows soon gives an ID to
--- another process, so there it also has to be the right program.
---@param exec RexExec|fun(argv: string[], opts?: table): table?, string?
---@param pid integer
---@param what "command"|"child"
---@return boolean?
function M.running(exec, pid, what)
  local id = ("%d"):format(pid)
  if Platform.windows then
    local image = what == "command" and "cmd.exe" or "powershell.exe"
    local tasklist = WINDOWS .. "\\System32\\tasklist.exe"
    local res = exec(
      { tasklist, "/FI", "PID eq " .. id, "/FI", "IMAGENAME eq " .. image, "/FO", "CSV", "/NH" },
      { timeout = 10 }
    )
    if res and res.ok then
      return res.stdout:find('"' .. id .. '"', 1, true) ~= nil
    end
    return nil
  end
  local res = exec({ "/bin/sh", "-c", 'kill -0 "$1" 2>/dev/null && echo yes || echo no', "sh", id }, { timeout = 5 })
  if res and res.ok then
    return res.stdout:find("yes", 1, true) ~= nil
  end
  return nil
end

--- Wait up to `GRACE` seconds for process `pid` to be gone, and say how it was found.
---@param exec RexExec|fun(argv: string[], opts?: table): table?, string?
---@param pause fun(seconds: number)
---@param pid integer
---@param what "command"|"child"
---@return "gone"|"running"|"unknown"
function M.look(exec, pause, pid, what)
  local stop = os.time() + M.GRACE
  while true do
    local running = M.running(exec, pid, what)
    if running == false then
      return "gone"
    end
    if os.time() > stop then
      return running and "running" or "unknown"
    end
    pause(0.05)
  end
end

--- Start the command and wait until its child runs.
---@param file string
---@param opts table more options for `rex.exec.start`
local function start(file, opts)
  local argv, env = command(file)
  opts.env = env
  local handle = assert(rex.exec.start(argv, opts))
  for _ = 1, 200 do
    local pid = M.child_of(file)
    if pid then
      return handle, pid
    end
    local res = handle:wait(0.1)
    if res then
      error(("the command ended by itself: %s %s"):format(tostring(res.code), tostring(res.stderr)), 0)
    end
  end
  error("the child did not start", 0)
end

-- Rex 1.0.1 has no `rex.sleep` in an action. `os.clock` is real time in GopherLua.
local function pause(seconds)
  if rex.sleep then
    rex.sleep(seconds)
    return
  end
  local stop = os.clock() + seconds
  while os.clock() < stop do
  end
end

local CASES = {}

--- What is left of the child is looked at in here, before the action ends: a Rex that ended it only
--- then would leave it running for as long as the action or script goes on.
function CASES.timeout(args)
  local argv, env = command(args.file)
  local t0 = os.clock()
  local res, err = rex.exec(argv, { env = env, timeout = args.seconds })
  local seconds = os.clock() - t0
  local pid = M.child_of(args.file)
  return {
    seconds = seconds,
    timed_out = res and res.timed_out or false,
    said = res and res.stderr or tostring(err),
    pid = pid,
    child = pid and M.look(rex.exec, pause, pid, "child") or nil,
  }
end

--- As above, after `handle:kill()`.
function CASES.kill(args)
  local handle, pid = start(args.file, {})
  handle:kill()
  local child = M.look(rex.exec, pause, pid, "child")
  return { pid = pid, child = child, ended = handle:wait(5) ~= nil }
end

--- Leaves the command and its child running, for the end of the action or script to end them.
function CASES.finish(args)
  local _, pid = start(args.file, {})
  return { done = true, pid = pid, running = M.running(rex.exec, pid, "child") }
end

function CASES.detach(args)
  local handle, pid = start(args.file, { detach = true, stdout = false, stderr = false })
  return { done = true, pid = pid, command = handle.pid }
end

--- Register the actions. The scratch server's config calls this.
function M.define()
  for name, run in pairs(CASES) do
    rex.action({
      name = name,
      title = name,
      run = function(_, args)
        return run(args)
      end,
    })
  end
end

--- Run the case a `rex do` script was asked for, and return what it found.
function M.script()
  return CASES[rex.args.case](rex.args)
end

return M
