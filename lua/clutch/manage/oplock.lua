-- Cross-process lock for operations that change the plugin root (install, update, clean, ...).
--
-- The lock is a directory, `<root>/.lock`: `mkdir` without `-p` either creates it or fails, so
-- only one process can hold it. A lock older than `stale_after` seconds is assumed to belong to a
-- process that died and is taken over. Within one Lua state the lock is re-entrant, so `sync` can
-- hold it while calling `install`, `clean`, and `update`.
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")

---@class ClutchManageOplock
local M = {}

local depth = 0

---@return string
function M.path()
  return Util.join(Config.options.root, ".lock")
end

---@return integer seconds
local function stale_after()
  local git_timeout = tonumber(Config.options.git and Config.options.git.timeout) or 120
  return math.max(600, git_timeout * 3)
end

---@param dir string
---@return integer?
local function lock_started(dir)
  local content = Fs.read_file(Util.join(dir, "started"))
  return content and tonumber(content:match("%d+")) or nil
end

---@param dir string
---@return boolean
local function try_mkdir(dir)
  local res = Process.exec({ "/bin/mkdir", dir }, { timeout = 5 })
  return res ~= nil and res.ok == true
end

--- Whether another process holds a live (not stale) lock, without taking it.
---@return boolean held
---@return integer? age seconds the lock has been held
function M.held()
  if depth > 0 then
    return false, nil
  end
  local dir = M.path()
  if not Fs.is_dir(dir) then
    return false, nil
  end
  local started = lock_started(dir)
  local age = started and (os.time() - started) or nil
  if age and age > stale_after() then
    return false, age
  end
  return true, age
end

--- Acquire the lock, or explain who holds it.
---@return boolean ok
---@return string? err
function M.acquire()
  if depth > 0 then
    depth = depth + 1
    return true, nil
  end
  local dir = M.path()
  Fs.mkdir_p(Config.options.root)
  for attempt = 1, 2 do
    if try_mkdir(dir) then
      Fs.write_file(Util.join(dir, "started"), tostring(os.time()) .. "\n")
      depth = 1
      return true, nil
    end
    local started = lock_started(dir)
    local age = started and (os.time() - started) or nil
    if attempt == 1 and age and age > stale_after() then
      Util.log("warn", ("Removing stale clutch.rex lock %s (held for %ds)"):format(dir, age))
      Fs.rm_rf(dir)
    else
      return false,
        ("Another clutch.rex operation is running (lock %s%s). If none is, delete that directory."):format(
          dir,
          age and (", held for " .. age .. "s") or ""
        )
    end
  end
  return false, "Could not create lock " .. dir
end

function M.release()
  if depth == 0 then
    return
  end
  depth = depth - 1
  if depth == 0 then
    Fs.rm_rf(M.path())
  end
end

--- Run `fn` while holding the lock. If the lock is busy, returns `on_busy(err)` instead.
---@generic T
---@param fn fun(): T
---@param on_busy fun(err: string): T
---@return T
function M.with_lock(fn, on_busy)
  local ok, err = M.acquire()
  if not ok then
    return on_busy(err or "lock busy")
  end
  local pok, result = pcall(fn)
  M.release()
  if not pok then
    error(result, 0)
  end
  return result
end

return M
