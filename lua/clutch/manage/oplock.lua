-- Cross-process lock for operations that change the plugin root (install, update, clean, ...).
--
-- The lock is an OS file lock (`flock(2)`, exclusive) on `<root>/.oplock`, held by a small
-- helper process for as long as the operation runs: `flock(1)` (util-linux or BusyBox) if it is
-- installed, else `lockf -k` (macOS, BSD), else `perl`. All three take `flock(2)` locks, so they
-- exclude each other. Lua itself can't lock a file, so the helper takes the lock, prints `ok`,
-- and then waits for end of file on its standard input.
-- Releasing the lock closes that input; the helper exits and the kernel drops the lock. If the
-- process running the operation dies, or Rex stops the action or script that started the
-- helper, the helper's input closes or the helper is stopped, and the lock goes with it. So a
-- lock is held exactly while its operation runs: there is no staleness, no takeover, and nothing
-- to clean up. The file itself is never removed or replaced.
--
-- The lock is re-entrant within the `with_lock` call that took it, so `sync` can hold it while
-- calling `install`, `clean`, and `update`. Re-entry is tied to that call (its frame on the Lua
-- stack), not to the Lua state: Rex can stop an action without unwinding its stack, and the
-- next action in the same state must take the lock anew rather than re-enter a dead hold. The
-- dead hold is retired, and an interrupted operation that resumes is fenced.
--
-- On Windows the helper is `cmd.exe`, and the lock is the file held open for writing: Windows
-- lets one program at a time do that, and still lets others read the file (`Win.HOLD`). The
-- rest is the same: the lock lasts exactly as long as the helper, which ends when its input does.
--
-- The native helper, when there is one, takes the same lock on each system with no shell around
-- it (docs/native-helper.md), so a process that has one and a process that hasn't exclude each
-- other. The helpers above are tried as usual when it doesn't start; an error it reports is
-- final.
--
-- The holder writes a line identifying itself into `.oplock` once it has the lock. `ensure()`
-- compares that line with ours: if it changed, someone else acquired the lock (our helper was
-- killed, or the file was replaced behind our back), and `ensure()` raises an error so the
-- operation stops before its next change to the plugin root. Every destructive step calls it.
-- See docs/decisions.md (4, 14, 22 and 25).
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Native = require("clutch.core.native")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local Win = require("clutch.core.win")

---@class ClutchManageOplock
local M = {}

--- Called with a hold's identity (its line in the lock file) each time this Lua state takes the
--- lock anew, never on re-entry. A background run sets it to record that it is the holder
--- (`Job.note_lock`), so a start refused meanwhile can show that run. A listener that raises
--- doesn't fail the acquisition.
---@type fun(identity: string)?
M.on_acquire = nil

--- Called with a hold's identity when its last level is released, before the helper is closed
--- (so while this state still has the lock, unless it lost it): the place to take back what
--- `on_acquire` recorded (`Job.clear_lock`), so that nothing names this hold once the lock is
--- free. Not called for a hold that was retired or whose process died. A listener must change
--- nothing but what is its own: it also runs for a hold that lost the lock. One that raises
--- doesn't keep the lock held.
---@type fun(identity: string)?
M.on_release = nil

--- Prefix of the error `ensure()` raises when the lock was lost.
M.LOST = "clutch.rex lost the operation lock"

-- Takes the lock, retrying for 50 ms (a `held()` probe holds a shared lock for a few
-- microseconds), records who holds it, and holds it until standard input closes.
local HOLD_SCRIPT = [[
use Fcntl qw(:flock);
my ($path, $id) = @ARGV;
$| = 1;
open(my $fh, ">>", $path) or do { print "error $!\n"; exit 2 };
my $got = 0;
for (1 .. 5) {
  if (flock($fh, LOCK_EX | LOCK_NB)) { $got = 1; last }
  select(undef, undef, undef, 0.01);
}
if (!$got) { print "busy\n"; exit 75 }
truncate($fh, 0);
my $old = select($fh); $| = 1; select($old);
print $fh "$id $$\n";
print "ok $$\n";
close(STDOUT);
1 while sysread(STDIN, my $buf, 4096);
exit 0;
]]

-- Exits 0 when no one holds the lock, 75 when someone does, and 2 with the reason when it can't
-- tell. A shared lock never blocks another probe; an acquirer that collides with one retries
-- (see HOLD_SCRIPT).
local PROBE_SCRIPT = [[
use Errno qw(ENOENT EWOULDBLOCK);
use Fcntl qw(:flock);
sub unknown { print STDERR "$!\n"; exit 2 }
open(my $fh, "<", $ARGV[0]) or ($! == ENOENT ? exit 0 : unknown());
exit 0 if flock($fh, LOCK_SH | LOCK_NB);
exit 75 if $! == EWOULDBLOCK;
unknown();
]]

-- The command `flock(1)` or `lockf(1)` runs once it holds the lock: record who holds it (the
-- file is truncated in place, never replaced), report `ok <pid>`, and become `cat`, which holds
-- the lock (with the tool waiting on it) until standard input closes.
local HOLD_CMD = 'printf "%s %s\\n" "$1" "$$" >"$2" || exit 2; echo "ok $$"; exec cat >/dev/null'

-- Runs `flock(1)` or `lockf(1)` with HOLD_CMD, trying a non-blocking lock up to five times
-- 10 ms apart (like HOLD_SCRIPT), and prints `busy` when the tool keeps reporting the lock
-- busy (exit status $5: 1 for `flock -n`, 75 for `lockf -t 0`). Any other status (an error,
-- or the holder's own exit once released) is passed on. Standard input passes through to `cat`;
-- when this shell exits, the process that started it closes that input, so the lock never
-- outlives it. `: >>` creates the file without truncating it, and fails early if it can't be
-- opened, so that an error isn't mistaken for "busy".
local WRAP_SCRIPT = [[
PATH=/usr/bin:/bin:$PATH
f=$1 id=$2 tool=$3 bin=$4 busy=$5
: >>"$f" || { echo "error cannot open $f"; exit 2; }
i=0
while :; do
  if [ "$tool" = flock ]; then
    "$bin" -n "$f" /bin/sh -c "$6" sh "$id" "$f"
  else
    "$bin" -k -s -t 0 "$f" /bin/sh -c "$6" sh "$id" "$f"
  fi
  c=$?
  [ "$c" -eq "$busy" ] || exit "$c"
  i=$((i + 1))
  if [ "$i" -ge 5 ]; then echo busy; exit 75; fi
  sleep 0.01
done
]]

--- The helpers, in the order they are tried. `busy` is the tool's exit status when the lock is
--- held by someone else.
local HELPERS = {
  flock = { name = "flock", busy = 1 },
  lockf = { name = "lockf", busy = 75 },
  perl = { name = "perl", busy = 75 },
}
M.HELPER_ORDER = { "flock", "lockf", "perl" }

local BIN_DIRS = { "/usr/bin", "/bin", "/usr/local/bin", "/opt/homebrew/bin", "/usr/sbin", "/sbin" }

---@type table|false|nil the helper this process uses, once found (false: none)
local chosen = nil

--- Find `name` in the usual directories by opening it, which costs no process.
---@param name string
---@return string?
local function find_bin(name)
  for _, dir in ipairs(BIN_DIRS) do
    local path = dir .. "/" .. name
    local f = io.open(path, "r")
    if f then
      f:close()
      return path
    end
  end
  return nil
end

--- How often taking the lock is tried on Windows while the file is reported busy. A probe
--- (`locked`) or a virus scanner has it open for an instant; the helpers elsewhere retry inside.
M.WINDOWS_TRIES = 3

--- The helper this process uses when there is no native one: the first of `M.HELPER_ORDER` that
--- is installed (on Windows, always `cmd.exe`). Found once and cached; `M.set_helpers` (tests)
--- changes the order and clears the cache.
---@return {name: string, busy: integer, bin: string}?
local function system_helper()
  if chosen == nil and Platform.windows then
    chosen = { name = "cmd", busy = 75, bin = Win.comspec() }
  end
  if chosen == nil then
    chosen = false
    for _, name in ipairs(M.HELPER_ORDER) do
      local bin = find_bin(name)
      if bin then
        chosen = { name = name, busy = HELPERS[name].busy, bin = bin }
        break
      end
    end
  end
  return chosen or nil
end

--- Whether the native helper is tried first; `M.set_helpers` with an order turns it off.
local try_native = true

--- The helper this process uses: the native one, or the system's.
---@return {name: string, busy: integer, bin: string}?
function M.helper()
  -- With `lock.held`, or whether another process holds it couldn't be told.
  local native = try_native and Native.has("lock.held") and Native.command("lock")
  if native then
    return { name = "native", busy = 75, bin = native[1] }
  end
  return system_helper()
end

--- Tests: try only `order` (helper names), or the default order when nil.
---@param order? string[]
function M.set_helpers(order)
  M.HELPER_ORDER = order or { "flock", "lockf", "perl" }
  try_native = order == nil
  chosen = nil
end

local NO_HELPER = "clutch.rex needs `flock`, `lockf`, or `perl` for its operation lock, and found none of them"
local NOT_TAKEN = "Could not take the operation lock %s: %s"

--- Whether helper `name` is installed (tests).
---@param name string
---@return boolean
function M.available(name)
  return find_bin(name) ~= nil
end

---@class ClutchOplockHold
---@field holder ClutchProcessHolder the helper holding the lock
---@field identity string the line the helper wrote into the lock file
---@field depth integer re-entry depth
---@field frame? function the function `with_lock` runs its operation in; nil for a bare `acquire()`
---@field changes table[] what operations under this hold changed that a config load reads (see
--- `clutch.manage` `note_change`). Belongs to the acquisition: a nested operation re-enters the
--- hold and adds to it, a new acquisition starts with an empty list, and a hold retired after Rex
--- stopped its action takes its list with it (review 9).

-- The lock this Lua state holds, if any. A hold taken by `with_lock` belongs to that call: code
-- re-enters it only while that call's `frame` is on the stack. Rex can stop an action (after 30
-- seconds) without unwinding its Lua stack, so `with_lock` never gets to release; the next
-- `with_lock`, from another action, doesn't find the frame on its stack and retires the hold
-- instead of re-entering it (see `acquire_hold`).
---@type ClutchOplockHold?
local current = nil

-- Frames of holds that were retired while their operation hadn't released them. Code running
-- inside one of them (an interrupted operation that resumes) is fenced: `ensure()` raises.
---@type table<function, boolean>
local retired = {}

-- `active()` returns this when the running code belongs to a retired hold.
local RETIRED = {}

---@return string
function M.path()
  return Util.join(Config.options.root, ".oplock")
end

---@return string
local function new_id()
  return ("%d-%d-%d"):format(os.time(), math.random(100000, 999999), math.floor((os.clock() * 1000000) % 1000000))
end

--- The holder line in the lock file: `<time>-<rand>-<clock> <pid>` (the pid is 0 on Windows,
--- where `cmd` doesn't know its own, and the line ends with a carriage return).
---@return string?
local function recorded()
  local content = Fs.read_file(M.path())
  local line = content and content:match("^([^\r\n]*)")
  return line and (line:gsub("%s+$", "")) or nil
end

--- How long the current holder has held the lock, from the lock file (advisory).
---@return integer?
local function held_for()
  local line = recorded()
  local t = line and tonumber(line:match("^(%d+)%-"))
  return t and math.max(0, os.time() - t) or nil
end

--- The hold the running code belongs to: `current` when this code runs inside it (inside its
--- `with_lock` call, or anywhere for a bare `acquire()`), `RETIRED` when it runs inside a hold
--- that was retired, else nil (this code doesn't hold the lock).
---@return ClutchOplockHold|table|nil
local function active()
  if current and current.frame == nil then
    return current
  end
  if not current and next(retired) == nil then
    return nil
  end
  local level = 2
  while true do
    local info = debug.getinfo(level, "f")
    if not info then
      return nil
    end
    local fn = info.func
    if fn ~= nil then
      if current and fn == current.frame then
        return current
      end
      if retired[fn] then
        return RETIRED
      end
    end
    level = level + 1
  end
end

--- Whether we still hold the lock of `hold`: its helper still runs (when that can be told) and
--- the lock file still names it.
---@param hold ClutchOplockHold
---@return boolean
local function still_ours(hold)
  if hold.holder.running() == false then
    return false
  end
  return recorded() == hold.identity
end

---@return string
local function lost_message()
  local line = recorded()
  return ("%s %s%s; stopping before changing anything else"):format(
    M.LOST,
    M.path(),
    line and (not current or line ~= current.identity) and " (another process holds it now)" or ""
  )
end

--- Close a hold's helper, which releases its lock if it still has it.
---@param hold ClutchOplockHold
local function close(hold)
  pcall(hold.holder.close)
end

--- What a probe's exit status says: 0 is free, the helper's `busy` is held, and anything else
--- (it didn't start, timed out, or failed) is no answer.
---@param h {name: string, busy: integer}
---@param res ClutchProcessResult?
---@param err string?
---@return boolean? held
---@return string? why with a nil `held`, why it can't be told
local function probed(h, res, err)
  if res and not res.timed_out then
    if res.code == 0 then
      return false, nil
    elseif res.code == h.busy then
      return true, nil
    end
  end
  local why = err or "it didn't start"
  if res then
    why = res.timed_out and "it timed out" or Util.trim(res.stderr or "")
    if why == "" then
      why = "exit status " .. tostring(res.code)
    end
  end
  return nil, ("`%s` could not check %s: %s"):format(h.name, M.path(), why)
end

--- Whether anyone (this process's own helper included) holds the kernel lock on `.oplock`,
--- without changing its contents. Nil when that can't be told, which is never "no": the lock is
--- free only when there is no file or a probe got it.
---@return boolean? held
---@return string? why with a nil `held`, why it can't be told
local function locked()
  local h = M.helper()
  if h and h.name == "native" then
    local held = Native.call("lock.held", M.path())
    if held then
      if held[1] == "yes" or held[1] == "no" then
        return held[1] == "yes", nil
      end
      Native.reject("what it said about the operation lock is neither yes nor no")
    end
    h = system_helper()
  end
  -- The probes below open the file for reading. A tool's exit status for a file it can't open
  -- may be the one for "busy" (BusyBox's `flock`), so that is found out here.
  local present, unreadable = Fs.present(M.path())
  if not present then
    return false, nil
  end
  if unreadable then
    return nil, unreadable
  end
  if not h then
    return nil, NO_HELPER
  end
  if h.name == "cmd" then
    -- Win.HOLD denies other writers. Opening the existing file for update proves it
    -- is free without spawning a console. Never truncate it or infer busy from an error.
    local f = io.open(M.path(), "r+")
    if f then
      f:close()
      return false, nil
    end
    return probed(h, Win.exec(Win.PROBE, { A = M.path() }, { timeout = 5 }))
  end
  local argv
  if h.name == "flock" then
    argv = { h.bin, "-n", "-s", M.path(), "/bin/sh", "-c", "exit 0" }
  elseif h.name == "lockf" then
    -- No shared mode: an exclusive try that releases at once (an acquirer retries over it).
    argv = { h.bin, "-k", "-s", "-t", "0", M.path(), "/bin/sh", "-c", "exit 0" }
  else
    argv = { h.bin, "-e", PROBE_SCRIPT, M.path() }
  end
  return probed(h, Process.exec(argv, { timeout = 5 }))
end

---@param why string?
---@return string
local function unknown_message(why)
  return "Could not tell whether another clutch.rex operation is running: " .. tostring(why)
end

--- Whether another process holds the lock, without taking it. Nil when that can't be told (the
--- lock file can't be read, or the probe failed): that isn't "no", so compare with `false`
--- before going on as if the lock were free.
---@return boolean? held
---@return integer? age seconds the holder has held it, when known
---@return string? holder the holder's line in the lock file, when it could be read
---@return string? err with a nil `held`, a message that says why it can't be told
function M.held()
  local a = active()
  if a and a ~= RETIRED then
    return false, nil, nil, nil
  end
  local held, why = locked()
  if held then
    return true, held_for(), recorded(), nil
  elseif held == nil then
    return nil, nil, nil, unknown_message(why)
  end
  return false, nil, nil, nil
end

--- Have `helper` take the lock, recording `id` as its holder.
---@param helper {name: string, busy: integer, bin: string}
---@param id string
---@return string? line what the helper said: `ok <pid>`, `busy`, or an error
---@return ClutchProcessHolder? holder
---@return string? err
local function take(helper, id)
  local argv, env
  local tries = 1
  if helper.name == "native" then
    argv = { helper.bin, "lock", M.path(), id }
  elseif helper.name == "cmd" then
    argv, env = Win.command(Win.HOLD, { A = M.path() }, { values = { ID = id } })
    if not argv then
      return nil, nil, tostring(env)
    end
    tries = M.WINDOWS_TRIES
  elseif helper.name == "perl" then
    argv = { helper.bin, "-e", HOLD_SCRIPT, M.path(), id }
  else
    argv =
      { "/bin/sh", "-c", WRAP_SCRIPT, "sh", M.path(), id, helper.name, helper.bin, tostring(helper.busy), HOLD_CMD }
  end
  ---@cast env table<string, string>?
  local line, h, err
  for try = 1, tries do
    line, h, err = Process.hold(argv, 10, env and { env = env } or nil)
    if line ~= "busy" or try == tries then
      break
    end
    -- That helper has said `busy` and is ending; the next try starts another.
    if h then
      h.close()
    end
  end
  return line, h, err
end

---@param age? integer
---@return string
local function busy_message(age)
  return ("Another clutch.rex operation is running (lock %s%s)."):format(
    M.path(),
    age and (", held for " .. age .. "s") or ""
  )
end

--- Acquire the lock for `frame` (see `ClutchOplockHold`), re-entering the hold the running code
--- belongs to, or explain who holds it.
---@param frame? function
---@return ClutchOplockHold? hold
---@return string? err
local function acquire_hold(frame)
  local a = active()
  if a == RETIRED then
    -- An operation whose hold was retired resumed: it must not start anything new.
    error(lost_message(), 0)
  end
  if a then
    -- A nested operation must not start on a lock that was lost.
    if not still_ours(a) then
      error(lost_message(), 0)
    end
    a.depth = a.depth + 1
    return a, nil
  end
  if current then
    -- This state holds the lock for an operation that isn't on this stack. If its helper still
    -- runs and still holds the lock, that operation is still going (in another coroutine): we
    -- are busy. Otherwise its invocation ended without releasing (Rex stopped the action):
    -- retire the hold, so a resumed operation is fenced, and take the lock anew. Outside Rex
    -- the helper's liveness is unknown (nil): then the kernel lock decides. Held while the lock
    -- file still names our hold means our helper still holds it, so a coroutine that yielded
    -- inside `with_lock` keeps its lock. It keeps it too when that can't be told either.
    local alive, why = current.holder.running(), nil
    if alive == nil then
      alive, why = locked()
    end
    if alive == nil then
      return nil, unknown_message(why)
    end
    if alive and recorded() == current.identity then
      return nil, busy_message(held_for())
    end
    if current.frame then
      retired[current.frame] = true
    end
    local old = current
    current = nil
    close(old)
  end
  local helper = M.helper()
  if not helper then
    return nil, NO_HELPER
  end
  local _, root_err = Fs.mkdir_p(Config.options.root)
  -- Every helper opens the file for writing and empties it, and would do that to a link's target.
  local link, unknown = Fs.is_symlink(M.path())
  if link then
    return nil, ("%s is a link, and the operation lock has to be a file of its own. Remove the link"):format(M.path())
  elseif unknown then
    return nil, NOT_TAKEN:format(M.path(), root_err or unknown)
  end
  local id = new_id()
  local line, h, err = take(helper, id)
  local fallback = helper.name == "native" and system_helper() or nil
  local answered = line and (line == "busy" or line:match("^ok %d+$") or line:match("^error "))
  if fallback and not answered then
    -- It didn't start, or said nothing it should. The kernel keeps one holder whichever helper
    -- asks, so asking again another way is safe. An error is an answer: it looked at the file
    -- and won't have it (a link, say), and the others would open it all the same.
    Util.log("warn", "The native helper could not take the operation lock: " .. tostring(err or line))
    if h then
      h.close()
    end
    helper = fallback
    line, h, err = take(helper, id)
  end
  if line and h and line:match("^ok %d+$") then
    local pid = line:match("^ok (%d+)$")
    current = { holder = h, identity = id .. " " .. pid, depth = 1, frame = frame, changes = {} }
    if M.on_acquire then
      pcall(M.on_acquire, current.identity)
    end
    return current, nil
  end
  if h then
    h.close()
  end
  local why = tostring(err or line):gsub("^error ", "")
  if line == "busy" then
    ---@type boolean?
    local held = true
    if helper.name == "cmd" then
      -- `Win.HOLD` says so whenever it can't open the file for writing: also when the path is too
      -- long for `cmd` or can't be reached, whether or not an old lock file is there.
      held, unknown = locked()
    end
    if held then
      return nil, busy_message(held_for())
    end
    -- Its holder may also have let go after the last try.
    why = unknown
      or root_err
      or "nothing holds it now, but Windows couldn't open it. Try again. If that doesn't help, its path may be too long"
  end
  return nil, NOT_TAKEN:format(M.path(), why)
end

--- Acquire the lock, or explain who holds it. A bare `acquire()` isn't tied to a call: until
--- `release()`, everything in this Lua state re-enters it. Operations use `with_lock`.
---@return boolean ok
---@return string? err
function M.acquire()
  local hold, err = acquire_hold(nil)
  return hold ~= nil, err
end

--- Stop the operation if it no longer holds the lock: raises an error starting with `M.LOST`.
--- Call it before every change to the plugin root (a promote, a swap, removing a checkout, a git
--- command, writing the lockfile or the shell loaders). Does nothing when the running code
--- doesn't hold the lock (read-only commands run without it).
---@return boolean? held nil when this code doesn't hold the lock
function M.ensure()
  local a = active()
  if a == nil then
    return nil
  end
  if a ~= RETIRED and still_ours(a) then
    return true
  end
  error(lost_message(), 0)
end

--- The hold the running code belongs to (see `active`), or nil when it holds none or belongs to
--- a retired hold. Tied to the call stack like re-entry is, never to a counter, so an operation
--- Rex stopped without unwinding can't make a later one look nested.
---@return ClutchOplockHold?
function M.current()
  local a = active()
  if a == nil or a == RETIRED then
    return nil
  end
  return a
end

--- Release one level of `hold`; the last one closes its helper. Nothing if it was retired.
---@param hold ClutchOplockHold
local function release_hold(hold)
  if current ~= hold then
    return
  end
  hold.depth = hold.depth - 1
  if hold.depth > 0 then
    return
  end
  if M.on_release then
    pcall(M.on_release, hold.identity)
  end
  current = nil
  close(hold)
end

--- Release a bare `acquire()` (or one level of the hold this state has).
function M.release()
  if current then
    release_hold(current)
  end
end

local function pack(...)
  return { n = select("#", ...), ... }
end

--- Run `fn(hold)` while holding the lock and return everything it returns. If the lock is busy,
--- returns `on_busy(err)` instead. `hold` is this acquisition (the outer one when re-entered):
--- `hold.depth == 1` inside `fn` means this call took the lock.
---@generic T
---@param fn fun(hold: ClutchOplockHold): T, any?
---@param on_busy fun(err: string): T, any?
---@return T
---@return any ...
function M.with_lock(fn, on_busy)
  -- The hold belongs to this call: code re-enters it only while `frame` is on the stack. Not a
  -- tail call, so `frame` stays on the stack while `fn` runs.
  local hold, err
  local function frame()
    -- Only called once `hold` is set.
    ---@cast hold -?
    local res = pack(fn(hold))
    return res
  end
  hold, err = acquire_hold(frame)
  if not hold then
    return on_busy(err or "lock busy")
  end
  local ok, res = pcall(frame)
  release_hold(hold)
  if not ok then
    error(res, 0)
  end
  return unpack(res, 1, res.n)
end

return M
