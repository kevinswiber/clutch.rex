-- Staging a crashed lock holder, for the tests of `clutch.manage.oplock` and of the operations
-- that hold it.

local Fs = require("clutch.core.fs")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")

local M = {}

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
  local content = Fs.read_file(lock)
  local pid = (content or ""):match("^%S+ (%d+)")
  assert(pid, "the lock file names its holder: " .. tostring(content))
  local probe = other_process()
  assert(probe.path() == lock, "not the operation lock: " .. tostring(lock))
  local res = Process.exec({ "/bin/kill", "-KILL", pid }, { timeout = 5 })
  assert(res and res.ok, Util.inspect(res))
  for _ = 1, 250 do
    if not probe.held() then
      return
    end
    Process.exec({ "sleep", "0.02" }, { timeout = 5 })
  end
  error("the lock " .. lock .. " is still held 5 seconds after its holder was killed")
end

return M
