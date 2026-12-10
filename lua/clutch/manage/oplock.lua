-- Cross-process lock for operations that change the plugin root (install, update, clean, ...).
--
-- The lock is a directory, `<root>/.lock`: `mkdir` without `-p` either creates it or fails, so
-- only one process can hold it. Its owner writes `<root>/.lock/started` right away: the time it
-- took the lock and a random token that identifies this holder. Within one Lua state the lock is
-- re-entrant, so `sync` can hold it while calling `install`, `clean`, and `update`.
--
-- A lock is stale when its `started` time is older than `stale_after` seconds, or when it has no
-- readable `started` and the directory itself is older than `GRACE` seconds (its owner died
-- between `mkdir` and writing the file). A stale lock is taken over by renaming it aside to a
-- name of our own first, so of several contenders only one gets it; the one that does checks it
-- moved the same lock it judged stale before deleting it, and puts it back otherwise. Release
-- removes the lock only while its token is ours. See docs/decisions.md (4 and 14).
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")

---@class ClutchManageOplock
local M = {}

--- Seconds a lock without a readable `started` file may exist before it counts as stale.
M.GRACE = 120

local depth = 0
---@type string? our token while we hold the lock
local token = nil

---@return string
function M.path()
  return Util.join(Config.options.root, ".lock")
end

---@return integer seconds
local function stale_after()
  local git_timeout = tonumber(Config.options.git and Config.options.git.timeout) or 120
  return math.max(600, git_timeout * 3)
end

---@return string
local function new_token()
  return ("%d-%d-%d"):format(os.time(), math.random(100000, 999999), math.floor((os.clock() * 1000000) % 1000000))
end

--- What a lock directory says about its holder: the raw `started` content, the time in it, and
--- the token after it (absent in locks written by older versions).
---@param dir string
---@return {raw?: string, started?: integer, token?: string}
local function read_lock(dir)
  local raw = Fs.read_file(Util.join(dir, "started"))
  if not raw then
    return {}
  end
  local started, tok = raw:match("^%s*(%d+)%s*(%S*)")
  return { raw = raw, started = tonumber(started), token = tok ~= "" and tok or nil }
end

--- Whether a directory was last modified more than `seconds` ago (`find -mmin`, which works the
--- same with BSD and GNU find; Lua itself can't stat).
---@param dir string
---@param seconds integer
---@return boolean
local function older_than(dir, seconds)
  local minutes = math.max(1, math.ceil(seconds / 60))
  local res = Process.exec(
    { "/usr/bin/find", dir, "-maxdepth", "0", "-type", "d", "-mmin", "+" .. minutes },
    { timeout = 5 }
  )
  return res ~= nil and res.ok and Util.trim(res.stdout or "") ~= ""
end

--- Whether the lock in `dir`, described by `info` (from `read_lock`), is stale.
---@param dir string
---@param info table
---@return boolean stale
---@return integer? age seconds since `started`, when known
local function is_stale(dir, info)
  if info.started then
    local age = os.time() - info.started
    return age > stale_after(), age
  end
  return older_than(dir, M.GRACE), nil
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
  local stale, age = is_stale(dir, read_lock(dir))
  return not stale, age
end

--- Create the lock directory and write our `started` file into it. The file is opened without
--- creating directories, so if the lock vanished meanwhile (a contender judged an empty lock
--- stale and removed it) we fail instead of recreating it.
---@param dir string
---@return boolean ok
local function create(dir)
  if not Fs.mkdir(dir) then
    return false
  end
  local tok = new_token()
  local f = io.open(Util.join(dir, "started"), "w")
  if not f then
    return false
  end
  local wrote = f:write(tostring(os.time()) .. " " .. tok .. "\n")
  f:close()
  if not wrote or read_lock(dir).token ~= tok then
    return false
  end
  token = tok
  return true
end

--- Take over the stale lock described by `seen`. Renaming it aside is atomic, so if several
--- processes try, each moves a different directory (or nothing). If what we moved isn't the lock
--- we judged stale (another contender already replaced it), put it back.
---@param dir string
---@param seen table
---@return boolean took whether the stale lock is gone
local function take_over(dir, seen)
  local aside = Util.join(Config.options.root, ".lock-stale-" .. new_token())
  if not os.rename(dir, aside) then
    return false
  end
  local moved = read_lock(aside)
  if moved.raw == seen.raw then
    Fs.rm_rf(aside)
    return true
  end
  -- Not the lock we judged stale: someone holds it now. Put it back without replacing anything.
  if not Fs.rename_noreplace(aside, dir) then
    Util.log("warn", ("Moved a live clutch.rex lock to %s and could not put it back"):format(aside))
  end
  return false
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
    if create(dir) then
      depth = 1
      return true, nil
    end
    local seen = read_lock(dir)
    local stale, age = is_stale(dir, seen)
    if attempt == 1 and stale and Fs.is_dir(dir) then
      Util.log(
        "warn",
        ("Removing stale clutch.rex lock %s (%s)"):format(dir, age and ("held for " .. age .. "s") or "never finished")
      )
      if not take_over(dir, seen) then
        stale = false
      end
    end
    if attempt == 2 or not stale then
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
    local dir = M.path()
    local mine = token
    token = nil
    if mine and read_lock(dir).token == mine then
      Fs.rm_rf(dir)
    else
      Util.log("warn", ("Not removing clutch.rex lock %s: another process holds it now"):format(dir))
    end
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
