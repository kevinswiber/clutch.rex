-- Background runs of `bin/clutch.lua`.
--
-- Rex stops a config load after 5 seconds and an action after 30, and kills the commands they
-- started. Git operations can take longer, so long operations run in a separate
-- `rex do <clutch.rex>/bin/clutch.lua cmd=...` process started with `detach = true`. That
-- process has no time limit; it writes its output to a log file and a small status file under
-- the state directory, and reloads the Rex config when it changed something.
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Native = require("clutch.core.native")
local Oplock = require("clutch.manage.oplock")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local Win = require("clutch.core.win")

---@class ClutchManageJob
local M = {}

---@type string?
M.launcher = nil

--- Commands `bin/clutch.lua` accepts.
M.COMMANDS = {
  sync = true,
  install = true,
  update = true,
  clean = true,
  restore = true,
  build = true,
  check = true,
  revision = true,
  status = true,
  verify = true,
  health = true,
  ["self-update"] = true,
}

--- How long the same set of missing plugins is not installed again on config load.
M.MISSING_RETRY_SECONDS = 600

---@return string
function M.script_path()
  return Util.join(Config.me, "bin", "clutch.lua")
end

---@type string? the state directory a background run records itself in (see `M.pin`)
local pinned = nil

--- Record runs under `state_dir` instead of `Config.options.state_dir` until unpinned (nil).
--- A background run pins the directory its launcher reserved it in, so its status lands next to
--- the launcher's pointer even when its own config load fails or names another directory.
---@param state_dir? string
function M.pin(state_dir)
  pinned = state_dir
end

--- The state directory runs are recorded under: the pinned one (see `M.pin`), else the config's.
---@return string
function M.state_dir()
  return pinned or Config.options.state_dir
end

---@return string
function M.dir()
  return Util.join(M.state_dir(), "jobs")
end

--- Background runs keep their files in their own directory, `jobs/runs/<id>/`: `status.json`,
--- which only that run (and `start`, before the run exists) writes, and `output.log`. The
--- directory is reserved with `mkdir` (`reserve`), so two runs can never share an id, even when
--- they start in the same second in processes whose `math.random` isn't seeded.
--- `jobs/last.json` only names the latest run: `{"id": "<id>"}`, written once when a run starts.
--- So a run that finishes late (its config reload can start the next run) never overwrites a
--- newer run's status. See docs/decisions.md (23).
---@return string
function M.status_path()
  return Util.join(M.dir(), "last.json")
end

--- How many run status files to keep.
M.KEEP_RUNS = 20

---@return string
function M.runs_dir()
  return Util.join(M.dir(), "runs")
end

--- Whether `id` can name a run (it becomes part of a file name).
---@param id any
---@return boolean
function M.valid_id(id)
  return type(id) == "string" and #id <= 64 and id:match("^[%w%-]+$") ~= nil
end

--- The directory of run `id`.
---@param id string
---@return string
function M.run_dir(id)
  return Util.join(M.runs_dir(), id)
end

--- Reserve a new run: create its directory with `mkdir`, which fails if it exists, trying new
--- ids until one is free. The id starts with the time, so ids sort by age.
---@return string? id
---@return string? err
function M.reserve()
  Fs.mkdir_p(M.runs_dir())
  local err
  for attempt = 1, 50 do
    local id = ("%d-%d-%d"):format(os.time(), math.random(100000, 999999), attempt)
    local ok, merr = Fs.mkdir(M.run_dir(id))
    if ok then
      return id, nil
    end
    err = merr
    if not Fs.is_dir(M.runs_dir()) then
      break
    end
  end
  return nil, "Could not reserve a run directory in " .. M.runs_dir() .. ": " .. tostring(err)
end

--- Run `id`'s status file.
---@param id string
---@return string
function M.run_path(id)
  return Util.join(M.run_dir(id), "status.json")
end

--- Run `id`'s output log (background runs only).
---@param id string
---@return string
function M.log_path(id)
  return Util.join(M.run_dir(id), "output.log")
end

---@param path string
---@param limit? integer
---@return table?
local function read_json(path, limit)
  local content
  if limit then
    content = Fs.read_all(path, limit)
  else
    content = Fs.read_file(path)
  end
  if not content or content == "" then
    return nil
  end
  local ok, data = pcall(Util.json_decode, content)
  if ok and type(data) == "table" then
    return data
  end
  return nil
end

--- Where the shell that launched background run `id` records `rex do`'s exit status once it
--- exits. Written after the run's last status write, so when it exists the status is final.
---@param id string
---@return string
function M.exit_path(id)
  return Util.join(M.run_dir(id), "exit")
end

--- Where run `id` records the pid of the process it runs in: `rex do`'s, written by the shell that
--- launched a background run, or by the script itself (Windows or started by hand). Pruning
--- removes an unfinished run only once that process is gone (`M.prune_runs`).
---@param id string
---@return string
function M.pid_path(id)
  return Util.join(M.run_dir(id), "pid")
end

--- `M.alive` takes a larger pid for no pid at all, and so never finds its process gone.
local MAX_PID = 2147483647

--- The pid of this `rex do` process as its Rex server sees it, on Windows. `server.whoami`
--- describes the connection that asks, and Windows itself says which process opened a named pipe.
--- Only right when the server is on this machine (`local_server`): over `ssh` or a network the
--- other end may be some process over there. Nil for any other kind of answer.
---@return number? pid
local function client_pid()
  local ok, res = pcall(rex.call, "server.whoami", {})
  local who = ok and type(res) == "table" and res.principal or nil
  if type(who) ~= "table" or who.kind ~= "windows_peer" or who.transport ~= "named_pipe" then
    return nil
  end
  local pid = who.pid
  if type(pid) ~= "number" or pid <= 1 or pid > MAX_PID or pid ~= math.floor(pid) then
    return nil
  end
  return pid
end

--- Record the pid of the `rex do` process running this script as run `id`'s owner. Inside Rex,
--- a command started with `rex.exec` is a child of that process, so its `$PPID` is the pid. Not
--- recorded elsewhere (the tests run the script inside their own interpreter), so such a run is
--- never pruned before it finishes. The native helper is such a child too, and knows its parent
--- on every system. On Windows the server is asked when it is known to be on this machine, which
--- starts nothing. Otherwise, or when it doesn't say, the probe asks CIM for its parent.
---@param id string
---@param local_server? boolean the Rex server this script talks to is on this machine (`M.start` knows; only a script may say so, since an action's `rex.call` can reach another server)
---@return number? pid the pid it recorded
---@return string? reason why it recorded none
function M.record_own_pid(id, local_server)
  if type(rex) ~= "table" or rex.exec == nil then
    return nil, "not inside Rex"
  end
  local pid, why
  local parent = Native.call("proc.parent")
  if parent then
    pid = tonumber(parent[1])
  elseif Platform.windows then
    if local_server == true then
      pid = client_pid()
    end
    if not pid then
      pid, why = Win.own_pid()
    end
  else
    local res = Process.exec({ "/bin/sh", "-c", 'echo "$PPID"' }, { timeout = 5 })
    pid = res and res.ok and tonumber(Util.trim(res.stdout))
  end
  if not pid or pid <= 1 then
    return nil, why or "the lookup gave no pid"
  end
  local ok, err = Fs.write_file(M.pid_path(id), tostring(pid) .. "\n")
  if not ok then
    return nil, err or "the pid file could not be written"
  end
  return pid, nil
end

--- Decides whether pid `$1` exists, and prints `dead` only on positive evidence that it doesn't.
--- `$2` is the procfs mount (`M.PROC`):
--- - Where `/proc` lists this shell (Linux, including BusyBox systems such as Alpine), whether
---   `/proc/$1` exists. No `ps` is needed, so a `ps` without `-p` doesn't matter there.
--- - Elsewhere (macOS), `ps -p` must first find this shell, a process known to be alive, so a
---   `ps` that rejects the options or lists nothing for any pid is never trusted. Then the pid is
---   gone only when `ps -p` exits 1 and prints nothing at all, stderr included.
--- Anything else prints `alive` or `unknown`.
local ALIVE_SH = [=[
p=$1
proc=$2
if [ -d "$proc/$$" ]; then
  if [ -d "$proc/$p" ]; then echo alive; else echo dead; fi
  exit 0
fi
self=$(ps -p "$$" -o pid= 2>&1) || { echo unknown; exit 0; }
[ "$(echo $self)" = "$$" ] || { echo unknown; exit 0; }
out=$(ps -p "$p" -o pid= 2>&1)
st=$?
if [ "$st" -eq 1 ] && [ -z "$out" ]; then echo dead; else echo alive; fi
]=]

--- Where procfs is mounted. Tests point it elsewhere to exercise the `ps` path on Linux.
M.PROC = "/proc"

--- Whether process `pid` exists (whoever owns it). It counts as gone only on positive evidence
--- (see `ALIVE_SH`): a `ps` that fails, rejects its options (BusyBox's), writes a diagnostic, or
--- times out leaves it alive, and so does a reused pid. Each only delays pruning (review 6).
--- Windows asks the OS about this PID through Windows PowerShell (Win.alive).
---@param pid number|string
---@return boolean
function M.alive(pid)
  -- Anything that isn't a whole number in range is caught just below.
  ---@diagnostic disable-next-line: cast-local-type
  pid = tonumber(pid)
  if not pid or pid < 1 or pid > MAX_PID or pid ~= math.floor(pid) then
    -- Not a pid any system hands out: nothing proves it gone.
    return true
  end
  local answer = Native.call("proc.alive", ("%d"):format(pid))
  if answer ~= nil then
    return not (answer and answer[1] == "dead")
  end
  if Platform.windows then
    return Win.alive(pid)
  end
  local res = Process.exec({ "/bin/sh", "-c", ALIVE_SH, "sh", ("%d"):format(pid), M.PROC }, { timeout = 5 })
  if not res or res.timed_out or not res.ok then
    return true
  end
  return Util.trim(res.stdout or "") ~= "dead"
end

--- Seconds after which a run that was started but never reported in is shown as unconfirmed.
M.CONFIRM_SECONDS = 60

--- What the launcher's exit record adds to a run's status: a run that never reported in (still
--- `started`) but whose process exited never started at all; a run that reported in but
--- didn't finish ended without recording its result. A run that was started long ago and
--- neither reported in nor exited is unconfirmed (its launcher may have died too).
---@param id string
---@param data table
---@return table
local function with_exit(id, data)
  if data.state == "finished" then
    return data
  end
  local raw = Fs.read_file(M.exit_path(id))
  local code = raw and tonumber(raw:match("^%s*(%-?%d+)"))
  if raw and data.state == "started" then
    data.state = "finished"
    data.ok = false
    data.exit_code = code
    data.summary = ("  failed     the background run exited (code %s) before it reported in; see its log"):format(
      tostring(code)
    )
  elseif raw then
    data.exit_code = code
    data.exited = true
  elseif data.state == "started" and type(data.started_at) == "number" then
    data.unconfirmed = os.time() - data.started_at > M.CONFIRM_SECONDS
  end
  return data
end

--- The status of run `id`, if recorded.
---@param id string
---@return table?
function M.run(id)
  if not M.valid_id(id) then
    return nil
  end
  local data = read_json(M.run_path(id))
  if data then
    return with_exit(id, data)
  end
  -- Runs of earlier versions kept their status in `runs/<id>.json`.
  return read_json(Util.join(M.runs_dir(), id .. ".json"))
end

-- Carry only the requested scope and an opaque installation identifier
-- through launch, execution and reload. A worker can read a different
-- config from its launcher even when it writes to the same jobs directory.
function M.describe(st, args, background, configured)
  args = args or {}
  st.background = background
  if configured then
    st.site = require("clutch.manage.approval").site()
  end
  if st.cmd == "revision" then
    st.action = args.action
    st.target = args.target
    st.plugin = args.plugin
    st.selection = args.plugin and "named" or nil
  elseif st.cmd ~= "clean" and st.cmd ~= "self-update" and st.cmd ~= "status" and st.cmd ~= "health" then
    st.plugin = args.plugin
    st.selection = args.plugin and "named" or "all"
    if st.cmd == "check" then
      st.preview = args.preview == true
    end
  end
  if args.force ~= nil or st.cmd == "build" then
    st.force = args.force == true
  end
  return st
end

local phases = { started = true, running = true, reloading = true, finished = true }
local actions = { review = true, approve = true, skip = true, revoke = true, build = true }
local targets = { install = true, current = true, update = true, restore = true }

-- Exact polling never follows last.json or a path supplied by a record.
-- This is an allowlist. A review's display, token, summary, diagnostics,
-- paths and log all stay private, including any future additions to them.
function M.result(id)
  if not M.valid_id(id) then
    return { state = "invalid", error = "Expected a valid Clutch job ID" }
  end
  -- A launcher writes the exit file after the worker's last status write.
  -- Read it first so a racing poll cannot pair an older phase with a new exit.
  local exit_path = M.exit_path(id)
  local raw, _, missing = Fs.read_all(exit_path, 32)
  if not raw and not missing then
    -- The launcher can finish writing between the read and the size check.
    -- Retry once, still before reading the worker's final status.
    raw, _, missing = Fs.read_all(exit_path, 32)
  end
  local st = read_json(M.run_path(id), 2 * 1024 * 1024)
  if not st or st.id ~= id or not phases[st.state] or not M.COMMANDS[st.cmd] then
    return { id = id, state = "unavailable", error = "Job missing, pruned or unreadable" }
  end
  local result = { id = id, cmd = st.cmd, state = st.state, terminal = false }
  for _, k in ipairs({ "background", "force", "preview", "changed", "operation_ok", "reload", "reloaded" }) do
    if type(st[k]) == "boolean" then
      result[k] = st[k]
    end
  end
  if type(st.site) == "string" and #st.site == 64 and st.site:match("^%x+$") then
    result.site = st.site
  end
  if st.selection == "named" or st.selection == "all" then
    result.selection = st.selection
  end
  if type(st.plugin) == "string" and st.plugin:match("^[%w_.%-, ]+$") then
    result.plugin = st.plugin
  end
  if st.cmd == "revision" then
    result.action = actions[st.action] and st.action or nil
    result.target = targets[st.target] and st.target or nil
  end
  local code = raw and tonumber(raw:match("^%s*(%-?%d+)%s*$") or "")
  if (raw and raw:find("%S") and not code) or (not raw and not missing) then
    return { id = id, state = "unavailable", error = "Cannot verify the job exit" }
  end
  result.exit_code = code
  if st.state == "finished" then
    if type(st.finished_at) ~= "number" or type(st.ok) ~= "boolean" then
      return { id = id, state = "unavailable", error = "Incomplete final job record" }
    end
    if st.background == nil and not code and not st.log then
      return { id = id, state = "unavailable", error = "Cannot verify the exit of this older job" }
    end
    if code or st.background == false then
      result.terminal = true
      result.ok = st.ok
        and st.operation_ok ~= false
        and (not st.reload or st.reloaded == true)
        and (not code or code == 0)
    else
      result.state = "exiting"
    end
  elseif code then
    result.state, result.phase = "exited", st.state
    result.terminal, result.ok = true, false
  elseif st.state == "started" and type(st.started_at) == "number" then
    result.unconfirmed = os.time() - st.started_at > M.CONFIRM_SECONDS
  end
  return result
end

--- Write run `id`'s status. Only run `id` itself (or `start`, before it exists) calls this.
---@param id string
---@param data table
---@return boolean ok
function M.write_run(id, data)
  data.id = id
  Fs.mkdir_p(M.run_dir(id))
  return (Fs.write_file(M.run_path(id), Util.json_encode(data) .. "\n"))
end

--- Make run `id` the latest one, which **Plugins: Last Background Run** shows.
---@param id string
function M.publish(id)
  Fs.write_file(M.status_path(), Util.json_encode({ id = id }) .. "\n")
end

--- The status of the most recent background run, if any.
---@return table?
function M.last()
  local data = read_json(M.status_path())
  if not data then
    return nil
  end
  if data.state ~= nil then
    -- Written by an older version: the status itself.
    return data
  end
  return M.run(data.id)
end

--- Seconds after which a run that never finished may be pruned, once its recorded process is
--- gone too (see `M.prune_runs`): it died without the launcher recording an exit.
M.ABANDON_SECONDS = 24 * 3600

--- Whether run `id`'s record is final: it finished, its launcher recorded an exit, or it is an
--- earlier version's status file. Only final runs count against `KEEP_RUNS`.
---
--- `recorded` says whether the run has a status at all: false when there is no status file (or
--- what is there, read in full, is no status), and nil when that can't be told, because the file
--- is there and couldn't be read. A read that failed says nothing about the run: it is not a
--- reservation that never recorded a status.
---@param id string
---@param legacy boolean
---@return boolean final
---@return boolean? recorded
local function run_final(id, legacy)
  if legacy then
    return true, true
  end
  local content, _, missing = Fs.read_all(M.run_path(id))
  local data
  if content and content ~= "" then
    local ok, decoded = pcall(Util.json_decode, content)
    data = ok and type(decoded) == "table" and decoded or nil
  end
  if data and data.state == "finished" then
    return true, true
  end
  ---@type boolean?
  local recorded = data ~= nil
  if content == nil and not missing then
    recorded = nil
  end
  return Fs.fast_file_exists(M.exit_path(id)), recorded
end

--- Whether the process that owns unfinished run `id` is known to be gone: it recorded a pid
--- (`M.pid_path`) and no process has it. A run with no pid recorded is never taken for gone.
---@param id string
---@return boolean
local function owner_gone(id)
  local raw = Fs.read_file(M.pid_path(id))
  local pid = raw and tonumber(raw:match("^%s*(%d+)%s*$"))
  return pid ~= nil and pid > 1 and not M.alive(pid)
end

--- Whether run `id` is still working as far as anyone can tell: recorded as running, with no
--- exit status, and its process not known to be gone.
---@param id string
---@return boolean
local function working(id)
  local run = M.run(id)
  -- A Windows server must not open a PowerShell console to answer a busy action.
  -- Use the current lock claim and status here. The viewer checks the worker itself.
  return run ~= nil and run.state == "running" and not run.exited and (Platform.windows or not owner_gone(id))
end

--- Whether run `id`'s own record says that its operation is over: its status is `finished` or
--- `reloading` (the reload comes after the operation), or its launcher recorded an exit status.
--- False whenever the record doesn't say so, so also when the status can't be read right now.
--- Reads files only.
---@param id string
---@return boolean
local function over(id)
  local run = M.run(id)
  return run ~= nil and (run.state == "finished" or run.state == "reloading" or run.exited == true)
end

--- Where the background runs that hold the operation lock say so, one file per hold.
---@return string
function M.claims_dir()
  return Util.join(M.dir(), "locks")
end

--- The file in which a background run claims the hold `identity` (the hold's line in the lock
--- file, `<time>-<rand>-<clock> <pid>`); its content is the run's id. Nil for anything that
--- isn't such a line: the file's name is made from it.
---
--- A hold's line is its own, so each file is written and removed by one run for one hold
--- (`M.note_lock`, `M.clear_lock`): no run can change what another claims, and whoever asks
--- reads one file, the one named after the line the lock file has now (`M.lock_holder`).
---@param identity any
---@return string?
function M.lock_path(identity)
  if type(identity) ~= "string" then
    return nil
  end
  local time, rand, clock, pid = identity:match("^(%d+)%-(%d+)%-(%d+) (%d+)$")
  if not time or #identity > 100 then
    return nil
  end
  return Util.join(M.claims_dir(), ("%s-%s-%s-%s"):format(time, rand, clock, pid))
end

--- Claim the operation lock for run `id`, which took it as `identity` (see `Oplock.on_acquire`).
---@param id string
---@param identity string the hold's line in the lock file
---@return boolean ok
function M.note_lock(id, identity)
  local path = M.lock_path(identity)
  if not path or not M.valid_id(id) then
    return false
  end
  Fs.mkdir_p(M.claims_dir())
  return (Fs.write_file(path, id .. "\n"))
end

--- Take the claim to the hold `identity` back: its run is about to release it
--- (`Oplock.on_release`, while it still has the lock). Without this the lock file keeps the
--- hold's line until the next holder writes its own, which it does a moment after it has the
--- lock; a start refused in that moment would name this run, which is still `running` while it
--- writes its result.
---
--- Not held back by `Oplock.ensure()`: the claim is this hold's own file, and a run that lost
--- the lock should claim nothing either. A file that can't be removed is emptied instead.
---@param identity string
---@return boolean ok false when the claim is still there
function M.clear_lock(identity)
  local path = M.lock_path(identity)
  if not path or os.remove(path) then
    return true
  end
  -- Not removed: because nothing is there, or because it can't be. Only the first is done.
  local _, _, missing = Fs.read_all(path)
  if missing then
    return true
  end
  local f = io.open(path, "w")
  if f then
    f:close()
    return true
  end
  return false
end

--- The background run that holds the operation lock, given the holder's line in the lock file
--- (`Oplock.held`): the run that claims that very line (`M.lock_path`), while it is still
--- working.
---
--- Nil whenever that can't be told: the holder is no background run of this state directory (an
--- operation called from Lua, a run recorded elsewhere), the run has ended or left an exit
--- status, or its process is known to be gone. The latest run says nothing about the lock: a
--- Check for Updates runs without it, and a run is published before it asks for it.
---@param line? string
---@return string? id
function M.lock_holder(line)
  local path = M.lock_path(line)
  local claim = path and Fs.read_file(path)
  local id = claim and claim:gsub("%s+$", "")
  if not id or not M.valid_id(id) or not working(id) then
    return nil
  end
  return id
end

--- Prune run records. The newest `KEEP_RUNS` finished runs are kept (the latest run's and
--- `keep`'s always), older finished runs are removed. A run that hasn't finished (it may still
--- be running, e.g. a long `check`, or its machine slept) is never counted, and is removed only
--- once abandoned: a reservation that never recorded a status after `CONFIRM_SECONDS`, or a run
--- that hasn't finished after `ABANDON_SECONDS` and whose process is gone (`owner_gone`; one
--- process probe per such run). Age alone never removes a run that recorded a status, and a status that
--- couldn't be read this time is not a missing one: that run is left as it is. Ids start with the
--- time the run was reserved, so they sort by age. A claim to the operation lock that wasn't
--- taken back goes once its run is known to be over or is removed here.
---@param keep? string
function M.prune_runs(keep)
  local now = os.time()
  local pointer = read_json(M.status_path())
  local protect = { [tostring(keep)] = true, [tostring(pointer and pointer.id)] = true }
  local final = {}
  local kept = 0
  ---@type table<string, boolean> the runs this call removed (a removal that failed isn't one)
  local removed = {}
  for _, entry in ipairs(Fs.list_dir(M.runs_dir())) do
    local id, legacy
    if entry.type == "directory" then
      id = entry.name
    elseif entry.type == "file" and entry.name:sub(-5) == ".json" then
      id, legacy = entry.name:sub(1, -6), true
    end
    if id then
      local time = tonumber(id:match("^(%d+)")) or 0
      local done, recorded = run_final(id, legacy == true)
      if protect[id] then
        -- Kept; a finished one counts against the limit.
        kept = kept + (done and 1 or 0)
      elseif done then
        final[#final + 1] = { path = entry.path, id = id, time = time }
      elseif recorded == false and now - time > M.CONFIRM_SECONDS then
        removed[id] = Fs.rm_rf(entry.path) == true
      elseif recorded and now - time > M.ABANDON_SECONDS and owner_gone(id) then
        removed[id] = Fs.rm_rf(entry.path) == true
      end
    end
  end
  table.sort(final, function(a, b)
    if a.time ~= b.time then
      return a.time > b.time
    end
    return a.id > b.id
  end)
  for _, r in ipairs(final) do
    if kept < M.KEEP_RUNS then
      kept = kept + 1
    else
      removed[r.id] = Fs.rm_rf(r.path) == true
    end
  end
  -- Claims to the operation lock (`M.lock_path`) that weren't taken back: a run killed while it
  -- held the lock leaves one. A claim goes only on what is known: the claim itself could be
  -- read, and it is empty (`M.clear_lock` emptied it), or names a run that was removed just
  -- now or whose own record says that it is over (`over`). Everything else stays: a file whose
  -- name isn't a claim's (`Fs.write_file` keeps a temporary file beside the claim it is about
  -- to publish), a claim that can't be read right now, one whose run's status can't be, and
  -- one of a run that may still work. A claim that stays costs nothing: it counts only while
  -- the lock file has its line (`M.lock_holder`).
  for _, entry in ipairs(Fs.list_dir(M.claims_dir())) do
    local content = entry.type == "file" and entry.name:match("^%d+%-%d+%-%d+%-%d+$") and Fs.read_file(entry.path)
    local id = content and content:gsub("%s+$", "")
    if id and (id == "" or (M.valid_id(id) and (removed[id] or over(id)))) then
      os.remove(entry.path)
    end
  end
end

--- The end of a background run's log (at most `max` bytes, default 64 KiB).
---@param path string
---@param max? integer
---@return string?
function M.read_log(path, max)
  local content = Fs.read_file(path)
  if not content then
    return nil
  end
  max = max or 65536
  if #content > max then
    content = content:sub(-max)
  end
  return content
end

--- The primary listener from this process's server.status, when available.
---@return string?
function M.listener(st)
  if type(st) == "table" and type(st.listeners) == "table" then
    local first
    for _, l in ipairs(st.listeners) do
      if type(l) == "table" and type(l.endpoint) == "string" and l.endpoint ~= "" then
        if l.primary then
          return l.endpoint
        end
        first = first or l.endpoint
      end
    end
    return first
  end
  return nil
end

--- The address of the Rex server running this Lua, so the background run talks to it and not
--- to some other server.
---
--- The server is asked for its primary listener (`server.status`), except where the answer
--- wouldn't be this server's:
--- - At config load (`at_load`): `rex.call` reaches no server and returns nil and an error (it
---   doesn't raise).
--- - In an action whose session is on another server (`ctx.server` is set): `rex.call` goes to
---   the server that owns the action's session, and Rex for Mac and Rex for Windows run every
---   action from their bundled server, also when the focused session is on a remote host.
---   `server.status` would be answered by that server, with an address that only means something
---   on its machine, and the call blocks until the client relays it.
--- Then the address is `$REX_SERVER` when this process has one, else nil: the CLI's default.
--- An action must therefore pass its context: without it a session on another server can't be
--- told from one here. See docs/decisions.md (3).
---@param at_load? boolean
---@param ctx? ClutchContext the context of the action that starts the run
---@return string?
local function server_address(at_load, ctx)
  local elsewhere = type(ctx) == "table" and ctx.server ~= nil
  -- A forwarded action already checked its identity and listener on this server.
  if not at_load and ctx and not elsewhere and ctx.listener then
    return ctx.listener
  end
  if not at_load and not elsewhere and type(rex) == "table" and type(rex.call) == "function" then
    local ok, st = pcall(rex.call, "server.status")
    local listener = ok and M.listener(st)
    if listener then
      return listener
    end
  end
  local env = os.getenv("REX_SERVER")
  if env and env ~= "" then
    return env
  end
  return nil
end

--- Whether a Windows CLI that is given `server` (see `server_address`) talks to a Rex server on
--- this machine. The address of a named pipe can name no other: Rex refuses anything but `.` as
--- its host. Without an address the CLI takes this machine's default server. A host's label,
--- `ssh`, `https` and the rest may lead elsewhere, and so may an address that isn't known here.
---@param server? string
---@return boolean
local function on_this_machine(server)
  return server == nil or server:match("^npipe:////%./pipe/") ~= nil or server:match("^\\\\%.\\pipe\\") ~= nil
end

---@param v any
---@return string?
local function arg_value(v)
  if v == nil then
    return nil
  end
  if type(v) == "table" then
    v = table.concat(v, ",")
  end
  return tostring(v)
end

--- argv for running `bin/clutch.lua` with `cmd` and `args` through the rex CLI.
---@param cli string
---@param cmd string
---@param args? table<string, any>
---@param server? string
---@param session? string viewer session on the selected host
---@return string[]
function M.script_argv(cli, cmd, args, server, session)
  local argv = { cli, "--autostart=false" }
  if server then
    argv[#argv + 1] = "--server"
    argv[#argv + 1] = server
  end
  argv[#argv + 1] = "do"
  if session then
    argv[#argv + 1] = "-s"
    argv[#argv + 1] = session
  end
  argv[#argv + 1] = M.script_path()
  -- A script has no action schema. Rex reads plugin=1e3 as the number
  -- 1000 and drops plugin=null (all plugins). Keep names as JSON strings,
  -- including in a report opened by a picker or the desktop session.
  if args and (args.plugin ~= nil or args.preview == true) then
    local request = (cmd == "report" or cmd == "review") and Util.deepcopy(args)
      or {
        job = args.job,
        job_state = args.job_state,
        local_server = args.local_server,
        preview = args.preview,
        action = cmd == "revision" and args.action or nil,
        target = cmd == "revision" and args.target or nil,
        token = cmd == "revision" and args.token or nil,
        grant = cmd == "revision" and args.grant or nil,
        site = cmd == "revision" and args.site or nil,
        force = args.force,
        reload = args.reload,
        dry_run = args.dry_run,
        json = args.json,
      }
    request.cmd, request.config, request.plugin = cmd, Config.config_file, arg_value(args.plugin)
    argv[#argv + 1] = "--args"
    argv[#argv + 1] = assert(Util.json_encode(request))
  else
    argv[#argv + 1] = "cmd=" .. cmd
    if Config.config_file then
      argv[#argv + 1] = "config=" .. Config.config_file
    end
    local keys = Util.tbl_keys(args or {})
    table.sort(keys)
    for _, k in ipairs(keys) do
      -- No keys without `args`.
      ---@cast args -?
      -- Only the key=value form needs a separate encoding for this list.
      -- In --args it is already an array in the enclosing JSON object.
      local v = k == "checkouts" and assert(Util.json_encode(args[k])) or arg_value(args[k])
      if v ~= nil and k ~= "cmd" and k ~= "config" then
        argv[#argv + 1] = k .. "=" .. v
      end
    end
  end
  -- Windows allows 32767 UTF-16 units. Budget twice the UTF-8 bytes for quoting,
  -- plus quotes and a separator per argument. Large logs use the server.
  if
    Platform.windows
    and cmd == "report"
    and args
    and args.checkouts
    and 2 * #table.concat(argv) + 3 * #argv >= 32767
  then
    local short = Util.deepcopy(args)
    short.checkouts = nil
    return M.script_argv(cli, cmd, short, server, session)
  end
  return argv
end

--- The command that runs one of the script's viewers (`cmd=watch`, `cmd=report`) against
--- this server. An action passes its context, as it does to `M.start` (see `server_address`).
---@param cmd string
---@param args table the script's arguments
---@param ctx? ClutchContext the context of the action that opens the viewer
---@return string[]? argv
---@return string? err
function M.viewer_argv(cmd, args, ctx)
  local cli = Process.find_rex_cli()
  if not cli then
    return nil, "Could not locate the `rex` CLI"
  end
  -- A remote terminal can set REX_BLOCK without REX_SESSION. Give the viewer
  -- its session so Pane can refocus the new block after the picker closes.
  -- ctx.block_id is the original pane, never the viewer.
  local session = ctx and ctx.viewer_host and ctx.session_id
  return M.script_argv(cli, cmd, args, server_address(false, ctx), session), nil
end

--- The command that follows run `id` (`clutch.watch`).
---@param id string
---@param args? table more script arguments
---@param ctx? ClutchContext the context of the action that opens the viewer
---@return string[]? argv
---@return string? err
function M.watch_argv(id, args, ctx)
  local script_args = { job = id, job_state = M.state_dir() }
  for k, v in pairs(args or {}) do
    script_args[k] = v
  end
  return M.viewer_argv("watch", script_args, ctx)
end

--- Start `bin/clutch.lua cmd=<cmd>` in the background and return without waiting.
---
--- An action passes its context as `opts.ctx`, so the run is given the address of the server
--- that loaded this config whichever server holds the action's session; the config load passes
--- `opts.at_load` (see `server_address`).
---@param cmd string
---@param args? table<string, any> script arguments (plugin, force, dry_run, reload, ...)
---@param opts? {at_load?: boolean, ctx?: ClutchContext}
---@return {started: boolean, cmd: string, id?: string, log?: string, error?: string, busy?: string, blocker?: string, site?: string, review_site?: string} `blocker`: with `busy`, the id of the background run that holds the lock, when the lock names one (`M.lock_holder`)
function M.start(cmd, args, opts)
  opts = opts or {}
  if not M.COMMANDS[cmd] then
    return { started = false, cmd = cmd, error = "Unknown clutch.rex command: " .. tostring(cmd) }
  end
  local held, age, holder, unknown = Oplock.held()
  if held == nil then
    return { started = false, cmd = cmd, error = unknown }
  end
  if held then
    local msg = ("Another clutch.rex operation is running (lock %s%s)"):format(
      Oplock.path(),
      age and (", held for " .. age .. "s") or ""
    )
    return { started = false, cmd = cmd, busy = msg, error = msg, blocker = M.lock_holder(holder) }
  end
  local cli = Process.find_rex_cli()
  if not cli then
    return {
      started = false,
      cmd = cmd,
      error = "Could not locate the `rex` CLI; run `rex do " .. M.script_path() .. " cmd=" .. cmd .. "` yourself",
    }
  end
  if type(rex) ~= "table" or type(rex.exec) ~= "table" or type(rex.exec.start) ~= "function" then
    if not (Process._backend and Process._backend.start) then
      return { started = false, cmd = cmd, error = "rex.exec.start is not available" }
    end
  end

  -- reserve creates the runs directory and its parents in one step.
  local id, rerr = M.reserve()
  if not id then
    return { started = false, cmd = cmd, error = rerr }
  end
  local log = M.log_path(id)
  -- Record and publish the run before it exists, so its own status writes always come later.
  local started_at = os.time()
  local start = M.describe({ cmd = cmd, state = "started", started_at = started_at, log = log }, args, true, true)
  M.write_run(id, start)
  M.publish(id)
  -- Windows checks for abandoned runs in the script, off the config and action clocks. A config
  -- load leaves old runs to the next start from anywhere else: removing them can take too long.
  if not Platform.windows and not opts.at_load then
    M.prune_runs(id)
  end
  -- The directory the id was just reserved in, which is the pinned one when this runs inside a
  -- background run (a nested start), not necessarily the one its config names.
  local script_args = { job = id, job_state = M.state_dir() }
  for k, v in pairs(args or {}) do
    if k ~= "job" and k ~= "job_state" and k ~= "local_server" then
      script_args[k] = v
    end
  end
  local server = server_address(opts.at_load, opts.ctx)
  if Platform.windows and on_this_machine(server) then
    -- The run can then learn its own pid from the server (`M.record_own_pid`).
    script_args.local_server = true
  end
  -- The shell stays to record `rex do`'s exit status: if it exits before the script reports in
  -- (say the server went away between launch and connection), the run shows as failed. It also
  -- records `rex do`'s pid, so pruning can tell a run that is still going (however long, say
  -- across a laptop's sleep) from one whose process died without an exit record. On Windows
  -- `cmd` records only the exit (`Win.job`), and the script records its own pid.
  local command = M.script_argv(cli, cmd, script_args, server)
  local argv, handle, err
  local start_opts = { detach = true, env = { REX_CLUTCH_NO_INSTALL = "1", CLUTCH_JOB_LOG = log } }
  -- A launcher a plugin registered wraps the shell, as it always has.
  local wrapper = Platform.windows and not M.launcher and Native.command("run", "--") or nil
  if wrapper then
    -- The native helper stands in for `cmd`: no console, and it records the run's own pid.
    argv = Util.list_extend(wrapper, command)
    start_opts.env.CLUTCH_JOB_EXIT = M.exit_path(id)
    start_opts.env.CLUTCH_JOB_PID = M.pid_path(id)
    start_opts.stdout, start_opts.stderr = false, false
  elseif Platform.windows then
    local env
    argv, env = Win.job(command, log, M.exit_path(id))
    if argv then
      ---@cast env table<string, string>
      for name, value in pairs(env) do
        start_opts.env[name] = value
      end
      -- `cmd` sends the run's output to the log and writes nothing itself.
      start_opts.stdout, start_opts.stderr = false, false
    else
      err = tostring(env)
    end
  else
    argv = {
      "/bin/sh",
      "-c",
      'log=$1; exitf=$2; pidf=$3; shift 3; "$@" >"$log" 2>&1 </dev/null & pid=$!; '
        .. 'printf \'%s\\n\' "$pid" >"$pidf"; wait "$pid"; printf \'%s\\n\' "$?" >"$exitf"',
      "sh",
      log,
      M.exit_path(id),
      M.pid_path(id),
    }
    for _, a in ipairs(command) do
      argv[#argv + 1] = a
    end
  end
  if argv then
    if M.launcher then
      -- Keep the shell and its arguments intact. Only the wrapper can report a
      -- failure to start the shell after Rex has detached it.
      table.insert(argv, 1, M.launcher)
      start_opts.env.CLUTCH_JOB_EXIT = M.exit_path(id)
    end
    handle, err = Process.start(argv, start_opts)
  end
  if not handle then
    local msg = err or ("Failed to start " .. M.script_path())
    M.write_run(
      id,
      M.describe({
        cmd = cmd,
        state = "finished",
        ok = false,
        started_at = started_at,
        finished_at = os.time(),
        log = log,
        summary = "  failed     could not start the background run: " .. tostring(msg),
      }, args, false, true)
    )
    return { started = false, cmd = cmd, log = log, error = msg }
  end
  return { started = true, cmd = cmd, log = log, id = id, site = start.site }
end

---@return string[]
local function missing_plugins()
  local names = {}
  for _, plugin in pairs(Config.plugins) do
    if not plugin._.installed and not plugin._.is_local and not plugin.virtual and plugin.url then
      names[#names + 1] = plugin.name
    end
  end
  table.sort(names)
  return names
end

---@return string
local function guard_path()
  return Util.join(M.dir(), "install-missing")
end

--- Record that installing the plugins that are missing now was just attempted, so that
--- `install.missing` doesn't retry them on the config reload that follows.
function M.record_missing_attempt()
  local missing = missing_plugins()
  if #missing == 0 then
    os.remove(guard_path())
  else
    Fs.write_file(guard_path(), tostring(os.time()) .. "\n" .. table.concat(missing, ",") .. "\n")
  end
end

--- Whether a config load may start a run of its own (`what`): not while an operation runs, and
--- not when that can't be told, which is logged. Asked before the guard file is written, so the
--- next load tries again.
---@param what string
---@return string? reason why not
---@return string? err
local function load_must_wait(what)
  local held, _, _, unknown = Oplock.held()
  if held then
    return "operation running", nil
  elseif held == nil then
    Util.log("warn", ("Could not start background %s: %s"):format(what, tostring(unknown)))
    return "lock state unknown", unknown
  end
  return nil, nil
end

--- `install.missing`: start a background install of missing plugins, at most once per
--- `MISSING_RETRY_SECONDS` for the same set of plugins, and never while an operation runs.
--- The background run reloads the config when it installs something; on that reload nothing is
--- missing (or the same plugins failed again and the guard skips them), so reloads don't loop.
---@return {started: boolean, missing: string[], reason?: string, log?: string, error?: string}
function M.install_missing()
  local missing = missing_plugins()
  if #missing == 0 then
    return { started = false, missing = missing, reason = "none missing" }
  end
  local key = table.concat(missing, ",")
  local guard = guard_path()
  local prev = Fs.read_file(guard)
  if prev then
    local t, prev_key = prev:match("^(%d+)\n([^\n]*)")
    t = tonumber(t)
    if t and prev_key == key and os.time() - t < M.MISSING_RETRY_SECONDS then
      return { started = false, missing = missing, reason = "recently attempted" }
    end
  end
  local reason, err = load_must_wait("install")
  if reason then
    return { started = false, missing = missing, reason = reason, error = err }
  end
  Fs.write_file(guard, tostring(os.time()) .. "\n" .. key .. "\n")
  local res = M.start("install", { reload = true }, { at_load = true })
  if res.started then
    Util.log("info", ("Installing %d missing plugin(s) in the background: %s (log: %s)"):format(#missing, key, res.log))
  else
    Util.log("warn", "Could not start background install: " .. tostring(res.error))
  end
  return { started = res.started, missing = missing, log = res.log, error = res.error }
end

--- `install.missing` for builds: start a background `cmd=build` for plugins held back because
--- their build hasn't run for their checkout. Same rules as `install_missing`: at most once per
--- `MISSING_RETRY_SECONDS` for the same set of plugins, never while an operation runs. When a failed
--- run requests a reload, the time guard suppresses another launch for the same plugins.
---@param names string[] plugins that need a build
---@return {started: boolean, reason?: string, log?: string, error?: string}
function M.build_needed(names)
  if #names == 0 then
    return { started = false, reason = "nothing to build" }
  end
  local key = table.concat(names, ",")
  local guard = Util.join(M.dir(), "build-needed")
  local prev = Fs.read_file(guard)
  if prev then
    local t, prev_key = prev:match("^(%d+)\n([^\n]*)")
    t = tonumber(t)
    if t and prev_key == key and os.time() - t < M.MISSING_RETRY_SECONDS then
      return { started = false, reason = "recently attempted" }
    end
  end
  local reason, err = load_must_wait("build")
  if reason then
    return { started = false, reason = reason, error = err }
  end
  Fs.write_file(guard, tostring(os.time()) .. "\n" .. key .. "\n")
  local res = M.start("build", { reload = true }, { at_load = true })
  if res.started then
    Util.log("info", ("Building %d plugin(s) in the background: %s (log: %s)"):format(#names, key, res.log))
  else
    Util.log("warn", "Could not start background build: " .. tostring(res.error))
  end
  return { started = res.started, log = res.log, error = res.error }
end

return M
