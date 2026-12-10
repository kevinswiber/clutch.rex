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
-- Within one Lua state the lock is re-entrant, so `sync` can hold it while calling `install`,
-- `clean`, and `update`.
--
-- The holder writes a line identifying itself into `.oplock` once it has the lock. `ensure()`
-- compares that line with ours: if it changed, someone else acquired the lock (our helper was
-- killed, or the file was replaced behind our back), and `ensure()` raises an error so the
-- operation stops before its next change to the plugin root. Every destructive step calls it.
-- See docs/decisions.md (4, 14, 22 and 25).
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")

---@class ClutchManageOplock
local M = {}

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

-- Exits 0 when no one holds the lock, 75 when someone does. A shared lock never blocks another
-- probe; an acquirer that collides with one retries (see HOLD_SCRIPT).
local PROBE_SCRIPT = [[
use Fcntl qw(:flock);
open(my $fh, "<", $ARGV[0]) or exit 0;
exit(flock($fh, LOCK_SH | LOCK_NB) ? 0 : 75);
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

--- The helper this process uses: the first of `M.HELPER_ORDER` that is installed. Found once
--- and cached; `M.set_helpers` (tests) changes the order and clears the cache.
---@return {name: string, busy: integer, bin: string}?
function M.helper()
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

--- Tests: try only `order` (helper names), or the default order when nil.
---@param order? string[]
function M.set_helpers(order)
  M.HELPER_ORDER = order or { "flock", "lockf", "perl" }
  chosen = nil
end

--- Whether helper `name` is installed (tests).
---@param name string
---@return boolean
function M.available(name)
  return find_bin(name) ~= nil
end

local depth = 0
---@type ClutchProcessHolder?
local holder = nil
---@type string? the line our holder wrote into the lock file
local identity = nil

---@return string
function M.path()
  return Util.join(Config.options.root, ".oplock")
end

---@return string
local function new_id()
  return ("%d-%d-%d"):format(os.time(), math.random(100000, 999999), math.floor((os.clock() * 1000000) % 1000000))
end

--- The holder line in the lock file: `<time>-<rand>-<clock> <pid>`.
---@return string?
local function recorded()
  local content = Fs.read_file(M.path())
  return content and content:match("^([^\n]*)") or nil
end

--- How long the current holder has held the lock, from the lock file (advisory).
---@return integer?
local function held_for()
  local line = recorded()
  local t = line and tonumber(line:match("^(%d+)%-"))
  return t and math.max(0, os.time() - t) or nil
end

--- Whether another process holds the lock, without taking it.
---@return boolean held
---@return integer? age seconds the holder has held it, when known
function M.held()
  if depth > 0 then
    return false, nil
  end
  local h = M.helper()
  if not h or not Fs.fast_file_exists(M.path()) then
    return false, nil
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
  local res = Process.exec(argv, { timeout = 5 })
  if res and res.code == h.busy then
    return true, held_for()
  end
  return false, nil
end

---@param age? integer
---@return string
local function busy_message(age)
  return ("Another clutch.rex operation is running (lock %s%s)."):format(
    M.path(),
    age and (", held for " .. age .. "s") or ""
  )
end

--- Acquire the lock, or explain who holds it.
---@return boolean ok
---@return string? err
function M.acquire()
  if depth > 0 then
    -- A nested operation must not start on a lock that was lost.
    M.ensure()
    depth = depth + 1
    return true, nil
  end
  local helper = M.helper()
  if not helper then
    return false, "clutch.rex needs `flock`, `lockf`, or `perl` for its operation lock, and found none of them"
  end
  Fs.mkdir_p(Config.options.root)
  local id = new_id()
  local argv
  if helper.name == "perl" then
    argv = { helper.bin, "-e", HOLD_SCRIPT, M.path(), id }
  else
    argv = { "/bin/sh", "-c", WRAP_SCRIPT, "sh", M.path(), id, helper.name, helper.bin, tostring(helper.busy), HOLD_CMD }
  end
  local line, h, err = Process.hold(argv, 10)
  if line and h and line:match("^ok %d+$") then
    local pid = line:match("^ok (%d+)$")
    holder = h
    identity = id .. " " .. pid
    depth = 1
    return true, nil
  end
  if h then
    h.close()
  end
  if line == "busy" then
    return false, busy_message(held_for())
  end
  return false, ("Could not take the operation lock %s: %s"):format(M.path(), tostring(err or line))
end

--- Whether we still hold the lock we acquired: our helper still runs (when that can be told)
--- and the lock file still names it.
---@return boolean
local function still_ours()
  if not holder or not identity then
    return false
  end
  if holder.running() == false then
    return false
  end
  return recorded() == identity
end

--- Stop the operation if it no longer holds the lock: raises an error starting with `M.LOST`.
--- Call it before every change to the plugin root (a promote, a swap, removing a checkout, a git
--- command, writing the lockfile or the shell loaders). Does nothing when the lock isn't held
--- in this Lua state (read-only commands run without it).
---@return boolean? held nil when this state doesn't hold the lock
function M.ensure()
  if depth == 0 then
    return nil
  end
  if still_ours() then
    return true
  end
  local line = recorded()
  error(
    ("%s %s%s; stopping before changing anything else"):format(
      M.LOST,
      M.path(),
      line and line ~= identity and " (another process holds it now)" or ""
    ),
    0
  )
end

function M.release()
  if depth == 0 then
    return
  end
  depth = depth - 1
  if depth > 0 then
    return
  end
  local h = holder
  holder = nil
  identity = nil
  if h then
    h.close()
  end
end

local unpack = table.unpack or unpack

local function pack(...)
  return { n = select("#", ...), ... }
end

--- Run `fn` while holding the lock and return everything it returns. If the lock is busy,
--- returns `on_busy(err)` instead.
---@generic T
---@param fn fun(): T
---@param on_busy fun(err: string): T
---@return T
function M.with_lock(fn, on_busy)
  local ok, err = M.acquire()
  if not ok then
    return on_busy(err or "lock busy")
  end
  local res = pack(pcall(fn))
  M.release()
  if not res[1] then
    error(res[2], 0)
  end
  return unpack(res, 2, res.n)
end

return M
