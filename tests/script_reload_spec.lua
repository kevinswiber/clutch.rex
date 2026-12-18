-- bin/clutch.lua's config reload: reading `server.config_reload` diagnostics, recording the
-- outcome in the run's status file (jobs/runs/<id>/status.json, named by jobs/last.json),
-- showing it in Last Background Run, and the exit status; and across runs, an older run never
-- overwrites a newer run's status, a reload in flight shows as pending, and old run records are
-- pruned.
--
--   tests/run.sh rex tests/script_reload_spec.lua
--   luajit tests/script_reload_spec.lua
--   lua5.4 tests/script_reload_spec.lua
--
-- Under a standalone interpreter, when a `rex` binary is found, it also runs bin/clutch.lua
-- through `rex do` against a scratch Rex server whose config breaks once the plugin is
-- installed. Set CLUTCH_TEST_NO_SERVER=1 to skip that, or CLUTCH_TEST_REX to pick the binary.

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Clutch = require("clutch")
local Fs = require("clutch.core.fs")
local Job = require("clutch.manage.job")
local Oplock = require("clutch.manage.oplock")
local Process = require("clutch.core.process")
local Script = require("clutch.script")
local UI = require("clutch.ui")
local Util = require("clutch.core.util")
local Server = require("helpers.server")
local T = require("helpers.build").new("script_reload")

io.stderr:write("Running clutch.rex script reload tests in " .. _VERSION .. "...\n")

-- Child processes run elsewhere, so make root_dir absolute.
root_dir = require("helpers.host").root(root_dir)

--- A Rex config that sets clutch.rex up under `base` with `specs_lua`, then runs `after_lua`.
local function make_config(base, specs_lua, after_lua)
  local paths = {
    config = Util.join(base, "config", "init.lua"),
    root = Util.join(base, "data"),
    lockfile = Util.join(base, "config", "clutch-lock.json"),
    state = Util.join(base, "state"),
  }
  Fs.write_file(
    paths.config,
    table.concat({
      -- A server's config load finds clutch.rex only through package.path.
      ("package.path = %q .. package.path"):format(root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;"),
      ("require(%q).setup(%s, {"):format("clutch", specs_lua),
      ("  root = %q, lockfile = %q, state_dir = %q,"):format(paths.root, paths.lockfile, paths.state),
      "  git = { filter = false },",
      "})",
      after_lua or "",
      "",
    }, "\n")
  )
  return paths.config, paths
end

--- Run `fn` with background starts faked: Job.start records the argv instead of running it.
local function with_fake_start(fn)
  local started = {}
  local saved_backend, saved_find = Process._backend, Process.find_rex_cli
  Process._backend = {
    start = function(argv, o)
      started[#started + 1] = { argv = require("helpers.host").launch(argv, o), opts = o }
      return { pid = 1 }, nil
    end,
  }
  Process.find_rex_cli = function()
    return "/fake/rex"
  end
  local ok, err = pcall(fn, started)
  Process._backend, Process.find_rex_cli = saved_backend, saved_find
  if not ok then
    error(err, 0)
  end
end

--- The titles of the Last Background Run lines for `last`, one per line.
local function titles(last)
  local shown = {}
  for _, l in ipairs(UI.job_lines(last)) do
    shown[#shown + 1] = l.title
  end
  return table.concat(shown, "\n")
end

T.test("reload_outcome: error diagnostics fail the reload, others are warnings", function()
  local r = Script.reload_outcome({ generation = 3, diagnostics = {} })
  T.assert_eq(r.reloaded, true)
  T.assert_eq(r.error, nil)
  T.assert_eq(r.generation, 3)
  r = Script.reload_outcome({
    generation = 4,
    diagnostics = {
      { severity = "warning", source = "init.lua:9", message = "unknown key" },
      { severity = "error", source = "init.lua:2", message = "boom" },
      { severity = "error", message = "second" },
      { severity = "mystery", message = "treated as a warning" },
    },
  })
  T.assert_eq(r.reloaded, false)
  T.assert_eq(r.error, "init.lua:2: boom; second")
  T.assert_eq(#r.warnings, 2)
  T.assert_eq(r.warnings[1], "init.lua:9: unknown key")
  -- The server always replies with `generation` and `diagnostics`; a reply without them doesn't
  -- say the config loaded, so it isn't a success.
  for _, reply in ipairs({ false, "ok", {}, { diagnostics = {} } }) do
    r = Script.reload_outcome(reply)
    T.assert_eq(r.reloaded, false, "reply " .. Util.inspect(reply))
    T.assert_true(r.error and r.error:find("didn't say", 1, true), tostring(r.error))
  end
  r = Script.reload_outcome(nil)
  T.assert_eq(r.reloaded, false, "no reply body")
end)

T.test("reload reads the server.config_reload response, not just whether it answered", function()
  -- reload tidies the state directory: one of this test's own.
  Clutch.setup({}, T.options(Util.join(T.tmp, "reload")))
  local had_rex = type(rex) == "table"
  local saved = had_rex and rex.call or nil
  if not had_rex then
    ---@diagnostic disable-next-line: missing-fields -- a bare stand-in; only `call` is used
    _G.rex = {}
  end
  ---@diagnostic disable-next-line: duplicate-set-field -- replaces rex.call on purpose
  rex.call = function(method)
    T.assert_eq(method, "server.config_reload")
    return { generation = 2, diagnostics = { { severity = "error", source = "init.lua:5", message = "bad" } } }
  end
  local ok, res = pcall(Script.reload)
  if had_rex then
    rex.call = saved
  else
    _G.rex = nil
  end
  T.assert_true(ok, tostring(res))
  T.assert_eq(res.reloaded, false)
  T.assert_eq(res.error, "init.lua:5: bad")
end)

-- Each config load leaves a small file named after what it did for plugins, for Rex to read
-- (`Source.publish`). A run clears them before the reload, which writes the one it needs.
T.test("reload removes the records of earlier config loads before it asks the server", function()
  local Loader = require("clutch.core.loader")
  local base = Util.join(T.tmp, "records")
  Clutch.setup({}, T.options(base))
  local dir = Loader.did_dir()
  T.assert_eq(dir, Util.join(base, "state", "config-load"))
  local record = Util.join(dir, ("0123456789abcdef"):rep(4) .. ".lua")
  local other = Util.join(dir, "notes.lua")
  Fs.mkdir_p(dir)
  assert(Fs.write_file(record, "-- a load's record\n"))
  assert(Fs.write_file(other, "-- not a record\n"))

  local had_rex = type(rex) == "table"
  local saved = had_rex and rex.call or nil
  if not had_rex then
    ---@diagnostic disable-next-line: missing-fields -- a bare stand-in; only `call` is used
    _G.rex = {}
  end
  local there_at_reload
  ---@diagnostic disable-next-line: duplicate-set-field -- replaces rex.call on purpose
  rex.call = function()
    there_at_reload = Fs.fast_file_exists(record)
    return { generation = 2, diagnostics = {} }
  end
  local ok, res = pcall(Script.reload)
  if had_rex then
    rex.call = saved
  else
    _G.rex = nil
  end
  T.assert_true(ok, tostring(res))
  T.assert_eq(res.reloaded, true)
  T.assert_eq(there_at_reload, false, "the record was gone when the server was asked")
  T.assert_true(Fs.fast_file_exists(other), "a file that isn't a record stays")
end)

T.test("a failed reload exits 1, is recorded in the run's status, and shows in Last Background Run", function()
  local repo = T.make_repo("rl", "rl")
  local base = Util.join(T.tmp, "main")
  local config = make_config(base, ("{ { url = %q, name = 'rl', opts = {} } }"):format(repo.url))
  local out = {}
  -- What a run records about holding the operation lock, and what the files said just then.
  local noted, cleared = {}, {}
  local note_lock, clear_lock = Job.note_lock, Job.clear_lock
  --- The holder's line in the lock file, as others read it (it ends with a carriage return on
  --- Windows).
  local function lock_line()
    return (assert(Fs.read_file(Oplock.path())):match("^([^\r\n]*)"):gsub("%s+$", ""))
  end
  ---@diagnostic disable-next-line: duplicate-set-field -- wrapped to see when the script calls it
  Job.note_lock = function(id, identity)
    noted[#noted + 1] = { id = id, identity = identity, line = lock_line() }
    return note_lock(id, identity)
  end
  ---@diagnostic disable-next-line: duplicate-set-field -- wrapped to see when the script calls it
  Job.clear_lock = function(identity)
    local claim = Fs.read_file(assert(Job.lock_path(identity)))
    cleared[#cleared + 1] = { identity = identity, claim = claim, line = lock_line() }
    return clear_lock(identity)
  end
  local ran, why = pcall(function()
    local code = Script.main({ cmd = "install", config = config }, {
      print = function(s)
        out[#out + 1] = s
      end,
      reload = function()
        return { reloaded = false, error = "init.lua:7: broken", warnings = { "init.lua:1: odd" } }
      end,
    })
    T.assert_eq(code, 1, table.concat(out, "\n"))
    local last = T.last_job()
    -- While it held the lock the run said so, as the line the lock file had, and it took
    -- that back before it let the lock go.
    T.assert_eq(#noted, 1)
    T.assert_eq(noted[1].id, last.id)
    T.assert_eq(noted[1].identity, noted[1].line)
    T.assert_eq(#cleared, 1)
    T.assert_eq(cleared[1].identity, noted[1].identity)
    T.assert_eq(cleared[1].claim, last.id .. "\n", "the claim to that hold named this run until then")
    T.assert_eq(cleared[1].line, noted[1].identity, "taken back while the lock file still had its line")
    T.assert_true(not Fs.exists(assert(Job.lock_path(noted[1].identity))), "no claim once the lock is free")
    T.assert_eq(Oplock.on_acquire, nil, "it stops listening when it is done")
    T.assert_eq(Oplock.on_release, nil)

    -- Check for Updates is a run too, but works without the lock: it records nothing.
    code = Script.main({ cmd = "check", config = config }, { print = function() end })
    T.assert_eq(code, 0)
    T.assert_eq(T.last_job().cmd, "check")
    T.assert_true(T.last_job().id ~= last.id, "the check is the latest run")
    local first = Job.result(last.id)
    T.assert_eq(first.id, last.id)
    T.assert_eq(first.operation_ok, true)
    T.assert_eq(first.changed, true)
    T.assert_eq(first.reload, true)
    T.assert_eq(first.reloaded, false)
    T.assert_eq(first.ok, false)
    T.assert_eq(first.terminal, true)
    T.assert_eq(first.reload_error, nil)
    T.assert_eq(first.exit_code, nil) -- foreground run
    T.assert_eq(#noted, 1)
    T.assert_eq(#cleared, 1)
    T.assert_eq(#Fs.list_dir(Job.claims_dir()), 0, "no claim is left")
    -- The rest of this test looks at the Install as the latest run again.
    Job.publish(last.id)
  end)
  Job.note_lock, Job.clear_lock = note_lock, clear_lock
  T.assert_true(ran, why)
  local code = 1
  local text = table.concat(out, "\n")
  T.assert_eq(code, 1, text)
  T.assert_true(text:find("installed  rl", 1, true), text)
  T.assert_true(text:find("Could not reload the Rex config: init.lua:7: broken", 1, true), text)
  T.assert_true(text:find("warning    init.lua:1: odd", 1, true), text)

  local last = T.last_job()
  T.assert_eq(last.ok, false, "the run failed")
  T.assert_eq(last.changed, true)
  T.assert_eq(last.reload, true)
  T.assert_eq(last.reloaded, false)
  T.assert_eq(last.reload_error, "init.lua:7: broken")
  local lines = UI.job_lines(last)
  local shown_titles = {}
  for _, l in ipairs(lines) do
    shown_titles[#shown_titles + 1] = l.title
  end
  local shown = table.concat(shown_titles, "\n")
  T.assert_true(shown:find("FAILED", 1, true), shown)
  T.assert_true(shown:find("Rex config reload FAILED: init.lua:7: broken", 1, true), shown)
  T.assert_true(shown:find("Reload warning: init.lua:1: odd", 1, true), shown)

  -- A good reload after a change: ok, and recorded as reloaded.
  repo.commit("x.txt", "x\n")
  code = Script.main({ cmd = "update", config = config }, {
    print = function() end,
    reload = function()
      return { reloaded = true }
    end,
  })
  T.assert_eq(code, 0)
  last = T.last_job()
  T.assert_eq(last.ok, true)
  T.assert_eq(last.reloaded, true)
  T.assert_eq(UI.job_lines(last)[#UI.job_lines(last)].title, "Reloaded the Rex config")
end)

T.test("the reload outcome doesn't overwrite a status file a later run took over", function()
  local repo = T.make_repo("own", "own")
  local base = Util.join(T.tmp, "own")
  local config = make_config(base, ("{ { url = %q, name = 'own', opts = {} } }"):format(repo.url))
  local code = Script.main({ cmd = "install", config = config }, {
    print = function() end,
    reload = function()
      -- The reload starts another background run, which writes its own status.
      Job.write_run("other", { cmd = "build", state = "started", started_at = os.time() })
      Job.publish("other")
      return { reloaded = false, error = "x" }
    end,
  })
  T.assert_eq(code, 1)
  T.assert_eq(T.last_job().id, "other", "the newer run's status stays")
end)

T.test("an older run's reload outcome never overwrites a newer run's status", function()
  local repo = T.make_repo("newer", "newer")
  local base = Util.join(T.tmp, "newer")
  local config = make_config(base, ("{ { url = %q, name = 'newer', opts = {} } }"):format(repo.url))
  local reloading, fired, newer, started = false, false, nil, nil
  -- The moment this run touches the job files after its reload (right after a read, as a check
  -- of who is latest would; right before a write), a newer run starts.
  local saved_read, saved_write = Fs.read_file, Fs.write_file
  local function maybe_start(path)
    if reloading and not fired and path:find("/jobs/", 1, true) then
      fired = true
      with_fake_start(function(s)
        newer = Job.start("build", { reload = true })
        started = s
      end)
    end
  end
  Fs.read_file = function(path)
    local content, err = saved_read(path)
    maybe_start(path)
    return content, err
  end
  Fs.write_file = function(path, content)
    maybe_start(path)
    return saved_write(path, content)
  end
  local ok, code = pcall(Script.main, { cmd = "install", config = config }, {
    print = function() end,
    reload = function()
      reloading = true
      return { reloaded = false, error = "older run's reload failed" }
    end,
  })
  Fs.read_file, Fs.write_file = saved_read, saved_write
  T.assert_true(ok, tostring(code))
  T.assert_eq(code, 1)
  assert(newer and newer.started, "the newer run started: " .. Util.inspect(newer))
  assert(started, "the fake launcher saw the newer run")
  T.assert_eq(#started, 1)
  local line = table.concat(started[1].argv, " ")
  T.assert_true(newer.id and line:find(" job=" .. newer.id, 1, true), "the run is told its id: " .. line)
  local last = T.last_job()
  T.assert_eq(last.cmd, "build", "the newer run is the latest: " .. Util.inspect(last))
  T.assert_eq(last.state, "started")
  T.assert_eq(last.reload_error, nil, "the older outcome isn't written into it")
end)

T.test("a reload in flight shows as pending, not as a finished success", function()
  local repo = T.make_repo("pend", "pend")
  local base = Util.join(T.tmp, "pend")
  local config = make_config(base, ("{ { url = %q, name = 'pend', opts = {} } }"):format(repo.url))
  local during
  local code = Script.main({ cmd = "install", config = config }, {
    print = function() end,
    reload = function()
      -- What Last Background Run shows if the run is killed during the reload call.
      during = assert(Job.last())
      local pending = Job.result(during.id)
      T.assert_eq(pending.state, "reloading")
      T.assert_eq(pending.operation_ok, true)
      T.assert_eq(pending.terminal, false)
      T.assert_eq(pending.ok, nil)
      return { reloaded = true }
    end,
  })
  T.assert_eq(code, 0)
  T.assert_true(during, "a status was recorded before reloading")
  T.assert_true(during.state ~= "finished", "not finished while the reload is in flight: " .. Util.inspect(during))
  local shown = titles(during)
  T.assert_true(shown:find("reload pending", 1, true), shown)
  T.assert_true(not shown:find("finished", 1, true), shown)
  T.assert_true(not shown:find("Reloaded", 1, true), shown)
  local last = T.last_job()
  T.assert_eq(last.state, "finished")
  T.assert_eq(last.reloaded, true)
  T.assert_eq(UI.job_lines(last)[#UI.job_lines(last)].title, "Reloaded the Rex config")
end)

T.test("old finished run records are pruned, and the latest is kept", function()
  local dir = Util.join(T.tmp, "prune_state")
  local Config = require("clutch.core.config")
  local saved = Config.options.state_dir
  Config.options.state_dir = dir
  local ok, err = pcall(function()
    local ids = {}
    with_fake_start(function()
      for _ = 1, Job.KEEP_RUNS + 5 do
        local res = Job.start("check")
        T.assert_true(res.started)
        ids[#ids + 1] = res.id
      end
    end)
    -- Faked starts never run, so they never finish: none of them may be pruned (review 4).
    T.assert_eq(#Fs.list_dir(Job.runs_dir()), Job.KEEP_RUNS + 5, "unfinished runs are kept")
    -- Once their launchers record exits they are final, and only the newest are kept.
    for _, id in ipairs(ids) do
      Fs.write_file(Job.exit_path(id), "0\n")
    end
    Job.prune_runs()
    T.assert_eq(#Fs.list_dir(Job.runs_dir()), Job.KEEP_RUNS, "only the newest runs are kept")
    T.assert_eq(T.last_job().cmd, "check", "the latest run is still there")
  end)
  Config.options.state_dir = saved
  if not ok then
    error(err, 0)
  end
end)

--- Run `fn` with `tbl[key]` replaced by `value`.
local function with_patched(tbl, key, value, fn)
  local saved = tbl[key]
  tbl[key] = value
  local ok, err = pcall(fn)
  tbl[key] = saved
  if not ok then
    error(err, 0)
  end
end

--- Script.main(args) with a reload that succeeds; returns the exit status, whether the reload
--- was asked for, and the printed text.
local function main_reloading(args)
  local out, reloaded = {}, false
  local code = Script.main(args, {
    print = function(s)
      out[#out + 1] = s
    end,
    reload = function()
      reloaded = true
      return { reloaded = true }
    end,
  })
  return code, reloaded, table.concat(out, "\n")
end

T.test("a Windows worker prunes in the launcher's state directory without republishing itself", function()
  local launcher = Util.join(T.tmp, "prune-launcher")
  local config = make_config(Util.join(T.tmp, "prune-worker"), "{}")
  local old = Util.join(launcher, "jobs", "runs", "1-2-3")
  T.assert_true(Fs.mkdir_p(old))
  local first, latest
  with_patched(require("clutch.core.config").options, "state_dir", launcher, function()
    with_fake_start(function()
      first = Job.start("sync")
      latest = Job.start("check")
    end)
    T.assert_true(first.started and latest.started)
    T.assert_eq(Fs.is_dir(old), require("clutch.core.platform").windows, "only Windows defers pruning")
    T.assert_eq(T.last_job().id, latest.id)
  end)
  local code, _, text = main_reloading({ cmd = "sync", config = config, job = first.id, job_state = launcher })
  T.assert_eq(code, 0, text)
  T.assert_true(not Fs.is_dir(old), "the abandoned reservation was pruned")
  with_patched(require("clutch.core.config").options, "state_dir", launcher, function()
    T.assert_eq(T.last_job().id, latest.id)
    T.assert_eq(Job.run(first.id).state, "finished")
    local actual = Job.result(first.id)
    T.assert_true(first.site and actual.site and actual.site ~= first.site, "the worker used another installation")
    T.assert_eq(actual.state, "exiting")
    T.assert_eq(actual.terminal, false) -- no real launcher here to write the exit
  end)
end)

T.test("an operation whose loaders or lockfile weren't written fails, and still reloads (review 4)", function()
  local Shell = require("clutch.manage.shell")
  local Lock = require("clutch.manage.lock")
  local function shell_fails()
    return { pending = {}, changed = {}, plugins = {}, error = "disk full" }
  end
  local function lock_fails()
    return false, "read-only file system"
  end
  local repo = T.make_repo("persist", "persist")
  local base = Util.join(T.tmp, "persist")
  local config, paths = make_config(base, ("{ { url = %q, name = 'persist', opts = {} } }"):format(repo.url))

  local cases = {
    { cmd = "install", tbl = Shell, key = "sync_loaders", value = shell_fails, says = "disk full" },
    { cmd = "update", tbl = Lock, key = "update", value = lock_fails, says = "read-only", change = true },
    { cmd = "update", tbl = Shell, key = "sync_loaders", value = shell_fails, says = "disk full", change = true },
    { cmd = "sync", tbl = Lock, key = "update", value = lock_fails, says = "read-only", change = true },
    { cmd = "clean", tbl = Shell, key = "sync_loaders", value = shell_fails, says = "disk full", stray = true },
    { cmd = "clean", tbl = Lock, key = "update", value = lock_fails, says = "read-only", stray = true },
  }
  for i, c in ipairs(cases) do
    if c.change then
      repo.commit("c" .. i .. ".txt", tostring(i) .. "\n")
    end
    if c.stray then
      Fs.mkdir_p(Util.join(paths.root, "stray" .. i))
    end
    local code, reloaded, text
    with_patched(c.tbl, c.key, c.value, function()
      code, reloaded, text = main_reloading({ cmd = c.cmd, config = config })
    end)
    local what = ("case %d (%s, %s fails)"):format(i, c.cmd, c.key)
    T.assert_eq(code, 1, what .. ": the run fails\n" .. text)
    T.assert_true(text:find(c.says, 1, true), what .. ": says why\n" .. text)
    local last = T.last_job()
    T.assert_eq(last.ok, false, what .. ": recorded as failed")
    T.assert_eq(last.changed, true, what .. ": the checkout change is kept")
    T.assert_true(reloaded, what .. ": and the config is still reloaded")
  end
end)

--- A state directory that can't be created (its parent is a file), whoever runs the tests.
local function unwritable_state(name)
  local file = Util.join(T.tmp, name .. "-not-a-dir")
  Fs.write_file(file, "")
  return Util.join(file, "state")
end

T.test("a run started by hand records itself in the configured state directory (review 4)", function()
  local repo = T.make_repo("hand", "hand")
  local base = Util.join(T.tmp, "hand")
  local config, paths = make_config(base, ("{ { url = %q, name = 'hand', opts = {} } }"):format(repo.url))
  local Config = require("clutch.core.config")
  -- What the script sees before the config load: the default state directory, unwritable here.
  local default = unwritable_state("hand")
  Config.options.state_dir = default
  local out = {}
  local code = Script.main({ cmd = "install", config = config }, {
    print = function(s)
      out[#out + 1] = s
    end,
    reload = function()
      return { reloaded = true }
    end,
  })
  local text = table.concat(out, "\n")
  T.assert_eq(code, 0, text)
  T.assert_true(not text:find("not recording", 1, true), text)
  T.assert_eq(Config.options.state_dir, Util.join(paths.state))
  local last = T.last_job()
  T.assert_true(last and last.cmd == "install" and last.state == "finished", Util.inspect(last))
  T.assert_true(Fs.is_dir(Job.run_dir(last.id)), "its reservation is in the configured directory")

  -- Both writable: the reservation is never made in the default directory.
  default = Util.join(T.tmp, "hand-default")
  Config.options.state_dir = default
  repo.commit("y.txt", "y\n")
  code = Script.main({ cmd = "update", config = config }, {
    print = function() end,
    reload = function()
      return { reloaded = true }
    end,
  })
  T.assert_eq(code, 0)
  T.assert_true(not Fs.exists(Util.join(default, "jobs")), "nothing recorded under the default directory")
  T.assert_eq(T.last_job().cmd, "update")
end)

T.test("a background run whose config fails to load records that where it was reserved (review 4)", function()
  local Config = require("clutch.core.config")
  local launcher = Util.join(T.tmp, "announced-launcher")
  local saved = Config.options.state_dir
  Config.options.state_dir = launcher
  local res, started
  with_fake_start(function(s)
    res = Job.start("sync")
    started = s
  end)
  T.assert_true(res.started, Util.inspect(res))
  local line = table.concat(started[1].argv, " ")
  T.assert_true(line:find(" job_state=" .. launcher, 1, true), "the run is told its state directory: " .. line)
  -- The run's own process starts with another (here unwritable) default state directory, and
  -- its config fails before setup() names one.
  Config.options.state_dir = unwritable_state("announced")
  local broken = Util.join(T.tmp, "announced-config", "init.lua")
  Fs.write_file(broken, "error('broken config')\n")
  local code = Script.main({ cmd = "sync", job = res.id, job_state = launcher, config = broken }, {
    print = function() end,
  })
  T.assert_eq(code, 1)
  Config.options.state_dir = launcher
  local last = T.last_job()
  Config.options.state_dir = saved
  T.assert_eq(last and last.id, res.id, Util.inspect(last))
  T.assert_eq(last.state, "finished")
  T.assert_eq(last.ok, false)
  T.assert_true(tostring(last.summary):find("broken config", 1, true), tostring(last.summary))
end)

---------------------------------------------------------------------------
-- Against a scratch server of its own (standalone interpreters only; the LuaJIT and Lua 5.4
-- runs cover it).
---------------------------------------------------------------------------

local rex_bin, why_not = Server.find_rex()
if not rex_bin then
  io.stderr:write("  SKIP  scratch server: " .. why_not .. "\n")
else
  T.test("rex do bin/clutch.lua reports a reload that breaks the config", function()
    local base = Util.join(T.tmp, "server")
    local repo = T.make_repo("brk", "brk")
    local root = Util.join(base, "data")
    -- The config loads fine until the plugin is installed, then fails.
    local config, paths = make_config(
      base,
      ("{ { url = %q, name = 'brk', opts = {} } }"):format(repo.url),
      ("if io.open(%q) then error('broken after install') end"):format(Util.join(root, "brk", "lua", "brk", "init.lua"))
    )
    Server.with({
      rex = rex_bin,
      base = base,
      config = config,
      env = { "REX_CLUTCH_PATH=" .. root_dir },
    }, function(server)
      local res =
        assert(server.exec({ "do", Util.join(root_dir, "bin", "clutch.lua"), "cmd=install", "config=" .. config }, 120))
      local text = res.stdout .. res.stderr
      T.assert_true(text:find("installed  brk", 1, true), text)
      T.assert_true(text:find("Could not reload the Rex config:", 1, true), text)
      T.assert_true(text:find("broken after install", 1, true), text)
      T.assert_true(res.code ~= 0, "exits nonzero: " .. text)
      local pointer = Util.json_decode(Fs.read_file(Util.join(paths.state, "jobs", "last.json")) or "{}")
      local last = Util.json_decode(
        Fs.read_file(Util.join(paths.state, "jobs", "runs", tostring(pointer.id), "status.json")) or "{}"
      )
      T.assert_eq(last.ok, false, Util.inspect(last))
      T.assert_eq(last.reloaded, false, Util.inspect(last))
      T.assert_true(tostring(last.reload_error):find("broken after install", 1, true), Util.inspect(last))
    end)
  end)
end

T.finish()
