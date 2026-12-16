-- Staging a crashed lock holder, for the tests of `clutch.manage.oplock` and of the operations
-- that hold it.

local Fs = require("clutch.core.fs")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")

local M = {}
local windows = require("clutch.core.platform").windows

-- cmd records pid 0. Keep the actual hold by identity (the native helper's too, which gets it
-- as an argument) so we can close its stdin without notifying the lock module or targeting an
-- unrelated process.
local holders = setmetatable({}, { __mode = "v" })
if windows then
  local hold = Process.hold
  Process.hold = function(argv, timeout, opts)
    local line, h, err = hold(argv, timeout, opts)
    local id = opts and opts.env and opts.env.CLUTCH_ID or argv[2] == "lock" and argv[4]
    if h and line and line:match("^ok %d+$") and id then
      holders[id] = h
    end
    return line, h, err
  end
end

--- A separate copy of the lock module with no hold of its own: what another process sees.
local function other_process()
  local saved = package.loaded["clutch.manage.oplock"]
  package.loaded["clutch.manage.oplock"] = nil
  local copy = require("clutch.manage.oplock")
  package.loaded["clutch.manage.oplock"] = saved
  return copy
end

--- Kill the process that holds the lock now, as if its operation's process crashed, and return
--- once the lock is free.
---
--- The kernel frees the lock when the last process that has the lock file open exits. The lock
--- file names the command that `flock` or `lockf` runs while holding the lock; the tool has the
--- file open too, and exits only when it notices that its command is gone. On a busy machine
--- that can take longer than an acquirer's retries (about 50 ms), so a caller that tried the
--- lock right after the kill would sometimes find it busy.
---@param lock string the lock file (`Oplock.path()`)
function M.kill_holder(lock)
  local content = assert(Fs.read_file(lock))
  local id, pid = content:match("^(%S+) (%d+)")
  assert(pid, "the lock file names its holder: " .. tostring(content))
  local probe = other_process()
  assert(probe.path() == lock, "not the operation lock: " .. tostring(lock))
  if windows then
    local h = assert(holders[id], "missing test holder for " .. id)
    h.close()
    assert(probe.held() == false, "holder did not release the Windows lock")
    return
  end
  assert(tonumber(pid) > 1)
  local res = Process.exec({ "/bin/kill", "-KILL", pid }, { timeout = 5 })
  assert(res and res.ok, Util.inspect(res))
  for _ = 1, 250 do
    if probe.held() == false then
      return
    end
    Process.exec({ "sleep", "0.02" }, { timeout = 5 })
  end
  error("the lock " .. lock .. " is still held 5 seconds after its holder was killed")
end

--- Make the lock file unreadable for this process. Returns a function that undoes it.
---
--- Windows only pretends, in `io.open`, which the native helper doesn't go through: this state's
--- lock module does without it meanwhile.
---@param lock string
---@return fun()
function M.unreadable(lock)
  local restore = require("helpers.host").restrict(lock, "000", "644")
  if not windows then
    return restore
  end
  local Oplock = require("clutch.manage.oplock")
  Oplock.set_helpers({})
  return function()
    Oplock.set_helpers(nil)
    restore()
  end
end

return M
