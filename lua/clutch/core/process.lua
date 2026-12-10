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

-- `kill_tree PID...`: kill each process and all its descendants. The whole tree is listed before
-- anything is killed, so no descendant is reparented away first. Uses `ps -A -o pid= -o ppid=`,
-- which procps, BSD, and BusyBox `ps` all accept, rather than process groups: `dash` turns job
-- control off without a terminal.
local KILL_TREE = [[
tree() {
  echo "$1"
  for c in $(ps -A -o pid= -o ppid= 2>/dev/null | awk -v p="$1" '$2 == p { print $1 }'); do
    tree "$c"
  done
}
kill_tree() {
  pids=
  for p in "$@"; do pids="$pids $(tree "$p")"; done
  kill -KILL $pids 2>/dev/null
}
]]

-- Outside Rex, `M.hold` starts the helper under HOLD_WRAPPER with `io.popen(..., "w")`, so the
-- helper's standard input is the pipe this process writes to, and reads the helper's first line
-- from a FIFO. Lua can't mark the pipe close-on-exec, so a child this process starts later
-- (`os.execute`, say) can inherit its write end and keep the helper running after this process
-- exits. The wrapper therefore also starts a watchdog that kills the helper and everything it
-- started (KILL_TREE) once this process (the wrapper's parent) is gone, checked every second.
--
-- HOLD_SETUP makes a private directory holding the FIFO and starts a timer, independent of the
-- wrapper, that writes `timeout` into the FIFO after $1 seconds. Whatever happens to the wrapper
-- or the helper, the reader's blocking open and reads end by then. Once the reader is done it
-- removes the directory, and the timer's late write fails without creating anything. Prints
-- `<dir> <timer pid>`.
local HOLD_SETUP = [[
d=$(mktemp -d "${TMPDIR:-/tmp}/clutch-hold.XXXXXX") || exit 1
mkfifo -m 600 "$d/f" || { rmdir "$d"; exit 1; }
( sleep "$1"; printf 'timeout\n' 1<>"$d/f" ) </dev/null >/dev/null 2>&1 &
echo "$d $!"
]]

-- Runs the helper ($2...) with standard input from the owner's pipe and standard output to the
-- FIFO in $1, then starts the watchdog and reports `watching <pid>`
-- on the FIFO. The reader acknowledges an acquisition only after both the helper's line and that
-- report, so a helper whose watchdog couldn't start is never handed out. When the helper exits
-- (released, or it failed), the wrapper stops the watchdog and exits.
local HOLD_WRAPPER = KILL_TREE .. [[
d=$1; shift
owner=$PPID
exec 3<&0 </dev/null
exec >"$d/f" 2>/dev/null || exit 1
"$@" <&3 3<&- &
h=$!
exec 3<&-
(
  while kill -0 "$owner" 2>/dev/null && kill -0 "$h" 2>/dev/null; do sleep 1; done
  kill -0 "$h" 2>/dev/null && kill_tree "$h"
) </dev/null >/dev/null 2>&1 &
w=$!
trap '' PIPE
echo "watching $h"
wait "$h"
kill "$w" 2>/dev/null
exit 0
]]

---@class ClutchProcessHolder
---@field line string the first line the helper printed
---@field running fun(): boolean? whether the helper still runs (nil when that can't be told cheaply)
---@field close fun() close the helper's standard input and wait for it to exit

--- Start a helper that keeps running until its standard input is closed (or the process that
--- started it goes away), and wait for the first line it prints. Used for helpers that hold
--- something for as long as they live, such as an OS file lock (see `clutch.manage.oplock`).
---
--- Inside Rex the helper is started with `rex.exec.start` (`stdin = true`); Rex stops it when
--- the action, handler, or script that started it finishes. Outside Rex it is started with
--- `io.popen(..., "w")` under HOLD_WRAPPER, its standard output sent to a FIFO this function
--- reads; it sees end of file on standard input when this process exits, and a watchdog kills it
--- if a child of this process kept that input open. Waiting for its line is bounded by `timeout`
--- either way. Never goes through `M._backend`.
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
  local dir = setup and setup.ok and setup.stdout:match("^(/%S+)")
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
  -- (the wrapper and the helper exited).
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
  os.remove(fifo)
  os.remove(dir)
  local closed = false
  local function close()
    if not closed then
      closed = true
      p:close()
    end
  end
  if line and group then
    return line, { line = line, running = function() return nil end, close = close }, nil
  end
  -- No acquisition to acknowledge: make sure the helper is gone (it may hold what it was started
  -- for, or hang) before waiting for the wrapper.
  if group or (line and line:match("^ok (%d+)")) then
    fallback_exec({
      "/bin/sh", "-c", KILL_TREE .. 'kill_tree $1 $2; exit 0',
      "sh", group or "", line and line:match("^ok (%d+)") or "",
    })
  end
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
