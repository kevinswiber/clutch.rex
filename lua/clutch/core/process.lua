local Native = require("clutch.core.native")
local Platform = require("clutch.core.platform")
local Util = require("clutch.core.util")

---@class ClutchProcessResult
---@field ok boolean
---@field code integer
---@field stdout string
---@field stderr string
---@field timed_out boolean
---@field truncated? boolean whether stdout exceeded max_stdout

--- A command that `M.exec` started with `wait = false`.
---@class ClutchProcessPending
---@field wait fun(self: ClutchProcessPending): ClutchProcessResult?, string? what `M.exec` would have returned, the same each time

---@class ClutchProcessHandle
---@field pid? integer
---@field wait fun(self: ClutchProcessHandle, timeout?: number): ClutchProcessResult?, string?
---@field running fun(self: ClutchProcessHandle): boolean
---@field kill fun(self: ClutchProcessHandle, signal?: string)

---@class ClutchCoreProcess
local M = {}

---@type table<string, string|false>
local bin_cache = {}

-- Optional test/host override backend: { exec = fn, start = fn }
M._backend = nil

--- Whether this process has a console, even a hidden one, for what it starts to share
--- (`clutch.script` says so). A Rex server has none: on Windows each console program it starts
--- (`git`, `rex`) opens a window of its own.
M.has_console = false

--- `argv` behind the native helper's `exec` mode where the program would open a window. Its
--- streams, exit status and timeout stay the same: a helper that is killed takes it along.
---@param argv string[]
---@return string[]
local function windowless(argv)
  if not Platform.windows or M.has_console then
    return argv
  end
  local wrapper = Native.command("exec", "--")
  return wrapper and Util.list_extend(wrapper, argv) or argv
end

-- Test hook: called by `M.hold` outside Rex after the wrapper starts and before the reader reads.
M._before_hold_read = nil

local function shell_quote(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function fallback_exec(argv, opts)
  opts = opts or {}
  local parts = {}
  if opts.cwd and opts.cwd ~= "" then
    parts[#parts + 1] = "cd " .. shell_quote(opts.cwd) .. " &&"
  end
  if type(opts.env) == "table" then
    for k, v in pairs(opts.env) do
      if v == false then
        parts[#parts + 1] = "env -u " .. shell_quote(k)
      else
        parts[#parts + 1] = k .. "=" .. shell_quote(v)
      end
    end
  end
  local cmd_parts = {}
  for i = 1, #argv do
    cmd_parts[i] = shell_quote(argv[i])
  end
  local stream = type(opts.stdout) == "function" and opts.stdout or nil
  local err_file = (not stream or opts.stderr ~= false) and os.tmpname() or nil
  local code_file = os.tmpname()
  local full = table.concat(parts, " ")
  if full ~= "" then
    full = full .. " "
  end
  full = "{ "
    .. full
    .. table.concat(cmd_parts, " ")
    .. "; } 2>"
    .. shell_quote(err_file or "/dev/null")
    .. "; printf '%s' $? >"
    .. shell_quote(code_file)

  local handle = io.popen(full, "r")
  if not handle then
    if err_file then
      os.remove(err_file)
    end
    os.remove(code_file)
    return nil, "Failed to run command: " .. tostring(argv[1])
  end
  local stdout, read_err = "", nil
  if stream then
    while true do
      local chunk, why = handle:read(16384)
      if not chunk then
        read_err = why
        break
      end
      stream(chunk)
    end
  else
    stdout = handle:read("*a") or ""
  end
  handle:close()
  local code = 1
  local cf = io.open(code_file, "r")
  if cf then
    code = tonumber(cf:read("*a")) or 1
    cf:close()
  end
  local stderr = ""
  if err_file then
    local ef = io.open(err_file, "r")
    if ef then
      stderr = ef:read("*a") or ""
      ef:close()
    end
    os.remove(err_file)
  end
  os.remove(code_file)
  if read_err then
    return nil, read_err
  end
  return {
    ok = code == 0,
    code = code,
    stdout = stdout,
    stderr = stderr,
    timed_out = false,
  },
    nil
end

--- A pending command that already has its answer.
---@param result ClutchProcessResult?
---@param err string?
---@return ClutchProcessPending
local function settled(result, err)
  return {
    wait = function()
      return result, err
    end,
  }
end

--- A pending command whose answer `finish` gets, once, however often it is asked for. A
--- `finish` that raises gave no answer: the next call asks it again, so the command can still
--- be waited for.
---@param finish fun(): ClutchProcessResult?, string?
---@return ClutchProcessPending
local function pending_of(finish)
  local done, result, err = false, nil, nil
  return {
    wait = function()
      if not done then
        result, err = finish()
        done = true
      end
      return result, err
    end,
  }
end

--- Keep the first max_stdout bytes and drain the rest so the command can finish normally.
--- Rex sends the bytes to the callback instead of collecting a second copy for :wait().
---@return ClutchProcessPending?
---@return string?
local function capture_start(argv, opts)
  local chunks, remaining, truncated = {}, opts.max_stdout, false
  local handle, err = M.start(argv, {
    cwd = opts.cwd,
    env = opts.env,
    timeout = opts.timeout,
    stdin = opts.stdin,
    text = false,
    stderr = false,
    stdout = function(chunk)
      if #chunk > remaining then
        truncated = true
      end
      if remaining > 0 and #chunk > 0 then
        local keep = chunk:sub(1, remaining)
        chunks[#chunks + 1] = keep
        remaining = remaining - #keep
      end
    end,
  })
  if not handle then
    return nil, err
  end
  return pending_of(function()
    -- The timeout belongs to the command. Wait for its exit status even when it times out.
    local result, why = handle:wait()
    if not result then
      return nil, why
    end
    result.stdout = table.concat(chunks)
    result.stderr = ""
    result.truncated = truncated
    return result, nil
  end)
end

--- `M.exec` for a command that is waited for.
---@param argv string[]
---@param opts? table
---@return ClutchProcessResult?
---@return string?
local function run(argv, opts)
  if opts and opts.max_stdout then
    local pending, err = capture_start(argv, opts)
    if not pending then
      return nil, err
    end
    return pending:wait()
  end
  argv = windowless(argv)
  if M._backend and M._backend.exec then
    return M._backend.exec(argv, opts)
  end
  if type(rex) == "table" and rex.exec ~= nil then
    local res, err = rex.exec(argv, opts)
    if not res then
      return nil, err or ("Failed to execute " .. tostring(argv[1]))
    end
    -- Rex's result has every field a ClutchProcessResult has.
    ---@diagnostic disable-next-line: return-type-mismatch
    return res, nil
  end
  return fallback_exec(argv, opts)
end

--- Whether Rex can start a command and let Lua go on.
---@return boolean
local function rex_starts()
  return type(rex) == "table" and type(rex.exec) == "table" and type(rex.exec.start) == "function"
end

--- `M.exec` without the wait. Inside Rex the command runs while Lua goes on. Outside Rex, and
--- with a stand-in for commands, nothing runs beside Lua: the command has finished when this
--- returns.
---@param argv string[]
---@param opts table
---@return ClutchProcessPending?
---@return string?
local function begin(argv, opts)
  -- The options of the same command when it is waited for: all of them but `wait`.
  local same = {}
  for k, v in pairs(opts) do
    if k ~= "wait" then
      same[k] = v
    end
  end
  -- With a stand-in for commands (`M._backend`) the command is run as it would have been
  -- without `wait`, capped or not, and has its answer when this returns.
  if M._backend or not rex_starts() then
    local result, err = run(argv, same)
    if not result then
      return nil, err
    end
    return settled(result, nil)
  end
  if same.max_stdout then
    return capture_start(argv, same)
  end
  local handle, err = M.start(argv, same)
  if not handle then
    return nil, err or ("Failed to execute " .. tostring(argv[1]))
  end
  return pending_of(function()
    -- As above: the timeout is the command's, so this waits for its exit status.
    local result, why = handle:wait()
    if not result then
      return nil, why or ("Failed to execute " .. tostring(argv[1]))
    end
    return result, nil
  end)
end

--- Run a command synchronously using argv (never through a shell inside Rex). `stdin` and
--- `text` are Rex's own options and do nothing outside it. With `max_stdout`, capture raw
--- bytes up to the limit and discard stderr.
---
--- With `wait = false` the command is started and this returns a `ClutchProcessPending` in
--- place of the result (`M.begin` says so in its type). Its `wait()` gives what this would
--- have returned. Every such command still comes through here, so that whatever stands in
--- for `M.exec` or counts its calls sees it too.
---@param argv string[]
---@param opts? {cwd?: string, env?: table<string, string|false>, timeout?: number, stdin?: string, text?: boolean, max_stdout?: integer, wait?: boolean}
---@return ClutchProcessResult?
---@return string?
function M.exec(argv, opts)
  if opts and opts.wait == false then
    -- The one place a pending command is returned as the result: see above.
    ---@diagnostic disable-next-line: return-type-mismatch
    return begin(argv, opts)
  end
  return run(argv, opts)
end

--- What a call of `M.exec` with `wait = false` gave, as a pending command. Something that
--- stands in for `M.exec` and knows nothing of `wait` gives a finished result: that is its
--- answer.
---@param value any
---@param err string?
---@return ClutchProcessPending?
---@return string?
function M.pending(value, err)
  if type(value) ~= "table" then
    return nil, err
  end
  if type(value.wait) == "function" then
    return value, nil
  end
  return settled(value, err), nil
end

--- Start a command the way `M.exec` runs it and return without waiting for it: `wait()` on
--- what comes back gives what `M.exec` would have returned. Wait for every command started
--- this way.
---@param argv string[]
---@param opts? {cwd?: string, env?: table<string, string|false>, timeout?: number, stdin?: string, text?: boolean, max_stdout?: integer}
---@return ClutchProcessPending?
---@return string?
function M.begin(argv, opts)
  local later = { wait = false }
  for k, v in pairs(opts or {}) do
    if k ~= "wait" then
      later[k] = v
    end
  end
  return M.pending(M.exec(argv, later))
end

--- Start a command asynchronously, returning a handle supporting :wait(), :running(), :kill().
---@param argv string[]
---@param opts? {cwd?: string, env?: table<string, string|false>, timeout?: number, detach?: boolean, stdin?: string, stdout?: false|fun(chunk: string), stderr?: false, text?: boolean}
---@return ClutchProcessHandle?
---@return string?
function M.start(argv, opts)
  if not (opts and opts.detach) then
    argv = windowless(argv)
  end
  if M._backend and M._backend.start then
    return M._backend.start(argv, opts)
  end
  if type(rex) == "table" and type(rex.exec) == "table" and type(rex.exec.start) == "function" then
    -- Rex's handle has the methods a ClutchProcessHandle has.
    ---@diagnostic disable-next-line: return-type-mismatch
    return rex.exec.start(argv, opts)
  end
  if opts and opts.detach then
    -- Outside Rex: hand the command to a background shell and return at once.
    local inner = { "/bin/sh", "-c", '"$@" </dev/null >/dev/null 2>&1 &', "sh" }
    for i = 1, #argv do
      inner[#inner + 1] = argv[i]
    end
    local result, err = fallback_exec(inner, { cwd = opts.cwd, env = opts.env })
    if not result or not result.ok then
      return nil, err or ("Failed to start " .. tostring(argv[1]))
    end
    return {
      pid = 0,
      wait = function()
        return nil, "detached"
      end,
      running = function()
        return false
      end,
      kill = function() end,
    },
      nil
  end
  -- Fallback synchronous wrapper for non-Rex environments (e.g. unit tests under luajit/lua)
  local result, err = fallback_exec(argv, opts)
  if not result then
    return nil, err
  end
  return {
    pid = 0,
    wait = function()
      return result, nil
    end,
    running = function()
      return false
    end,
    kill = function() end,
  },
    nil
end

local popen_state = nil

--- Whether `io.popen` is unavailable (Rex blocks it); checked once.
---@return boolean
local function popen_blocked()
  if popen_state == nil then
    local ok, f = pcall(io.popen, "true", "r")
    if ok and f then
      f:close()
    end
    popen_state = not (ok and f)
  end
  return popen_state
end

-- `child_of PID PARENT`: whether PID runs and is PARENT's child. `ps -A -o pid= -o ppid=` works
-- with procps, BSD, and BusyBox `ps` alike (BusyBox has no `-p`). Where `ps` doesn't work at all
-- (a minimal container), it falls back to whether both PID and PARENT run (`kill -0`).
local CHILD_OF = [[
ps_ok=
ps -A -o pid= >/dev/null 2>&1 && ps_ok=1
child_of() {
  if [ -n "$ps_ok" ]; then
    [ "$(ps -A -o pid= -o ppid= 2>/dev/null | awk -v p="$1" '$1 == p { print $2; exit }')" = "$2" ]
  else
    kill -0 "$1" 2>/dev/null && kill -0 "$2" 2>/dev/null
  fi
}
]]

-- Outside Rex, `M.hold` starts the helper under HOLD_WRAPPER with `io.popen(..., "w")` and reads
-- its answer from a FIFO, `f`, in a private directory.
--
-- Nothing written to a FIFO survives the moment its last descriptor closes, and a blocking
-- read-only open of a FIFO waits for a writer. So the reader opens `f` read/write (`io.open`
-- "r+"; Linux and the BSDs allow it on a FIFO, and it never blocks) before anything can write to
-- it: before the wrapper starts and before the timer is armed (see below). From then on every
-- line written to `f` stays in it until the reader reads it, however late that is, and the
-- reader never waits on an open. Because the reader is itself a writer it never sees end of file,
-- so every outcome is an explicit line: `out <line>` for each line of the helper's output, `eof`
-- when the helper's output ends, `watching <pid>` from the wrapper, `timeout` from the timer.
--
-- HOLD_SETUP makes the directory and the FIFO and prints the directory's name (which may
-- contain spaces: a `TMPDIR` can). The reader opens `f`, and only then HOLD_TIMER arms a timer,
-- independent of the wrapper: its shell opens `f` itself before it returns (so a failed open is
-- reported, not lost), and a background copy of that descriptor writes `timeout` after $2
-- seconds. Arming after the reader's open means the `timeout` is written while the reader holds
-- `f`, so it is kept until read; the timer touches no path after its open, so nothing on the
-- timeout path can fail. HOLD_TIMER prints the timer's PID. The directory stays until the hold
-- ends (the wrapper removes it), and its `release` file is how the owner asks the wrapper to
-- finish.
local HOLD_SETUP = [[
d=$(mktemp -d "${TMPDIR:-/tmp}/clutch-hold.XXXXXX") || exit 1
mkfifo -m 600 "$d/f" || { rmdir "$d"; exit 1; }
echo "$d"
]]

local HOLD_TIMER = [[
exec 5<>"$1/f" || exit 1
( sleep "$2"; printf 'timeout\n' >&5 ) </dev/null >/dev/null 2>&1 &
echo "$!"
]]

-- Runs the helper ($2...) with standard input from a FIFO, `$1/in`, whose only writer is this
-- wrapper (descriptor 4), and standard output to a FIFO, `$1/out`, read by a relay (r) that
-- copies each line to `$1/f` as `out <line>` and then writes `eof`. The owner's pipe (this
-- wrapper's standard input) is read by a `cat` of the wrapper's own (c). The hold ends when that
-- `cat` ends: at end of file on the owner's pipe (a release, or the owner exited and no child of
-- it inherited the pipe), or when a watchdog stops it because the owner created `$1/release` or
-- is gone (this wrapper was reparented). Either way the wrapper then closes descriptor 4, so the
-- helper and anything under it read end of file and exit by themselves. One that said `ok` (the
-- relay leaves `$1/ok`) gets five seconds for it, as `close` gives it inside Rex. Killing it is
-- the last resort: what runs under it (the process that has the lock open) isn't the wrapper's
-- to kill and may outlive it, so the release would return with the lock still held. One that
-- never said `ok` holds nothing anybody waits for, and gets no more than a second.
--
-- Lua can't mark the owner's pipe close-on-exec, so a child the owner starts (`os.execute`) can
-- inherit its write end; that is why the owner's end of file alone isn't enough. No process is
-- found or killed through a `ps` snapshot of a tree: the wrapper signals only its own children
-- (the `cat`, the watchdog, and a helper or relay that outlives the helper's end of file), each
-- after checking that it is still the wrapper's child, and the owner's exit is seen as the
-- wrapper's reparenting, not from the owner's PID, which could be reused.
--
-- The wrapper reports `watching <helper pid>` on `f` once the watchdog runs, then lets go of `f`.
-- The reader acknowledges an acquisition only after both the helper's line and that report, so a
-- helper whose watchdog couldn't start is never handed out. The wrapper and everything under it
-- also inherit the reader's descriptor on `f`; they never use it, and nothing waits for `f`'s end
-- of file.
local HOLD_WRAPPER = CHILD_OF
  .. [[
d=$1; shift
owner=$PPID
exec 3<&0 </dev/null
exec 1<>"$d/f" 2>/dev/null || exit 1
{ mkfifo -m 600 "$d/in" && mkfifo -m 600 "$d/out" && exec 4<>"$d/in"; } || { echo eof; exit 1; }
(
  while IFS= read -r l; do
    case $l in ok*) true >"$d/ok" ;; esac
    printf 'out %s\n' "$l"
  done
  [ -n "$l" ] && printf 'out %s\n' "$l"
  echo eof
) <"$d/out" 3<&- 4>&- &
r=$!
"$@" <"$d/in" >"$d/out" 3<&- 4>&- &
h=$!
cat <&3 >/dev/null 4>&- &
c=$!
exec 3<&-
(
  while [ ! -e "$d/release" ] && child_of $$ "$owner"; do sleep 1; done
  child_of "$c" $$ && kill "$c"
) </dev/null >/dev/null 4>&- &
w=$!
trap '' PIPE
echo "watching $h"
exec >/dev/null
wait "$c"
exec 4>&-
child_of "$w" $$ && kill "$w"
end=$(date +%s)
[ -e "$d/ok" ] && end=$((end + 5))
while { child_of "$h" $$ || child_of "$r" $$; } && [ "$(date +%s)" -le "$end" ]; do sleep 0.1; done
child_of "$h" $$ && kill -KILL "$h"
child_of "$r" $$ && kill "$r"
wait
rm -rf "$d"
exit 0
]]

---@class ClutchProcessHolder
---@field line string the first line the helper printed
---@field running fun(): boolean? whether the helper still runs (nil when that can't be told cheaply)
---@field close fun() end the hold: close the helper's standard input and wait (bounded) for it to exit

--- Start a helper that keeps running until its standard input is closed (or the process that
--- started it goes away), and wait for the first line it prints. Used for helpers that hold
--- something for as long as they live, such as an OS file lock (see `clutch.manage.oplock`).
---
--- Inside Rex the helper is started with `rex.exec.start` (`stdin = true`); Rex stops it when
--- the action, handler, or script that started it finishes. Outside Rex it is started with
--- `io.popen(..., "w")` under HOLD_WRAPPER, its standard output sent to a FIFO this function
--- reads; the hold ends when this process closes the pipe, asks the wrapper to finish, or exits,
--- even if a child of this process kept the pipe open. Waiting for its line is bounded by
--- `timeout` either way. Never goes through `M._backend`.
---@param argv string[]
---@param timeout? number seconds to wait for the first line (default 10)
---@param opts? {env?: table<string, string|false>} the helper's environment (inside Rex only)
---@return string? line the first line printed (without the newline or the spaces before it), nil if none
---@return ClutchProcessHolder? holder set only while the helper is still running (outside Rex, only
---  when its line starts with `ok`: any other line is its final answer)
---@return string? err why no line was read
function M.hold(argv, timeout, opts)
  timeout = timeout or 10
  if popen_blocked() then
    if not (type(rex) == "table" and type(rex.exec) == "table" and type(rex.exec.start) == "function") then
      return nil, nil, "Cannot start a helper process here (no io.popen, no rex.exec.start)"
    end
    local buf = ""
    local h, err = rex.exec.start(argv, {
      stdin = true,
      env = opts and opts.env or nil,
      stdout = function(data)
        buf = buf .. tostring(data)
      end,
    })
    if not h then
      return nil, nil, err or ("Failed to start " .. tostring(argv[1]))
    end
    local deadline = os.time() + timeout
    while true do
      local nl = buf:find("\n", 1, true)
      if nl then
        -- `cmd` ends a line with a carriage return and a line feed.
        local line = (buf:sub(1, nl - 1):gsub("%s+$", ""))
        if not h:running() then
          h:wait(1)
          return line, nil, nil
        end
        return line,
          {
            line = line,
            running = function()
              return h:running()
            end,
            close = function()
              h:close_stdin()
              if not h:wait(5) then
                h:kill("SIGKILL")
                h:wait(1)
              end
            end,
          },
          nil
      end
      local res = h:wait(0.01)
      if res then
        local nl2 = buf:find("\n", 1, true)
        if nl2 then
          return (buf:sub(1, nl2 - 1):gsub("%s+$", "")), nil, nil
        end
        return nil, nil, ("%s exited with code %s"):format(tostring(argv[1]), tostring(res.code))
      end
      if os.time() > deadline then
        h:kill("SIGKILL")
        return nil, nil, "Timed out waiting for " .. tostring(argv[1])
      end
    end
  end

  -- Outside Rex: see HOLD_SETUP and HOLD_WRAPPER.
  timeout = math.max(1, math.ceil(timeout))
  local setup = fallback_exec({ "/bin/sh", "-c", HOLD_SETUP })
  -- The whole line: the directory's name may contain spaces.
  local dir = setup and setup.ok and setup.stdout:match("^(/.-)\n?$")
  if not dir then
    return nil, nil, "Could not create a FIFO for " .. tostring(argv[1])
  end
  local fifo = dir .. "/f"
  local timed_out = ("Timed out after %ds waiting for %s"):format(timeout, tostring(argv[1]))
  local function remove_dir()
    for _, name in ipairs({ "release", "ok", "in", "out", "f" }) do
      os.remove(dir .. "/" .. name)
    end
    os.remove(dir)
  end
  -- Open the reader before anything can write (see HOLD_SETUP). Read/write, so the open never
  -- blocks and what is written stays in the FIFO until it is read.
  local r = io.open(fifo, "r+")
  if not r then
    remove_dir()
    return nil, nil, "Could not open the FIFO for " .. tostring(argv[1])
  end
  -- Arm the timer only now, so its `timeout` reaches a FIFO the reader holds.
  local armed = fallback_exec({ "/bin/sh", "-c", HOLD_TIMER, "sh", dir, tostring(timeout) })
  if not (armed and armed.ok and armed.stdout:match("^%d+\n?$")) then
    r:close()
    remove_dir()
    return nil, nil, "Could not start the timer for " .. tostring(argv[1])
  end
  -- `exec`, so the wrapper replaces the shell `io.popen` runs and its parent is this process.
  -- Without it, `dash` (Debian and Ubuntu's `/bin/sh`) forks the wrapper and waits: the
  -- wrapper's parent is that shell, which outlives this process for as long as the helper runs,
  -- so the watchdog never saw the owner go.
  local parts = { "exec", "/bin/sh", "-c", shell_quote(HOLD_WRAPPER), "sh", shell_quote(dir) }
  for i = 1, #argv do
    parts[#parts + 1] = shell_quote(argv[i])
  end
  local p = io.popen(table.concat(parts, " "), "w")
  if not p then
    r:close()
    remove_dir()
    return nil, nil, "Failed to start " .. tostring(argv[1])
  end
  if M._before_hold_read then
    M._before_hold_read()
  end
  -- Read the helper's first line and the wrapper's `watching <pid>`, until the timer's `timeout`
  -- or `eof` (the helper's output ended). The timer always writes `timeout` into the FIFO this
  -- reader holds, so this ends by the deadline.
  local line, group, why
  while true do
    local l = r:read("*l")
    if not l or l == "eof" then
      break
    end
    local g = l:match("^watching (%d+)$")
    if l == "timeout" then
      why = timed_out
      break
    elseif g then
      group = g
    elseif not line and l:sub(1, 4) == "out " then
      line = l:sub(5)
    end
    if line and (group or not line:match("^ok")) then
      break
    end
  end
  r:close()
  local closed = false
  -- Ends the hold: the `release` file stops the wrapper's reader even if a child of this process
  -- inherited the pipe (within the watchdog's one-second poll); closing the pipe stops it at once
  -- otherwise. The wrapper then closes the helper's input and removes the directory; `p:close()`
  -- waits for the wrapper, which never waits on anything but its own children.
  local function close()
    if closed then
      return
    end
    closed = true
    local f = io.open(dir .. "/release", "w")
    if f then
      f:close()
    end
    p:close()
    -- In case the wrapper never got as far as removing it.
    remove_dir()
  end
  if line and group and line:match("^ok") then
    return line,
      {
        line = line,
        running = function()
          return nil
        end,
        close = close,
      },
      nil
  end
  -- No acquisition to acknowledge: end the hold now (the helper may hold what it was started for,
  -- or hang; one that ignores end of file on its input is killed).
  close()
  if line and not line:match("^ok") then
    -- The helper answered (e.g. `busy`); it doesn't hold anything.
    return line, nil, nil
  end
  if why then
    return nil, nil, why
  end
  if line then
    return nil, nil, "Could not start the owner watchdog for " .. tostring(argv[1])
  end
  return nil, nil, tostring(argv[1]) .. " exited without output"
end

--- Windows: the first of `extra_paths`, then of the `PATH` directories, that holds `name` as a
--- program, found by opening files (no process). A name without an extension is tried with each
--- of `PATHEXT`'s.
---@param name string
---@param extra_paths? string[]
---@return string?
local function which_windows(name, extra_paths)
  local exts = { "" }
  if not name:match("%.%w+$") then
    exts = {}
    for ext in (os.getenv("PATHEXT") or ".COM;.EXE;.BAT;.CMD"):gmatch("[^;]+") do
      exts[#exts + 1] = ext:lower()
    end
  end
  local bases = {}
  for _, path in ipairs(extra_paths or {}) do
    bases[#bases + 1] = path
  end
  for dir in (os.getenv("PATH") or ""):gmatch("[^;]+") do
    bases[#bases + 1] = dir:gsub("[/\\]+$", "") .. "/" .. name
  end
  for _, base in ipairs(bases) do
    for _, ext in ipairs(exts) do
      if Platform.kind(base .. ext) == "file" then
        return Platform.native(base .. ext)
      end
    end
  end
  return nil
end

--- The system's own tools, which the library itself runs: `test` for the filesystem
--- checks in `clutch.core.fs` and for the executable checks below, `mkdir` for
--- creating directories, and `link` for hard links. They are looked for in `/bin`,
--- then `/usr/bin`, and nowhere else: Alpine has `/usr/bin/test` but no `/bin/test`,
--- and a program of that name from `PATH` or a home directory is not the system's.
--- `/bin` first keeps the tool every other system already used.
local SYSTEM_TOOLS = { test = true, mkdir = true, link = true }

--- Whether `path` can be run, asked of `test` where there is one. With no `test` at
--- all, a readable file there is taken for it (`Platform.kind`): `mkdir` was found by
--- naming it outright before, so finding it must not start depending on `test`.
---@param path string
---@param test string?
---@return boolean
local function executable(path, test)
  if not test then
    return Platform.kind(path) == "file"
  end
  local res = M.exec({ test, "-x", path }, { timeout = 2 })
  return res ~= nil and res.ok
end

--- Find a system tool (`SYSTEM_TOOLS`) in `/bin`, then `/usr/bin`, and nowhere else:
--- `extra_paths` are for other tools, and a system tool is never taken from one.
--- `test` cannot be checked with itself, so each readable candidate is run on a
--- question with a known answer (`-d /`): one that is missing, cannot be started, or
--- answers wrongly is passed over, which a check that it is merely there would miss.
--- The shell is never asked: its built-in `test` answers `command -v test` with the
--- word `test`, which is not a program that can be run. The others are checked with
--- the `test` that was found.
---
--- What is found is kept, so this is a process or two per Lua state and none after
--- that. Not finding one is not kept, as with `Fs.mkdir_command`: a search that failed
--- once (a probe that timed out, say) must not disable the filesystem checks for the
--- rest of the state, so the next call looks again.
---@param name string
---@return string?
local function which_system_tool(name)
  local candidates = { "/bin/" .. name, "/usr/bin/" .. name }
  if name == "test" then
    for _, path in ipairs(candidates) do
      -- Rex reports failed launches as config warnings even when we handle the error.
      if Platform.kind(path) == "file" then
        local res = M.exec({ path, "-d", "/" }, { timeout = 2 })
        if res and res.ok then
          bin_cache[name] = path
          return path
        end
      end
    end
    return nil
  end
  local test = M.which("test")
  for _, path in ipairs(candidates) do
    if executable(path, test) then
      bin_cache[name] = path
      return path
    end
  end
  return nil
end

--- Locate an executable binary, checking common macOS/Linux paths since the
--- Rex server's PATH may not include Homebrew or user bin directories. The system's
--- own `test`, `mkdir` and `link` are found by `which_system_tool` instead, so
--- `Process.which("test")` and `Process.which("mkdir")` answer on Alpine too;
--- `extra_paths` do not apply to them.
---@param name string
---@param extra_paths? string[]
---@return string?
function M.which(name, extra_paths)
  if bin_cache[name] ~= nil then
    return bin_cache[name] or nil
  end
  if Platform.windows then
    local found = which_windows(name, extra_paths)
    bin_cache[name] = found or false
    return found
  end
  if SYSTEM_TOOLS[name] then
    return which_system_tool(name)
  end
  local home = Platform.home()
  local candidates = {}
  for _, p in ipairs(extra_paths or {}) do
    candidates[#candidates + 1] = p
  end
  for _, dir in ipairs({
    "/opt/homebrew/bin",
    "/usr/local/bin",
    "/usr/bin",
    "/bin",
    home .. "/.local/bin",
    home .. "/.nix-profile/bin",
  }) do
    candidates[#candidates + 1] = dir .. "/" .. name
  end

  local answer = Native.call("proc.which", unpack(candidates))
  if answer and answer[1] ~= "" then
    bin_cache[name] = answer[1]
    return answer[1]
  end
  local test = answer == nil and M.which("test") or nil
  if test then
    for _, path in ipairs(candidates) do
      if executable(path, test) then
        bin_cache[name] = path
        return path
      end
    end
  end

  local res = M.exec({ "/bin/sh", "-lc", "command -v " .. name }, { timeout = 3 })
  local found
  if res and res.ok then
    found = Util.trim(res.stdout)
    if found == "" then
      found = nil
    end
  end

  -- Without `test` or a native helper we skipped the preferred paths. Retry them on the
  -- next lookup even if the shell found another copy of the tool.
  if test or answer then
    bin_cache[name] = found or false
  end
  return found
end

---@return string?
function M.find_git()
  return M.which("git")
end

--- Locate the `rex` CLI. The Rex server's PATH often lacks it (Rex for Mac bundles its own
--- copy), so `REX_BIN_DIR` and the app bundles are checked before the usual directories. On
--- Windows: `REX_BIN_DIR`, where the Rex Server installer puts it, then `PATH`.
---@return string?
function M.find_rex_cli()
  local extra = {}
  local bin_dir = os.getenv("REX_BIN_DIR")
  if bin_dir and bin_dir ~= "" then
    extra[#extra + 1] = bin_dir .. "/rex"
  end
  if Platform.windows then
    extra[#extra + 1] = (os.getenv("ProgramFiles") or "C:\\Program Files") .. "\\Rex Server\\rex"
    return M.which("rex", extra)
  end
  local home = Platform.home()
  extra[#extra + 1] = home
    .. "/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
  extra[#extra + 1] = "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
  return M.which("rex", extra)
end

function M.clear_cache()
  bin_cache = {}
end

return M
