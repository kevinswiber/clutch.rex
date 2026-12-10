local Util = require("clutch.core.util")

---@class ClutchProcessResult
---@field ok boolean
---@field code integer
---@field stdout string
---@field stderr string
---@field timed_out boolean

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
  local err_file = os.tmpname()
  local code_file = os.tmpname()
  local full = table.concat(parts, " ")
  if full ~= "" then
    full = full .. " "
  end
  full = "{ " .. full .. table.concat(cmd_parts, " ") .. "; } 2>" .. shell_quote(err_file)
    .. "; printf '%s' $? >" .. shell_quote(code_file)

  local handle = io.popen(full, "r")
  if not handle then
    os.remove(err_file)
    os.remove(code_file)
    return nil, "Failed to run command: " .. tostring(argv[1])
  end
  local stdout = handle:read("*a") or ""
  handle:close()
  local code = 1
  local cf = io.open(code_file, "r")
  if cf then
    code = tonumber(cf:read("*a")) or 1
    cf:close()
  end
  local stderr = ""
  local ef = io.open(err_file, "r")
  if ef then
    stderr = ef:read("*a") or ""
    ef:close()
  end
  os.remove(err_file)
  os.remove(code_file)
  return {
    ok = code == 0,
    code = code,
    stdout = stdout,
    stderr = stderr,
    timed_out = false,
  }, nil
end

--- Run a command synchronously using argv (never through a shell inside Rex).
---@param argv string[]
---@param opts? {cwd?: string, env?: table<string, string|false>, timeout?: number}
---@return ClutchProcessResult?
---@return string?
function M.exec(argv, opts)
  if M._backend and M._backend.exec then
    return M._backend.exec(argv, opts)
  end
  if type(rex) == "table" and rex.exec ~= nil then
    local res, err = rex.exec(argv, opts)
    if not res then
      return nil, err or ("Failed to execute " .. tostring(argv[1]))
    end
    return res, nil
  end
  return fallback_exec(argv, opts)
end

--- Start a command asynchronously, returning a handle supporting :wait(), :running(), :kill().
---@param argv string[]
---@param opts? {cwd?: string, env?: table<string, string|false>, timeout?: number}
---@return ClutchProcessHandle?
---@return string?
function M.start(argv, opts)
  if M._backend and M._backend.start then
    return M._backend.start(argv, opts)
  end
  if type(rex) == "table" and type(rex.exec) == "table" and type(rex.exec.start) == "function" then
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
      return nil, err or "Failed to start " .. tostring(argv[1])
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
    }, nil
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
  }, nil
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
-- the helper's first line from a FIFO.
--
-- HOLD_SETUP makes a private directory for the FIFO and starts a timer, independent of the
-- wrapper, that writes `timeout` into the FIFO after $1 seconds. Whatever happens to the wrapper
-- or the helper, the reader's blocking open and reads end by then. The directory stays until the
-- hold ends (the wrapper removes it), and its `release` file is how the owner asks the wrapper to
-- finish. A late `timeout` lands in a FIFO no one reads, or nowhere once the directory is gone.
-- Prints `<dir> <timer pid>`; the directory may contain spaces (a `TMPDIR` can).
local HOLD_SETUP = [[
d=$(mktemp -d "${TMPDIR:-/tmp}/clutch-hold.XXXXXX") || exit 1
mkfifo -m 600 "$d/f" || { rmdir "$d"; exit 1; }
( sleep "$1"; printf 'timeout\n' 1<>"$d/f" ) </dev/null >/dev/null 2>&1 &
echo "$d $!"
]]

-- Runs the helper ($2...) with standard output to the FIFO in $1 and standard input from a
-- second FIFO, `$1/in`, whose only writer is this wrapper (descriptor 4). The owner's pipe
-- (this wrapper's standard input) is read by a `cat` of the wrapper's own (c). The hold ends when
-- that `cat` ends: at end of file on the owner's pipe (a release, or the owner exited and no
-- child of it inherited the pipe), or when a watchdog stops it because the owner created
-- `$1/release` or is gone (this wrapper was reparented). Either way the wrapper then closes
-- descriptor 4, so the helper and anything under it read end of file and exit by themselves.
--
-- Lua can't mark the owner's pipe close-on-exec, so a child the owner starts (`os.execute`) can
-- inherit its write end; that is why the owner's end of file alone isn't enough. No process is
-- found or killed through a `ps` snapshot of a tree: the wrapper signals only its own children
-- (the `cat`, the watchdog, and a helper that ignores end of file), each after checking that it
-- is still the wrapper's child, and the owner's exit is seen as the wrapper's reparenting, not
-- from the owner's PID, which could be reused.
--
-- The wrapper reports `watching <helper pid>` on the FIFO once the watchdog runs, then lets go of
-- the FIFO. The reader acknowledges an acquisition only after both the helper's line and that
-- report, so a helper whose watchdog couldn't start is never handed out.
local HOLD_WRAPPER = CHILD_OF .. [[
d=$1; shift
owner=$PPID
exec 3<&0 </dev/null
exec 1<>"$d/f" 2>/dev/null || exit 1
mkfifo -m 600 "$d/in" || exit 1
exec 4<>"$d/in" || exit 1
"$@" <"$d/in" 3<&- 4>&- &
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
i=0
while [ "$i" -lt 5 ] && child_of "$h" $$; do sleep 0.1; i=$((i + 1)); done
child_of "$h" $$ && kill -KILL "$h"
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
---@return string? line the first line printed (without the newline), nil if none
---@return ClutchProcessHolder? holder set only while the helper is still running
---@return string? err why no line was read
function M.hold(argv, timeout)
  timeout = timeout or 10
  if popen_blocked() then
    if not (type(rex) == "table" and type(rex.exec) == "table" and type(rex.exec.start) == "function") then
      return nil, nil, "Cannot start a helper process here (no io.popen, no rex.exec.start)"
    end
    local buf = ""
    local h, err = rex.exec.start(argv, {
      stdin = true,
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
        local line = buf:sub(1, nl - 1)
        if not h:running() then
          h:wait(1)
          return line, nil, nil
        end
        return line, {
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
        }, nil
      end
      local res = h:wait(0.01)
      if res then
        local nl2 = buf:find("\n", 1, true)
        if nl2 then
          return buf:sub(1, nl2 - 1), nil, nil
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
  local setup = fallback_exec({ "/bin/sh", "-c", HOLD_SETUP, "sh", tostring(timeout) })
  -- The whole line up to the timer's PID: the directory's name may contain spaces.
  local dir = setup and setup.ok and setup.stdout:match("^(/.-) %d+\n?$")
  if not dir then
    return nil, nil, "Could not create a FIFO for " .. tostring(argv[1])
  end
  local fifo = dir .. "/f"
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
    os.remove(fifo)
    os.remove(dir)
    return nil, nil, "Failed to start " .. tostring(argv[1])
  end
  -- Blocks until the wrapper (or the timer) opens the FIFO for writing. Then read the helper's
  -- first line and the wrapper's `watching <pid>`, until the timer's `timeout` or end of file
  -- (the helper exited and the wrapper let go of the FIFO).
  local line, group, why
  local r = io.open(fifo, "r")
  if r then
    while true do
      local l = r:read("*l")
      if not l then
        break
      end
      local g = l:match("^watching (%d+)$")
      if l == "timeout" then
        why = ("Timed out after %ds waiting for %s"):format(timeout, tostring(argv[1]))
        break
      elseif g then
        group = g
      elseif not line then
        line = l
      end
      if line and (group or not line:match("^ok")) then
        break
      end
    end
    r:close()
  end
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
    os.remove(dir .. "/release")
    os.remove(dir .. "/in")
    os.remove(fifo)
    os.remove(dir)
  end
  if line and group then
    return line, { line = line, running = function() return nil end, close = close }, nil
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

--- Locate an executable binary, checking common macOS/Linux paths since the
--- Rex server's PATH may not include Homebrew or user bin directories.
---@param name string
---@param extra_paths? string[]
---@return string?
function M.which(name, extra_paths)
  if bin_cache[name] ~= nil then
    return bin_cache[name] or nil
  end
  local home = os.getenv("HOME") or ""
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

  for _, path in ipairs(candidates) do
    local res = M.exec({ "/bin/test", "-x", path }, { timeout = 2 })
    if res and res.ok then
      bin_cache[name] = path
      return path
    end
  end

  local res = M.exec({ "/bin/sh", "-lc", "command -v " .. name }, { timeout = 3 })
  if res and res.ok then
    local found = Util.trim(res.stdout)
    if found ~= "" then
      bin_cache[name] = found
      return found
    end
  end

  bin_cache[name] = false
  return nil
end

---@return string?
function M.find_git()
  return M.which("git")
end

--- Locate the `rex` CLI. The Rex server's PATH often lacks it (Rex for Mac bundles its own
--- copy), so `REX_BIN_DIR` and the app bundles are checked before the usual directories.
---@return string?
function M.find_rex_cli()
  local extra = {}
  local bin_dir = os.getenv("REX_BIN_DIR")
  if bin_dir and bin_dir ~= "" then
    extra[#extra + 1] = bin_dir .. "/rex"
  end
  local home = os.getenv("HOME") or ""
  extra[#extra + 1] = home
    .. "/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
  extra[#extra + 1] = "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
  return M.which("rex", extra)
end

function M.clear_cache()
  bin_cache = {}
end

return M
