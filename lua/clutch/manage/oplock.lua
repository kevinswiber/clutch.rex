-- Cross-process lock for operations that change the plugin root (install, update, clean, ...).
--
-- The lock is an OS file lock (`flock(2)`, exclusive) on `<root>/.oplock`, held by a small
-- helper process (`perl`) for as long as the operation runs. Lua itself can't lock a file, so
-- the helper takes the lock, prints `ok`, and then waits for end of file on its standard input.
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

--- Exit status of the helper when the lock is busy (EX_TEMPFAIL).
local BUSY = 75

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

local depth = 0
---@type ClutchProcessHolder?
local holder = nil
---@type string? the line our holder wrote into the lock file
local identity = nil

---@return string
function M.path()
  return Util.join(Config.options.root, ".oplock")
end

---@return string?
local function perl()
  return Process.which("perl")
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
  local bin = perl()
  if not bin or not Fs.exists(M.path()) then
    return false, nil
  end
  local res = Process.exec({ bin, "-e", PROBE_SCRIPT, M.path() }, { timeout = 5 })
  if res and res.code == BUSY then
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
  local bin = perl()
  if not bin then
    return false, "clutch.rex needs `perl` for its operation lock, and none was found"
  end
  Fs.mkdir_p(Config.options.root)
  local id = new_id()
  local line, h, err = Process.hold({ bin, "-e", HOLD_SCRIPT, M.path(), id }, 10)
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
