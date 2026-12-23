-- Background runs (`clutch.manage.job`): each run reserves its own directory for its status and
-- log, and a run that exits before it reports in is recorded as such.
--
--   tests/run.sh rex tests/job_spec.lua
--   luajit tests/job_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local windows = require("clutch.core.platform").windows
local Job = require("clutch.manage.job")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("job")

io.stderr:write("Running clutch.rex background run tests in " .. _VERSION .. "...\n")

local assert_eq, assert_true = T.assert_eq, T.assert_true

local function setup(name)
  local base = Util.join(T.tmp, name)
  clutch.setup({}, {
    root = Util.join(base, "data"),
    config_dir = Util.join(base, "config"),
    lockfile = Util.join(base, "config", "clutch-lock.json"),
    state_dir = Util.join(base, "state"),
    git = { filter = false },
    actions = { enabled = false },
    install = { missing = false },
  })
end

--- Wrap `tbl[key]` with `wrapper(orig, ...)` and return a function that restores it.
local function patch(tbl, key, wrapper)
  local orig = tbl[key]
  tbl[key] = function(...)
    return wrapper(orig, ...)
  end
  return function()
    tbl[key] = orig
  end
end

--- Run `fn(started)` with Job.start's launch faked: `start(argv, opts)` decides what happens.
local function with_start(start, cli, fn)
  local saved_backend, saved_find = Process._backend, Process.find_rex_cli
  Process._backend = { start = start }
  Process.find_rex_cli = function()
    return cli
  end
  local ok, err = pcall(fn)
  Process._backend, Process.find_rex_cli = saved_backend, saved_find
  if not ok then
    error(err, 0)
  end
end

local function fake_start()
  return { pid = 1 }, nil
end

--- A reserved run id; a failed reservation fails the test, as using nil would.
---@return string
local function reserve()
  local id, err = Job.reserve()
  return assert(id, err)
end

T.test("runs started in the same second by unseeded processes get their own ids and files", function()
  setup("ids")
  -- Stock LuaJIT doesn't seed math.random: two processes draw the same numbers.
  local unpatch = patch(math, "random", function()
    return 123456
  end)
  local a, b, hand
  local ok, err = pcall(with_start, fake_start, "/fake/rex", function()
    a = Job.start("check")
    b = Job.start("check")
    hand = Job.reserve()
  end)
  unpatch()
  assert_true(ok, tostring(err))
  assert_true(a.started and b.started, Util.inspect({ a, b }))
  assert_true(a.id ~= b.id, "two runs got the same id: " .. tostring(a.id))
  assert_true(hand and hand ~= a.id and hand ~= b.id, "a hand-started run gets its own id too")
  assert_true(a.log ~= b.log, "and their own logs: " .. tostring(a.log))
  assert_eq(Job.run(a.id).id, a.id)
  assert_eq(Job.run(b.id).id, b.id)
  assert_true(Fs.is_dir(Job.run_dir(a.id)) and Fs.is_dir(Job.run_dir(b.id)))
end)

T.test("nothing starts while it can't be told whether an operation is running", function()
  setup("lock_unknown")
  local lock = require("clutch.manage.oplock").path()
  assert_true(Fs.mkdir_p(Util.dirname(lock)))
  assert_true(Fs.write_file(lock, ""))
  local started = 0
  local res
  with_start(
    function()
      started = started + 1
      return fake_start()
    end,
    "/fake/rex",
    function()
      local restore = require("helpers.oplock").unreadable(lock)
      local ok, err = pcall(function()
        res = Job.start("update")
      end)
      restore()
      assert_true(ok, err)
      assert_eq(res.started, false)
      assert_eq(res.busy, nil, "nobody is known to hold it")
      assert_true(res.error:find("Could not tell whether another clutch.rex operation is running", 1, true), res.error)
      assert_true(res.error:find(lock, 1, true), res.error)
      assert_eq(started, 0)
      assert_eq(Job.last(), nil, "no run was published")
      assert_true(not Fs.is_dir(Job.run_dir("x"):match("^(.*)/[^/]+$")), "or reserved")
      assert_true(Job.start("update").started, "readable again, it starts")
    end
  )
end)

T.test("a nested start tells the child the directory its id was reserved in (review 5)", function()
  setup("nested")
  local pinned_dir = Util.join(T.tmp, "nested", "pinned-state")
  local argv
  Job.pin(pinned_dir)
  local ok, err = pcall(
    with_start,
    function(a, opts)
      argv = require("helpers.host").launch(a, opts)
      return { pid = 1 }, nil
    end,
    "/fake/rex",
    function()
      local res = Job.start("check")
      assert_true(res.started, Util.inspect(res))
      assert_true(Fs.is_dir(Util.join(pinned_dir, "jobs", "runs", res.id)), "reserved in the pinned directory")
    end
  )
  Job.pin(nil)
  assert_true(ok, tostring(err))
  local seen
  for _, a in ipairs(argv) do
    if a:sub(1, 10) == "job_state=" then
      seen = a:sub(11)
    end
  end
  assert_eq(seen, pinned_dir, "job_state names the directory that holds the reservation")
end)

--- A launch that really runs the detached shell command, synchronously, with `rex` replaced by
--- `cli` (e.g. a program that exits at once, as `rex do` does when the server is gone).
local function run_launcher(argv, opts)
  -- With the launcher's own environment: on Windows its command line is in there.
  local res = Process.exec(argv, { timeout = 10, env = opts and opts.env })
  if not res then
    return nil, "launcher failed"
  end
  return { pid = 1 }, nil
end

T.test("only detached jobs get the launcher, and a failed start is never retried", function()
  setup("wrapper")
  local path = Util.join(T.tmp, "space & ü.exe")
  assert_true(not pcall(clutch.set_job_launcher, "relative"))
  clutch.set_job_launcher(path)
  local calls = 0
  with_start(
    function(argv, opts)
      calls = calls + 1
      assert_eq(argv[1], path)
      assert_eq(argv[2], windows and require("clutch.core.win").comspec() or "/bin/sh")
      assert_eq(opts.detach, true)
      local id = Job.last().id
      assert_eq(opts.env.CLUTCH_JOB_LOG, Job.log_path(id))
      assert_eq(opts.env.CLUTCH_JOB_EXIT, Job.exit_path(id))
      if windows then
        -- Standard Windows quoting must leave every word after cmd.exe unchanged.
        for i = 3, #argv do
          assert_true(argv[i] ~= "" and not argv[i]:find('[%s"]'), "unsafe cmd argument: " .. argv[i])
        end
        assert_eq(opts.stderr, false)
        assert_eq(opts.stdout, false)
        assert_eq(opts.env.CLUTCH_C1, '"/fake/rex"')
        assert_true(table.concat(argv, " "):find("!CLUTCH_C1!", 1, true) ~= nil)
      end
      return nil, "launcher unavailable"
    end,
    "/fake/rex",
    function()
      local res = Job.start("sync")
      assert_eq(res.started, false)
      assert_eq(res.error, "launcher unavailable")
      assert_eq(Job.last().ok, false)
    end
  )
  assert_eq(calls, 1)
  setup("reset")
  assert_eq(Job.launcher, nil)
end)

T.test("a run whose `rex do` exits before the script reports in is recorded as failed", function()
  setup("early_exit")
  local res
  with_start(run_launcher, assert(require("helpers.host").tool("false")), function()
    res = Job.start("sync")
  end)
  assert_true(res.started, Util.inspect(res))
  local last = T.last_job()
  assert_eq(last.id, res.id)
  assert_eq(last.state, "finished", "not left as started: " .. Util.inspect(last))
  assert_eq(last.ok, false)
  assert_eq(last.exit_code, 1)
  local UI = require("clutch.ui")
  local subtitle = UI.job_subtitle(last)
  assert_true(subtitle:find("FAILED", 1, true), subtitle)
  assert_true(tostring(last.summary):find("before it reported in", 1, true), tostring(last.summary))
end)

T.test("a run that reported in but exited without finishing says so; a finished run is final", function()
  setup("claimed_exit")
  local UI = require("clutch.ui")
  local id = reserve()
  Job.write_run(id, { cmd = "update", state = "running", started_at = os.time() })
  Job.publish(id)
  Fs.write_file(Job.exit_path(id), "137\n")
  local last = T.last_job()
  assert_true(last.exited, Util.inspect(last))
  assert_true(UI.job_subtitle(last):find("without finishing", 1, true), UI.job_subtitle(last))
  Job.write_run(id, { cmd = "update", state = "finished", ok = true, started_at = os.time(), finished_at = os.time() })
  last = T.last_job()
  assert_eq(last.exited, nil, "the exit record doesn't change a finished run")
  assert_eq(last.ok, true)
end)

T.test("a run that never reported in or exited shows as unconfirmed after a while", function()
  setup("unconfirmed")
  local UI = require("clutch.ui")
  local id = reserve()
  Job.write_run(id, { cmd = "sync", state = "started", started_at = os.time() })
  Job.publish(id)
  assert_true(not T.last_job().unconfirmed, "not right away")
  Job.write_run(id, { cmd = "sync", state = "started", started_at = os.time() - Job.CONFIRM_SECONDS - 5 })
  local last = T.last_job()
  assert_true(last.unconfirmed, Util.inspect(last))
  assert_true(UI.job_subtitle(last):find("not confirmed", 1, true), UI.job_subtitle(last))
end)

T.test("a run recorded by an earlier version is still read", function()
  setup("legacy")
  Fs.mkdir_p(Job.runs_dir())
  Fs.write_file(
    Util.join(Job.runs_dir(), "100-1.json"),
    assert(Util.json_encode({ id = "100-1", cmd = "sync", state = "finished", ok = true }))
  )
  Job.publish("100-1")
  assert_eq(T.last_job().cmd, "sync")
end)

--- A run record `age` seconds old in state `state` (nil: a bare reservation), with an exit
--- record when `exit` is set.
--- The pid of a process that has exited.
---@return integer
local function dead_pid()
  local res = assert(Process.exec({ "/bin/sh", "-c", 'echo "$$"' }, { timeout = 5 }))
  return assert(tonumber(Util.trim(res.stdout)))
end

--- The pid of a process that sleeps for a minute (the caller kills it).
---@return integer
local function live_pid()
  local res =
    assert(Process.exec({ "/bin/sh", "-c", 'sleep 60 </dev/null >/dev/null 2>&1 & echo "$!"' }, { timeout = 5 }))
  return assert(tonumber(Util.trim(res.stdout)))
end

local function fake_run(age, state, exit)
  Fs.mkdir_p(Job.runs_dir())
  local id = ("%d-%d-1"):format(os.time() - age, math.random(100000, 999999))
  Fs.mkdir_p(Job.run_dir(id))
  if state then
    Job.write_run(id, { cmd = "check", state = state, started_at = os.time() - age })
  end
  if exit then
    Fs.write_file(Job.exit_path(id), "0\n")
  end
  return id
end

T.test("pruning never removes a run that is still going, however many newer runs finish (review 4)", function()
  setup("prune_running")
  local running = fake_run(600, "running")
  local started = fake_run(590, "started")
  local finished = {}
  for i = 1, Job.KEEP_RUNS + 5 do
    finished[i] = fake_run(500 - i, "finished")
  end
  local latest = fake_run(0, "running")
  Job.publish(latest)
  Job.prune_runs(latest)
  assert_true(Fs.is_dir(Job.run_dir(running)), "the older running check keeps its directory")
  assert_true(Fs.is_dir(Job.run_dir(started)), "so does a run that hasn't reported in yet")
  assert_true(Fs.is_dir(Job.run_dir(latest)))
  local left = 0
  for _, id in ipairs(finished) do
    if Fs.is_dir(Job.run_dir(id)) then
      left = left + 1
    end
  end
  assert_eq(left, Job.KEEP_RUNS, "the retention count applies to finished runs")
  assert_true(Fs.is_dir(Job.run_dir(finished[#finished])), "the newest finished runs are the ones kept")
  assert_true(not Fs.is_dir(Job.run_dir(finished[1])), "the oldest finished run is removed")
end)

T.test("a start from the config load leaves old runs for a later one", function()
  setup("prune_at_load")
  for i = 1, Job.KEEP_RUNS + 2 do
    fake_run(500 - i, "finished")
  end
  local function runs()
    return #Fs.list_dir(Job.runs_dir())
  end
  with_start(
    function()
      return {}
    end,
    "/nowhere/rex",
    function()
      assert_true(Job.start("install", nil, { at_load = true }).started)
      assert_eq(runs(), Job.KEEP_RUNS + 3)
      -- On Windows the run itself does it, whoever started it.
      assert_true(Job.start("install").started)
      assert_eq(runs(), windows and Job.KEEP_RUNS + 4 or Job.KEEP_RUNS + 2)
    end
  )
end)

T.test("abandoned reservations and runs are pruned separately (review 4)", function()
  setup("prune_abandoned")
  local fresh_reservation = fake_run(5, nil)
  local old_reservation = fake_run(Job.CONFIRM_SECONDS + 10, nil)
  local dead = fake_run(Job.ABANDON_SECONDS + 10, "running")
  if not windows then
    Fs.write_file(Job.pid_path(dead), dead_pid() .. "\n")
  end
  local exited = fake_run(Job.ABANDON_SECONDS + 10, "running", true)
  Job.prune_runs()
  assert_true(Fs.is_dir(Job.run_dir(fresh_reservation)), "a reservation about to record its status is kept")
  assert_true(not Fs.is_dir(Job.run_dir(old_reservation)), "a reservation that never recorded a status goes")
  if windows then
    assert_true(Fs.is_dir(Job.run_dir(dead)), "without a pid the run is kept")
  else
    assert_true(not Fs.is_dir(Job.run_dir(dead)), "a run that never finished in a day and whose process is gone goes")
  end
  assert_true(Fs.is_dir(Job.run_dir(exited)), "a run with an exit record is final and within the limit")
end)

T.test("a run whose status can't be read right now is not taken for a reservation", function()
  setup("prune_unreadable")
  -- An Install that has been running for 80 seconds, and a newer Check that is the latest run.
  local install = fake_run(Job.CONFIRM_SECONDS + 20, "running")
  Fs.write_file(Job.log_path(install), "clutch.rex install\n")
  local status = assert(Fs.read_file(Job.run_path(install)))
  local check = fake_run(5, "running")
  Job.publish(check)
  local saved = { read_all = Fs.read_all, read_file = Fs.read_file, rm_rf = Fs.rm_rf }
  local failed, removals = 0, 0
  local ok, err = pcall(function()
    -- One pruning in which the status is there and can't be read.
    for _, name in ipairs({ "read_all", "read_file" }) do
      Fs[name] = function(path)
        if path == Job.run_path(install) then
          failed = failed + 1
          return nil, "Input/output error", false
        end
        return saved[name](path)
      end
    end
    ---@diagnostic disable-next-line: duplicate-set-field -- counts what the pruning removes
    Fs.rm_rf = function(path)
      removals = removals + 1
      return saved.rm_rf(path)
    end
    Job.prune_runs()
    Fs.read_all, Fs.read_file, Fs.rm_rf = saved.read_all, saved.read_file, saved.rm_rf
    assert_true(failed > 0, "the pruning looked at the status")
    assert_eq(removals, 0, "nothing is removed")
    assert_eq(Fs.read_file(Job.run_path(install)), status, "the status is kept")
    assert_eq(Fs.read_file(Job.log_path(install)), "clutch.rex install\n", "and the log")

    -- Read again, it is a run that recorded a status: age alone doesn't remove it.
    Job.prune_runs()
    assert_eq(Job.run(install).state, "running")
    -- A status file that isn't there is another matter: that reservation goes.
    os.remove(Job.run_path(install))
    Job.prune_runs()
    assert_true(not Fs.is_dir(Job.run_dir(install)), "a reservation that never recorded a status goes")
    assert_true(Fs.is_dir(Job.run_dir(check)))
  end)
  Fs.read_all, Fs.read_file, Fs.rm_rf = saved.read_all, saved.read_file, saved.rm_rf
  assert_true(ok, err)
end)

T.test("an unfinished run whose process is alive, or unknown, is never pruned by age (review 5)", function()
  setup("prune_alive")
  if windows then
    local unknown = fake_run(Job.ABANDON_SECONDS * 3, "started")
    local recorded, why = Job.record_own_pid(unknown)
    assert_true(recorded ~= nil, "no pid recorded: " .. tostring(why))
    local own = assert(tonumber(Fs.read_file(Job.pid_path(unknown))))
    assert_eq(own, recorded, "the pid file holds what the call returned")
    Job.prune_runs()
    assert_true(Job.alive(own) and Fs.is_dir(Job.run_dir(unknown)), "the current process is alive")
    return
  end
  local pid = live_pid()
  local ok, err = pcall(function()
    assert_true(Job.alive(pid), "the sleeping process is alive")
    assert_true(not Job.alive(dead_pid()), "an exited process is not")
    local slept = fake_run(Job.ABANDON_SECONDS * 3, "running")
    Fs.write_file(Job.pid_path(slept), pid .. "\n")
    local started = fake_run(Job.ABANDON_SECONDS * 3, "started")
    Fs.write_file(Job.pid_path(started), pid .. "\n")
    local unknown = fake_run(Job.ABANDON_SECONDS * 3, "running")
    local young_dead = fake_run(60, "running")
    Fs.write_file(Job.pid_path(young_dead), dead_pid() .. "\n")
    -- Newer runs own the latest pointer, as in the review's report.
    local latest = fake_run(0, "finished")
    Job.publish(latest)
    Job.prune_runs(latest)
    assert_true(Fs.is_dir(Job.run_dir(slept)), "a run whose process is alive keeps its status and log")
    assert_true(Fs.is_dir(Job.run_dir(started)), "so does one that hasn't reported in")
    assert_true(Fs.is_dir(Job.run_dir(unknown)), "a run with no recorded process is kept")
    assert_true(Fs.is_dir(Job.run_dir(young_dead)), "a run younger than a day is kept whatever its process")
  end)
  Process.exec({ "kill", tostring(pid) }, { timeout = 5 })
  assert_true(ok, tostring(err))
end)

--- Run `fn` with the `ps` that `Job.alive` finds replaced by a script with body `body`.
local function with_fake_ps(name, body, fn)
  local bin = Util.join(T.tmp, "fakeps_" .. name)
  Fs.mkdir_p(bin)
  Fs.write_file(Util.join(bin, "ps"), "#!/bin/sh\n" .. body .. "\n")
  Process.exec({ "chmod", "+x", Util.join(bin, "ps") }, { timeout = 5 })
  local path = bin .. ":" .. (os.getenv("PATH") or "/usr/bin:/bin")
  local unpatch = patch(Process, "exec", function(orig, argv, opts)
    opts = opts or {}
    local env = {}
    for k, v in pairs(opts.env or {}) do
      env[k] = v
    end
    env.PATH = path
    local o = {}
    for k, v in pairs(opts) do
      o[k] = v
    end
    o.env = env
    return orig(argv, o)
  end)
  -- Without procfs (as on macOS), so `ps` is what decides, on Linux too.
  local proc = Job.PROC
  Job.PROC = Util.join(T.tmp, "no-proc")
  -- The native helper asks the system itself, not `ps`.
  local ok, err = pcall(require("helpers.native").without, fn)
  Job.PROC = proc
  unpatch()
  if not ok then
    error(err, 0)
  end
end

if not windows then
  T.test("a ps that can't answer never proves a run's process gone (review 6)", function()
    setup("prune_busybox")
    local gone = dead_pid()
    -- BusyBox's ps: no -p, a diagnostic on stderr, exit 1, nothing on stdout.
    local busybox = "echo 'ps: unrecognized option: p' >&2\nexit 1"
    -- A ps that lists nothing for any pid, without a word.
    local silent = "exit 1"
    -- A ps that answers for the pid asked about, but writes a warning.
    local noisy = 'echo "ps: warning" >&2\nexit 1'
    for _, case in ipairs({ { "busybox", busybox }, { "silent", silent }, { "noisy", noisy } }) do
      with_fake_ps(case[1], case[2], function()
        assert_true(Job.alive(gone), case[1] .. ": a ps that can't answer counts the process as alive")
        local old = fake_run(Job.ABANDON_SECONDS * 3, "running")
        Fs.write_file(Job.pid_path(old), gone .. "\n")
        local latest = fake_run(0, "finished")
        Job.publish(latest)
        Job.prune_runs(latest)
        assert_true(Fs.is_dir(Job.run_dir(old)), case[1] .. ": the day-old run keeps its status and log")
      end)
    end
    -- Without procfs, a ps that does answer (the system's) still tells the live from the gone.
    with_fake_ps("real", 'PATH="${PATH#*:}" exec ps "$@"', function()
      local pid = live_pid()
      local alive_ok = Job.alive(pid)
      Process.exec({ "kill", tostring(pid) }, { timeout = 5 })
      assert_true(alive_ok, "a live process is alive")
      -- BusyBox's ps (Alpine) has no -p: there, nothing proves the process gone without procfs.
      local probe = Process.exec({ "/bin/sh", "-c", 'ps -p "$$" -o pid=' }, { timeout = 5 })
      if probe and probe.ok then
        assert_true(not Job.alive(gone), "an exited process is gone")
      else
        assert_true(Job.alive(gone), "a ps without -p proves nothing")
      end
    end)
    -- With procfs where there is one, or ps, an exited process is gone, so its old run is pruned.
    assert_true(not Job.alive(gone), "an exited process is gone")
    local old = fake_run(Job.ABANDON_SECONDS * 3, "running")
    Fs.write_file(Job.pid_path(old), gone .. "\n")
    Job.prune_runs()
    assert_true(not Fs.is_dir(Job.run_dir(old)), "pruned once a trusted check says the process is gone")
  end)

  T.test("the launcher records the pid of the run's process (review 5)", function()
    setup("launcher_pid")
    local res
    with_start(run_launcher, assert(require("helpers.host").tool("true")), function()
      res = Job.start("sync")
    end)
    assert_true(res.started, Util.inspect(res))
    local raw = Fs.read_file(Job.pid_path(res.id))
    assert_true(raw and tonumber(raw:match("^(%d+)")) ~= nil, "pid recorded: " .. tostring(raw))
    assert_true(Fs.read_file(Job.exit_path(res.id)) == "0\n", "exit still recorded")
    -- A run started by hand records the rex do process it runs in (only inside Rex).
    local id = reserve()
    local own_pid, own_why = Job.record_own_pid(id)
    if type(rex) == "table" then
      local own = assert(Fs.read_file(Job.pid_path(id)), "no pid recorded: " .. tostring(own_why))
      local recorded = assert(tonumber(own:match("^(%d+)")), "the rex do process: " .. own)
      assert_true(Job.alive(recorded), "the rex do process: " .. own)
      assert_eq(own_pid, recorded, "the call returns the pid it recorded")
    else
      assert_eq(Fs.read_file(Job.pid_path(id)), nil, "not recorded outside Rex")
      assert_eq(own_pid, nil)
      assert_eq(own_why, "not inside Rex")
    end
  end)
else
  T.test("Windows tracks rex do itself and recognizes a missing exit record", function()
    setup("owner")
    local pipe = os.getenv("REX_SERVER") or ""
    assert(pipe:match("^npipe:////%./pipe/clutch%-%x+$") and #pipe == #"npipe:////./pipe/clutch-" + 32)
    local config = T.tmp .. "/owner.lua"
    assert(Fs.write_file(config, 'require("clutch").setup({})\n'))
    --- Whether `done` holds within ten tries. Windows can give a dead worker's PID to another
    --- program within seconds, and the worker counts as alive for as long as that one runs.
    local function soon(done)
      for try = 1, 10 do
        if done() then
          return true
        elseif try < 10 then
          rex.sleep(0.5)
        end
      end
      return false
    end
    --- Run a worker for a new run. Gives its process, the run's id and the pid it recorded.
    local function work(extra, env)
      local id = fake_run(Job.ABANDON_SECONDS + 10, "started")
      local argv = {
        assert(Process.find_rex_cli()),
        "--autostart=false",
        "do",
        "bin/clutch.lua",
        "cmd=status",
        "config=" .. config,
        "job=" .. id,
        "job_state=" .. Job.state_dir(),
        extra,
      }
      -- This file runs under `rex do` too. Behind a helper's `exec` the child would be the helper.
      local console = Process.has_console
      Process.has_console = true
      local child = assert(Process.start(argv, { env = env }))
      Process.has_console = console
      local result = assert(child:wait(20))
      assert_true(result.ok, result.stderr)
      return child, id, tonumber((Fs.read_file(Job.pid_path(id))))
    end
    local child, id, pid = work()
    assert_eq(assert(pid, "missing rex do pid"), child.pid, "the worker, not its launcher or probe")
    assert_true(
      soon(function()
        return not Job.alive(pid)
      end),
      "the child exited"
    )
    -- The operation already finished. A dead worker cannot tell us how the reload went.
    Job.write_run(
      id,
      { cmd = "install", state = "reloading", ok = true, summary = "installed", finished_at = os.time() }
    )
    Job.publish(id)
    local last = T.last_job()
    assert_eq(last.state, "reloading")
    assert_eq(last.ok, true)
    assert_eq(last.summary, "installed")
    assert_true(require("clutch.ui").job_subtitle(last):find("reload pending", 1, true))
    -- Simulate a missing final write using the real departed worker's identity.
    Job.write_run(id, { cmd = "status", state = "running" })
    Job.publish(fake_run(0, "finished"))
    assert_true(
      soon(function()
        Job.prune_runs()
        return not Fs.is_dir(Job.run_dir(id))
      end),
      "a day-old abandoned run can be pruned"
    )
    -- A SystemRoot without Windows PowerShell stands for a machine that blocks it.
    local blocked = { SystemRoot = Util.join(T.tmp, "no windows here") }
    -- What the runner's server is: on this machine, on the pipe checked above.
    local told, _, told_pid = work("local_server=true", blocked)
    assert_eq(assert(told_pid, "missing pid from the server"), told.pid, "the server names the worker")
    local _, unknown, no_pid = work(nil, blocked)
    if not require("clutch.core.native").has("proc.parent") then
      assert_eq(no_pid, nil, "no way left to learn the pid")
      Job.write_run(unknown, { cmd = "status", state = "running" })
      Job.publish(fake_run(0, "finished"))
      Job.prune_runs()
      assert_true(Fs.is_dir(Job.run_dir(unknown)), "a run without a pid is never taken for dead")
    end
  end)

  T.test("the Windows launcher records the exit without claiming a pid", function()
    setup("launcher_exit")
    local res
    with_start(run_launcher, assert(require("helpers.host").tool("true")), function()
      -- The native helper starts the run itself and does know its pid.
      res = require("helpers.native").without(function()
        return Job.start("sync")
      end)
    end)
    assert_true(res.started, Util.inspect(res))
    assert_eq(Fs.read_file(Job.pid_path(res.id)), nil)
    assert_eq(tonumber(Fs.read_file(Job.exit_path(res.id))), 0)
  end)
end

T.finish()
