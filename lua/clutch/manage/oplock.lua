-- Cross-process lock for operations that change the plugin root (install, update, clean, ...).
--
-- The lock is a directory, `<root>/.lock`: `mkdir` without `-p` either creates it or fails, so
-- only one process can hold it. Its owner writes `<root>/.lock/started` right away: the time it
-- took the lock and a random token that identifies this holder (a generation of the lock).
-- Within one Lua state the lock is re-entrant, so `sync` can hold it while calling `install`,
-- `clean`, and `update`. During long operations the owner writes a heartbeat,
-- `.lock/beat-<token>`, so a live owner is never judged stale.
--
-- A lock is stale when its last sign of life (the `started` time or the heartbeat) is older
-- than `stale_after` seconds, or when it has no readable `started` and the directory itself is
-- older than `GRACE` seconds (its owner died between `mkdir` and writing the file).
--
-- Removing a lock, whether its owner releases it or a contender takes a stale one over, first
-- claims that generation with `mkdir .lock/reap-<token>-<n>`: only one process can create it,
-- and because the name carries the token, a claim that lands in a newer generation is
-- recognized (that generation's `started` has another token) and undone without touching it.
-- Only the claim's holder renames `.lock` aside and deletes it, so nothing ever moves or
-- deletes a lock it hasn't checked is the one it meant. A claim left by a process that died
-- holding it is superseded by the next level `<n+1>` after `CLAIM_GRACE` seconds. See
-- docs/decisions.md (4, 14 and 22).
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")

---@class ClutchManageOplock
local M = {}

--- Seconds a lock without a readable `started` file may exist before it counts as stale.
M.GRACE = 120
--- Seconds a removal claim (`.lock/reap-*`) may exist before the next level supersedes it.
M.CLAIM_GRACE = 60
--- Seconds between heartbeats (`heartbeat()` is cheap to call more often).
M.BEAT_INTERVAL = 30
--- Claim levels tried before giving up (each needs the previous one older than CLAIM_GRACE).
M.MAX_CLAIM_LEVEL = 5

local depth = 0
---@type string? our token while we hold the lock
local token = nil
---@type integer? when we last wrote a heartbeat
local last_beat = nil
local lost_logged = false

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

---@param tok any
---@return boolean
local function valid_token(tok)
  return type(tok) == "string" and tok:match("^[%w%-]+$") ~= nil
end

--- What a lock directory says about its holder: the raw `started` content, the time in it, the
--- token after it (absent in locks written by older versions), and the holder's last heartbeat.
---@param dir string
---@return {raw?: string, started?: integer, token?: string, beat?: integer}
local function read_lock(dir)
  local raw = Fs.read_file(Util.join(dir, "started"))
  if not raw then
    return {}
  end
  local started, tok = raw:match("^%s*(%d+)%s*(%S*)")
  local info = { raw = raw, started = tonumber(started), token = tok ~= "" and tok or nil }
  if valid_token(info.token) then
    local beat = Fs.read_file(Util.join(dir, "beat-" .. info.token))
    info.beat = beat and tonumber(beat:match("^%s*(%d+)")) or nil
  end
  return info
end

--- The name a removal claim uses for the generation `info` describes. A token is unique to its
--- generation; older formats fall back to what they have.
---@param info table
---@return string
local function generation_id(info)
  if valid_token(info.token) then
    return info.token
  elseif info.started then
    return "t" .. tostring(info.started)
  elseif info.raw then
    return "unreadable"
  end
  return "none"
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
---@return integer? age seconds since the holder's last sign of life, when known
local function is_stale(dir, info)
  if info.started then
    local age = os.time() - math.max(info.started, info.beat or 0)
    return age > stale_after(), age
  end
  return older_than(dir, M.GRACE), nil
end

--- Whether another process holds a live (not stale) lock, without taking it.
---@return boolean held
---@return integer? age seconds since the holder's last sign of life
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

--- Create the lock, complete with its `started` file: build it as `<root>/.lock-new-<token>`
--- and rename that into place. A lock this version creates therefore always has a token, from
--- the moment it exists. Rex's `os.rename` (Go's `os.Rename`) refuses an existing directory as
--- the target; plain `rename(2)` would replace an empty one (an older version's lock it has just
--- created), so that is checked first.
---@param dir string
---@return boolean ok
local function create(dir)
  if Fs.exists(dir) then
    return false
  end
  local tok = new_token()
  local new = Util.join(Config.options.root, ".lock-new-" .. tok)
  if not Fs.mkdir(new) then
    return false
  end
  local f = io.open(Util.join(new, "started"), "w")
  local wrote = f and f:write(tostring(os.time()) .. " " .. tok .. "\n")
  if f then
    f:close()
  end
  if not wrote or not os.rename(new, dir) then
    Fs.rm_rf(new)
    return false
  end
  token = tok
  last_beat = os.time()
  lost_logged = false
  return true
end

--- Claim the generation `seen` (from `read_lock`) for removal: `mkdir .lock/reap-<id>-<level>`.
--- Only one process can create a given claim. If the claim landed in a different generation
--- (the one we saw is gone), `started` no longer matches `seen`, and the stray claim is removed
--- again: it names a generation that no longer exists, so it can't be anyone else's.
---@param dir string
---@param seen table
---@return string? claim our claim's path
---@return "gone"|"claimed"|nil why without a claim: the generation is gone, or another process holds its claim
---@return table? now what the lock says once claimed
local function claim(dir, seen)
  local id = generation_id(seen)
  for level = 1, M.MAX_CLAIM_LEVEL do
    local path = Util.join(dir, ("reap-%s-%d"):format(id, level))
    if Fs.mkdir(path) then
      local now = read_lock(dir)
      if now.raw == seen.raw then
        return path, nil, now
      end
      Fs.rmdir(path)
      return nil, "gone", nil
    end
    if not Fs.is_dir(path) then
      return nil, "gone", nil
    end
    -- Someone holds this level. Its holder needs only a moment; one that has held it for
    -- CLAIM_GRACE seconds died holding it, and the next level supersedes it.
    if not older_than(path, M.CLAIM_GRACE) then
      return nil, "claimed", nil
    end
  end
  return nil, "claimed", nil
end

--- Remove the generation we hold a claim on: rename `.lock` aside (atomic, so it is never half
--- there) and delete it. While we hold the claim no one else removes this generation, so the
--- directory at `.lock` is still the one we claimed.
---@param dir string
---@param seen table
---@return boolean removed
local function remove(dir, seen)
  local aside = Util.join(Config.options.root, ".lock-dead-" .. new_token())
  if not os.rename(dir, aside) then
    return false
  end
  if read_lock(aside).raw ~= seen.raw then
    -- Only a process that doesn't follow this protocol (an older clutch.rex) gets here.
    if not Fs.rename_noreplace(aside, dir) then
      Util.log("warn", ("Moved a live clutch.rex lock to %s and could not put it back"):format(aside))
    end
    return false
  end
  Fs.rm_rf(aside)
  return true
end

--- Take over the stale lock described by `seen`: claim it, check it is still stale now that no
--- one else can remove it (its owner may have written a heartbeat since we looked), and remove
--- it. A live owner keeps its lock, and our claim is withdrawn.
---@param dir string
---@param seen table
---@return boolean took whether the stale lock is gone
local function take_over(dir, seen)
  local path, _, now = claim(dir, seen)
  if not path then
    return false
  end
  -- A lock without `started` (only older versions make one) has no heartbeat, and our claim
  -- just changed its directory's age; it was judged by age before we claimed it.
  if now.started and not is_stale(dir, now) then
    Fs.rmdir(path)
    return false
  end
  return remove(dir, seen)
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
        ("Removing stale clutch.rex lock %s (%s)"):format(dir, age and ("idle for " .. age .. "s") or "never finished")
      )
      if not take_over(dir, seen) then
        stale = false
      end
    end
    if attempt == 2 or not stale then
      return false,
        ("Another clutch.rex operation is running (lock %s%s). If none is, delete that directory."):format(
          dir,
          age and (", last active " .. age .. "s ago") or ""
        )
    end
  end
  return false, "Could not create lock " .. dir
end

--- Tell other processes we're still alive while holding the lock: write `.lock/beat-<token>`.
--- Cheap to call often; it writes at most every `BEAT_INTERVAL` seconds unless `force`. The
--- file is named for our token, so if our lock was taken over and replaced, a heartbeat that
--- lands in the new lock is ignored by everyone.
---@param force? boolean
---@return boolean? alive nil when we don't hold the lock, false when it was taken from us
function M.heartbeat(force)
  if depth == 0 or not token then
    return nil
  end
  local now = os.time()
  if not force and last_beat and now - last_beat < M.BEAT_INTERVAL then
    return true
  end
  local dir = M.path()
  if read_lock(dir).token ~= token then
    if not lost_logged then
      lost_logged = true
      Util.log("warn", ("The clutch.rex lock %s was taken over by another process"):format(dir))
    end
    return false
  end
  local tmp = Util.join(dir, ".beat-" .. token)
  local f = io.open(tmp, "w")
  if not f then
    return false
  end
  local wrote = f:write(tostring(now) .. "\n")
  f:close()
  if not wrote or not os.rename(tmp, Util.join(dir, "beat-" .. token)) then
    os.remove(tmp)
    return false
  end
  last_beat = now
  return true
end

local function pause()
  Process.exec({ "/bin/sleep", "0.1" }, { timeout = 5 })
end

function M.release()
  if depth == 0 then
    return
  end
  depth = depth - 1
  if depth > 0 then
    return
  end
  local dir = M.path()
  local mine = token
  token = nil
  last_beat = nil
  if not mine then
    return
  end
  local seen = read_lock(dir)
  if seen.token ~= mine then
    Util.log("warn", ("Not removing clutch.rex lock %s: another process holds it now"):format(dir))
    return
  end
  -- A contender may hold a claim on our lock this moment; it finds us live and withdraws it.
  for _ = 1, 20 do
    local path, why = claim(dir, seen)
    if path then
      remove(dir, seen)
      return
    end
    if why == "gone" then
      Util.log("warn", ("Not removing clutch.rex lock %s: another process holds it now"):format(dir))
      return
    end
    pause()
  end
  Util.log("warn", ("Could not release clutch.rex lock %s: another process is removing it"):format(dir))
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
