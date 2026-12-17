-- The run viewer (`clutch.watch`, `cmd=watch`), the steps operations report while they run
-- (`clutch.manage.progress`), and the floating pane the Plugins actions open it in.
--
--   tests/run.sh rex tests/watch_spec.lua
--   luajit tests/watch_spec.lua
--   lua5.4 tests/watch_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Job = require("clutch.manage.job")
local Oplock = require("clutch.manage.oplock")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Progress = require("clutch.manage.progress")
local Script = require("clutch.script")
local UI = require("clutch.ui")
local Util = require("clutch.core.util")
local Watch = require("clutch.watch")
local clutch = require("clutch")
local T = require("helpers.build").new("watch")
local kill_holder = require("helpers.oplock").kill_holder

io.stderr:write("Running clutch.rex run viewer tests in " .. _VERSION .. "...\n")

local assert_eq, assert_true = T.assert_eq, T.assert_true

--- setup() with every path under a directory of its own; returns the options.
local function setup(name, extra)
  local opts = T.options(Util.join(T.tmp, name), extra)
  clutch.setup({}, opts)
  return opts
end

--- A reserved run with `status` and, when given, an output log holding `log`.
---@return string id
local function make_run(status, log)
  local id = assert(Job.reserve())
  if log then
    Fs.write_file(Job.log_path(id), log)
    status.log = Job.log_path(id)
  end
  Job.write_run(id, status)
  Job.publish(id)
  return id
end

local function append(path, text)
  local f = assert(io.open(path, "ab"))
  f:write(text)
  f:close()
end

--- A viewer environment that records what is written and never really waits. `on_sleep(n)`
--- runs at the nth sleep, where a test changes the run's files as the run itself would; each
--- sleep takes `tick` seconds of the fake clock (default 0). Keys put in `typed` are read one
--- at a time.
local function env(on_sleep, tick)
  local e = { out = {}, sleeps = 0, waits = 0, time = 1000, typed = {} }
  e.key = function()
    return table.remove(e.typed, 1)
  end
  e.focused = 0
  e.focus = function()
    e.focused = e.focused + 1
  end
  e.write = function(s)
    e.out[#e.out + 1] = s
  end
  e.sleep = function()
    e.sleeps = e.sleeps + 1
    e.time = e.time + (tick or 0)
    if e.sleeps > 200 then
      error("the viewer never ended", 0)
    end
    if on_sleep then
      on_sleep(e.sleeps, e)
    end
  end
  e.wait = function()
    e.waits = e.waits + 1
    return e.lines and table.remove(e.lines, 1)
  end
  e.now = function()
    return e.time
  end
  e.columns = function()
    return 40
  end
  e.alive = function()
    return true
  end
  e.text = function()
    return table.concat(e.out)
  end
  return e
end

--- `text` without escape sequences.
local function plain(text)
  text = text:gsub("\27%][^\27]*\27\\", "")
  text = text:gsub("\27%[[%d;?]*[A-Za-z]", "")
  return text
end

local function has(text, needle, msg)
  assert_true(text:find(needle, 1, true), (msg or "expected") .. " `" .. needle .. "` in:\n" .. text)
end

local function lacks(text, needle, msg)
  assert_true(not text:find(needle, 1, true), (msg or "unexpected") .. " `" .. needle .. "` in:\n" .. text)
end

T.test("progress: nobody listens by default, a sink gets each step, and a raising sink is harmless", function()
  Progress.set(nil)
  Progress.emit("fetching", "a")
  local got = {}
  Progress.set(function(verb, text)
    got[#got + 1] = verb .. "|" .. text
  end)
  Progress.emit("fetching", Progress.plugins(3))
  Progress.emit("building", "one")
  Progress.set(function()
    error("boom")
  end)
  Progress.emit("fetching", "b")
  Progress.set(nil)
  assert_eq(table.concat(got, ","), "fetching|3 plugins,building|one")
  assert_eq(Progress.plugins(1), "1 plugin")
  assert_eq(Progress.parse(Progress.line("fetching", "3 plugins")), "fetching 3 plugins")
  assert_eq(Progress.parse("  updated    a 1 -> 2"), nil, "a summary line is not a step")
  assert_eq(Progress.parse("clutch.rex sync (config /x)"), nil)
end)

T.test("operations report their slow steps", function()
  local one = T.make_repo("one", "one")
  local two = T.make_repo("two", "two")
  local opts = T.options(Util.join(T.tmp, "steps"))
  T.load({
    { url = one.url, name = "one", opts = {}, build = function() end },
    { url = two.url, name = "two", opts = {} },
  }, opts, { "one", "two" })
  local steps = {}
  Progress.set(function(verb, text)
    steps[#steps + 1] = verb .. " " .. text
  end)
  local function taken()
    local text = table.concat(steps, "\n")
    steps = {}
    return text
  end

  local ok, err = pcall(function()
    assert_eq(#clutch.install().failed, 0)
    assert_eq(taken(), "cloning 2 plugins\ncloning 1 of 2 done\ncloning 2 of 2 done\nbuilding one")

    assert_eq(#clutch.update().failed, 0)
    assert_eq(taken(), "fetching 2 plugins\nfetching 1 of 2 done\nfetching 2 of 2 done", "nothing to check out")

    two.commit("x.txt", "x\n")
    local res = clutch.update({ plugins = { "two" } })
    assert_eq(#res.failed, 0, Util.inspect(res.failed))
    assert_eq(taken(), "fetching two\nchecking out two", "one plugin is named, not counted")

    one.commit("y.txt", "y\n")
    assert_eq(#clutch.check().failed, 0)
    assert_eq(taken(), "checking 2 plugins\nchecking 1 of 2 done\nchecking 2 of 2 done")

    T.load({ { url = one.url, name = "one", opts = {}, build = function() end } }, opts, { "one", "two" })
    assert_eq(#clutch.clean().failed, 0)
    assert_eq(taken(), "removing two")
  end)
  Progress.set(nil)
  if not ok then
    error(err, 0)
  end
end)

T.test("script: prints each step as it starts, but not with json=true", function()
  local base = Util.join(T.tmp, "script")
  local repo = T.make_repo("sc", "sc")
  local config = Util.join(base, "config", "init.lua")
  Fs.write_file(
    config,
    ("require(%q).setup({ { url = %q, name = %q } }, { root = %q, lockfile = %q, state_dir = %q, git = { filter = false } })\n"):format(
      "clutch",
      repo.url,
      "sc",
      Util.join(base, "data"),
      Util.join(base, "config", "clutch-lock.json"),
      Util.join(base, "state")
    )
  )
  local out = {}
  local function run(args)
    out = {}
    args.config = config
    args.reload = false
    local code = Script.main(args, {
      print = function(s)
        out[#out + 1] = s
      end,
    })
    return code, table.concat(out, "\n")
  end

  local code, text = run({ cmd = "install" })
  assert_eq(code, 0, text)
  has(text, "> cloning sc\n", "the step comes first")
  assert_true(text:find("> cloning sc", 1, true) < text:find("installed  sc", 1, true), "steps before the summary")

  code, text = run({ cmd = "update", json = true })
  assert_eq(code, 0, text)
  lacks(text, "> fetching", "json output has no step lines")
  assert_eq(type(Util.json_decode(text)), "table", "still JSON")

  -- The script's sink doesn't outlive the run.
  local before = #out
  Progress.emit("fetching", "x")
  assert_eq(#out, before)
end)

T.test("watch: run by hand it prints the output as it is and says how the run ended", function()
  setup("plain")
  local id = make_run(
    { cmd = "sync", state = "finished", ok = true, started_at = 990, finished_at = 993 },
    "> fetching 2 plugins\nclutch.rex sync (config /c/init.lua)\n  updated    a 1 -> 2 fix\nReloaded the Rex config.\n"
  )
  Fs.write_file(Job.exit_path(id), "0\n")
  local e = env()
  assert_eq(Watch.main({ id = id }, e), 0)
  assert_eq(
    e.text(),
    "> fetching 2 plugins\nclutch.rex sync (config /c/init.lua)\n  updated    a 1 -> 2 fix\n"
      .. "Reloaded the Rex config.\nDone in 3s\n"
  )
  assert_eq(e.waits, 0, "returns without waiting")
  lacks(e.text(), "\27", "no escape sequences")

  -- The latest run when none is named; a failure names the log and exits 1.
  local failed = make_run(
    { cmd = "update", state = "finished", ok = false, started_at = 100, finished_at = 195 },
    "  FAILED     a: Fetch failed\n"
  )
  Fs.write_file(Job.exit_path(failed), "1\n")
  e = env()
  assert_eq(Watch.main({}, e), 1)
  has(e.text(), "  FAILED     a: Fetch failed\nFailed in 1m35s, ")
  has(e.text(), "Log: " .. Job.log_path(failed) .. "\n")
end)

T.test("watch: in the pane, steps become one status line and the result is colored", function()
  setup("pane")
  local id = make_run({ cmd = "sync", state = "running", started_at = 998 }, "> fetching 2 plugins\n")
  local log = Job.log_path(id)
  local long = "building a-plugin-with-a-very-long-name-that-does-not-fit"
  local e = env(function(n)
    if n == 1 then
      append(log, "> fetching 1 of 2 done\n")
    elseif n == 2 then
      append(log, "> " .. long .. "\n")
    elseif n == 3 then
      -- A partial line is held until its newline arrives.
      append(log, "clutch.rex sync (config /c/init.lua)\n  updated    a 1 -> 2 fi")
    elseif n == 4 then
      append(log, "x\27[31m\7\n  current    1 up to date\n")
      Job.write_run(
        id,
        { cmd = "sync", state = "reloading", ok = true, started_at = 998, finished_at = 1000, log = log }
      )
    elseif n == 5 then
      append(log, "Reloaded the Rex config.\n")
      Job.write_run(
        id,
        { cmd = "sync", state = "finished", ok = true, started_at = 998, finished_at = 1000, log = log }
      )
      Fs.write_file(Job.exit_path(id), "0\n")
    end
  end)
  assert_eq(Watch.main({ id = id, pane = true }, e), 0)
  local raw = e.text()
  local text = plain(raw)

  has(raw, "\27[2J", "clears the pane")
  has(raw, "\27]2;Plugins: Sync\27\\", "names the pane")
  has(text, "Plugins: Sync\n\n", "a run that just started shows no start time")
  lacks(text, "> fetching", "steps are not printed as lines")
  has(text, "\r⠋ fetching 2 plugins  2s", "the first status line")
  has(text, "\r⠙ fetching 1 of 2 done  2s", "a later step replaces it")
  -- 40 columns: the spinner, a space, the step, the time, and one column left free.
  assert_eq(#Watch.fit(long, 33), 33)
  has(text, "\r⠹ " .. Watch.fit(long, 33) .. "  2s\r", "cut to the pane's width")
  has(text, "\r⠸ working  2s", "past its last step")
  has(text, "\r⠼ reloading the Rex config  2s", "the run's state")
  has(text, "clutch.rex sync (config /c/init.lua)\n")
  has(text, "  updated    a 1 -> 2 fix[31m\n", "control characters in the output are dropped")
  lacks(raw, "\7")
  has(raw, "  \27[32mupdated   \27[0m a 1 -> 2 fix", "a good result's label is green")
  has(raw, "  \27[2mcurrent   \27[0m 1 up to date", "what didn't change is dim")
  has(text, "Reloaded the Rex config.\n\n✓ Done in 2s\nType q then Enter to close\n")
  assert_eq(e.waits, 1, "closed stdin ends the wait")

  local working = raw:find("\27]7501;state=working:app=clutch.rex\27\\", 1, true)
  local done = raw:find("\27]7501;state=done:app=clutch.rex\27\\", 1, true)
  assert_true(working and done and working < done, "reports working, then done, to Rex")
  lacks(raw, "state=error")
end)

T.test("watch: with keys, q or Ctrl-C closes the view while the run works, and any key once it ended", function()
  setup("keys")
  local function running()
    return make_run({ cmd = "sync", state = "running", started_at = 998 }, "> fetching 2 plugins\n")
  end

  -- Other keys are dropped; q closes the view and leaves the run alone.
  local id = running()
  local e = env(function(n, self)
    if n == 1 then
      self.typed = { "x", "\n" }
    elseif n == 3 then
      self.typed = { "j", "q", "k" }
    end
  end)
  assert_eq(Watch.main({ id = id, pane = true, keys = true }, e), 0)
  assert_eq(e.sleeps, 3, "keys other than q don't close it")
  local text = plain(e.text())
  has(text, "Plugins: Sync\nRuns in the background: q closes this view, not the run\n\n")
  lacks(text, "Press ", "no prompt: the view just closes")
  lacks(e.text(), "state=done", "nothing is reported about a run that is still going")
  assert_eq(Job.run(id).state, "running", "the run's record is untouched")

  -- Ctrl-C, should the terminal deliver it as a key.
  id = running()
  e = env(function(_, self)
    self.typed = { "\3" }
  end)
  assert_eq(Watch.main({ id = id, pane = true, keys = true }, e), 0)
  assert_eq(e.sleeps, 1)

  -- Once the run ended: any key, and keys typed during the run don't count.
  id = running()
  local log = Job.log_path(id)
  e = env(function(n, self)
    if n == 1 then
      self.typed = { "a", "b" }
    elseif n == 2 then
      append(log, "  current    2 up to date\n")
      Job.write_run(id, { cmd = "sync", state = "finished", ok = true, started_at = 998, finished_at = 999, log = log })
      Fs.write_file(Job.exit_path(id), "0\n")
    elseif n == 6 then
      self.typed = { " " }
    end
  end)
  assert_eq(Watch.main({ id = id, pane = true, keys = true }, e), 0)
  has(plain(e.text()), "✓ Done in 1s\nPress any key to close\n")
  assert_eq(e.sleeps, 6, "waits for a key typed after the run ended")
  assert_eq(e.waits, 0, "never blocks on a line")

  -- A run that had already ended has no note about closing.
  e = env()
  e.typed = { "\n" }
  assert_eq(Watch.main({ id = id, pane = true, keys = true }, e), 0)
  lacks(plain(e.text()), "Runs in the background")

  -- Without keys (stty failed), a key is never read.
  id = running()
  e = env(function(n, self)
    self.typed = { "q" }
    if n == 1 then
      self.lines = { "", "other", "q\r" }
    end
    if n == 2 then
      Fs.write_file(Job.exit_path(id), "0\n")
    end
  end)
  assert_eq(Watch.main({ id = id, pane = true }, e), 1)
  assert_eq(e.waits, 3, "queued Enter and unrelated text cannot dismiss a failure")
  has(plain(e.text()), "Type q then Enter to close\n")
end)

T.test("watch: a quiet run without a PID offers to resume or leave the viewer", function()
  setup("quiet")
  local id = make_run({ cmd = "build", state = "running", started_at = 998 }, "")
  local e = env(function(n)
    if n == 1 then
      append(Job.log_path(id), "> building a\n")
    end
  end, Watch.QUIET_SECONDS / 2)
  e.lines = { "q" }
  assert_eq(Watch.main({ id = id, pane = true }, e), 0)
  assert_eq(e.sleeps, 3, "new output restarts the quiet period")
  has(plain(e.text()), "Enter to keep watching")
  lacks(e.text(), "state=error")
  assert_eq(assert(Job.run(id)).state, "running")

  if Platform.windows then
    -- A recorded PID can still be reused or inaccessible. Keep the escape prompt.
    Fs.write_file(Job.pid_path(id), "4242\n")
  end
  e = env(function(n)
    if n == 2 then
      append(Job.log_path(id), "late output\n")
      Fs.write_file(Job.exit_path(id), "1\n")
    end
  end, Watch.QUIET_SECONDS)
  e.lines = { "", "q" }
  assert_eq(Watch.main({ id = id, pane = true }, e), 1)
  assert_eq(e.waits, 2)
  has(plain(e.text()), "late output")
  has(plain(e.text()), "Type q then Enter to close")
end)

T.test("watch: the pane asks for focus at the start and once more, never run by hand", function()
  setup("focus")
  local function running()
    return make_run({ cmd = "sync", state = "running", started_at = 998 }, "")
  end
  local function ends_at(id, n)
    return function(at)
      if at == n then
        Fs.write_file(Job.exit_path(id), "0\n")
      end
    end
  end

  -- A run that outlasts the second ask: twice, however long it goes on.
  local id = running()
  local e = env(ends_at(id, 20))
  Watch.main({ id = id, pane = true }, e)
  assert_eq(e.focused, 2)

  -- A quick run still retries before blocking on line input.
  id = running()
  e = env(ends_at(id, Watch.REFOCUS_LOOK - 2))
  Watch.main({ id = id, pane = true }, e)
  assert_eq(e.focused, 2)
  id = running()
  e = env(ends_at(id, Watch.REFOCUS_LOOK - 1))
  Watch.main({ id = id, pane = true }, e)
  assert_eq(e.focused, 2)

  -- A run that had already ended: the second ask comes while it waits for a key.
  e = env(function(n, self)
    if n == 10 then
      self.typed = { "x" }
    end
  end)
  Watch.main({ id = id, pane = true, keys = true }, e)
  assert_eq(e.focused, 2)

  e = env()
  Watch.main({ id = id }, e)
  assert_eq(e.focused, 0, "run by hand it leaves focus alone")
end)

T.test("watch: a failed run in the pane", function()
  setup("pane_failed")
  local id = make_run(
    { cmd = "update", state = "finished", ok = false, started_at = 990, finished_at = 999 },
    "clutch.rex update (config /c/init.lua)\n  FAILED     a: Fetch failed\n"
  )
  Fs.write_file(Job.exit_path(id), "1\n")
  local e = env()
  assert_eq(Watch.main({ id = id, pane = true }, e), 1)
  local raw = e.text()
  has(raw, "  \27[31mFAILED    \27[0m a: Fetch failed")
  has(plain(raw), "\n✗ Failed in 9s\nLog: " .. Job.log_path(id) .. "\nType q then Enter to close\n")
  has(raw, "\27]7501;state=error:app=clutch.rex\27\\")
  assert_eq(e.sleeps, 1, "only the focus retry waits")
end)

T.test("watch: a finished run with no exit record ends once its output settles", function()
  setup("settle")
  local id =
    make_run({ cmd = "build", state = "finished", ok = true, started_at = 1, finished_at = 2 }, "  built      a\n")
  local e = env(function(n)
    if n == 1 then
      append(Job.log_path(id), "Reloaded the Rex config.\n")
    end
  end, 0.5)
  assert_eq(Watch.main({ id = id }, e), 0)
  assert_eq(e.sleeps, 2, "keeps reading for SETTLE_SECONDS")
  has(e.text(), "  built      a\nReloaded the Rex config.\nDone in 1s, ")
end)

T.test("watch: runs that never report a result", function()
  setup("endings")
  -- Exited before it reported in: only what the `rex` CLI printed, and why there is no result.
  local id = make_run({ cmd = "sync", state = "started", started_at = 990 }, "Error: connecting to Rex server\n")
  Fs.write_file(Job.exit_path(id), "7\n")
  local e = env()
  assert_eq(Watch.main({ id = id }, e), 1)
  assert_eq(
    e.text(),
    "Error: connecting to Rex server\nThe run exited (code 7) before it started\nLog: " .. Job.log_path(id) .. "\n"
  )
  -- In the pane, an earlier run says when it started before its output.
  e = env()
  e.time = 990 + 3600
  assert_eq(Watch.main({ id = id, pane = true }, e), 1)
  has(
    plain(e.text()),
    "Plugins: Sync\nStarted "
      .. os.date("%Y-%m-%d %H:%M", 990)
      .. "\n\nError: connecting to Rex server\n\n✗ The run exited (code 7) before it started\n"
  )

  -- Reported in, then its process exited without a result.
  id = make_run({ cmd = "sync", state = "running", started_at = 990 }, "> fetching a\n")
  Fs.write_file(Job.exit_path(id), "137\n")
  e = env()
  assert_eq(Watch.main({ id = id }, e), 1)
  has(e.text(), "> fetching a\nThe run's process exited (code 137) before recording its result\n")

  -- Never reported in and never exited.
  id = make_run({ cmd = "sync", state = "started", started_at = os.time() - Job.CONFIRM_SECONDS - 5 }, "")
  e = env()
  assert_eq(Watch.main({ id = id }, e), 1)
  has(e.text(), "The run never reported in\nIt probably failed to start.\n")

  -- Still marked running, but its process is gone and nothing recorded its exit.
  id = make_run({ cmd = "sync", state = "running", started_at = 990 }, "> fetching a\n")
  Fs.write_file(Job.pid_path(id), "4242\n")
  local asked = nil
  e = env(nil, 1)
  e.alive = function(pid)
    asked = pid
    return false
  end
  assert_eq(Watch.main({ id = id, pane = true }, e), 1)
  assert_eq(asked, 4242)
  assert_eq(e.sleeps, Watch.ALIVE_SECONDS, "checked every ALIVE_SECONDS")
  has(plain(e.text()), "✗ The run's process is gone\nIt ended without recording a result.\n")

  -- A hand-started run can finish and exit during the probe, with no launcher exit file.
  id = make_run({ cmd = "sync", state = "running", started_at = 990 }, "")
  Fs.write_file(Job.pid_path(id), "4242\n")
  local finishing = env(nil, 1)
  finishing.alive = function()
    Job.write_run(id, { cmd = "sync", state = "finished", ok = true })
    return false
  end
  assert_eq(Watch.main({ id = id }, finishing), 0)
  has(finishing.text(), "Done")

  -- A live process keeps the viewer going.
  id = make_run({ cmd = "sync", state = "running", started_at = 990 }, "")
  Fs.write_file(Job.pid_path(id), "4242\n")
  e = env(function(n)
    if n == 12 then
      Fs.write_file(Job.exit_path(id), "0\n")
    end
  end, 1)
  assert_eq(Watch.main({ id = id }, e), 1)
  assert_eq(e.sleeps, 12)
end)

T.test("watch: a reload completes between reading status and finding the exit file", function()
  setup("reload_race")
  local id = make_run({ cmd = "install", state = "reloading", ok = true, finished_at = 999, summary = "pending" }, "")
  local e = env(nil, 1)
  local exists = Fs.fast_file_exists
  local exit = Job.exit_path(id)
  local published = false
  ---@diagnostic disable-next-line: duplicate-set-field -- publish exactly when the viewer checks for exit
  Fs.fast_file_exists = function(path)
    if path == exit and not published then
      published = true
      Job.write_run(id, { cmd = "install", state = "finished", ok = true, finished_at = 999, summary = "reloaded" })
      Fs.write_file(exit, "0\n")
    end
    return exists(path)
  end
  local ok, code = pcall(Watch.main, { id = id }, e)
  Fs.fast_file_exists = exists
  assert_true(ok, tostring(code))
  assert_true(published)
  assert_eq(code, 0, e.text())
  has(e.text(), "reloaded")
  lacks(e.text(), "pending")
end)

T.test("watch: a worker lost during reload already recorded the operation result", function()
  setup("reload_exit")
  for _, ok in ipairs({ true, false }) do
    local id =
      make_run({ cmd = "install", state = "reloading", ok = ok, finished_at = 999, summary = "saved result" }, "")
    Fs.write_file(Job.pid_path(id), "4242\n")
    local e = env(nil, 1)
    e.alive = function()
      return false
    end
    assert_eq(Watch.main({ id = id }, e), 1)
    has(e.text(), "saved result")
    has(e.text(), "Reload outcome unknown")
    has(e.text(), ok and "Operation succeeded" or "Operation failed")
    has(e.text(), "before recording the reload outcome")
    Fs.write_file(Job.exit_path(id), "1\n")
    local lines = UI.job_lines(Job.run(id))
    has(lines[1].title, "reload outcome unknown")
    has(lines[#lines].title, "before recording the reload outcome")
  end
end)

T.test("watch: a run with no output shows its summary, and no run says so", function()
  setup("none")
  local e = env()
  assert_eq(Watch.main({}, e), 0)
  assert_eq(e.text(), "No background run yet\n")
  e = env()
  assert_eq(Watch.main({ pane = true }, e), 0)
  has(plain(e.text()), "Plugins: Background Run\n\nNo background run yet\nType q then Enter to close\n")
  assert_eq(e.waits, 1)
  e = env()
  assert_eq(Watch.main({ id = "1-2-3" }, e), 1)
  assert_eq(e.text(), "No background run 1-2-3\n")

  -- Started from a terminal: its output went there, its summary is in the status.
  local id = make_run({
    cmd = "update",
    state = "finished",
    ok = true,
    started_at = 5,
    finished_at = 6,
    summary = "  updated    a 1 -> 2\n  current    3 up to date",
  })
  e = env(nil, 1)
  assert_eq(Watch.main({ id = id }, e), 0)
  has(e.text(), "  updated    a 1 -> 2\n  current    3 up to date\nDone in 1s")
end)

T.test("watch: helpers", function()
  assert_eq(Watch.duration(0), "0s")
  assert_eq(Watch.duration(59.9), "59s")
  assert_eq(Watch.duration(125), "2m05s")
  assert_eq(Watch.fit("abcdef", 4), "abcd")
  assert_eq(Watch.fit("abc", 4), "abc")
  assert_eq(Watch.fit("ab⠋cd", 3), "ab⠋", "columns, not bytes: never splits a character")
  assert_eq(Watch.fit("ab⠋cd", 2), "ab")
  assert_eq(Watch.fit("日本語", 3), "日", "a wide character takes two")
  assert_eq(Watch.fit("abc", 0), "")
  assert_eq(Watch.clean("a\27[2Jb\tc\0d\r"), "a[2Jb\tcd")
  assert_eq(Watch.paint("plain text"), "plain text")
  assert_eq(Watch.paint("  some-plugin installed @abc"), "  some-plugin installed @abc", "an unknown label stays")
  for cmd in pairs(Job.COMMANDS) do
    assert_true(Watch.TITLES[cmd], "a title for " .. cmd)
  end
end)

T.test("script: cmd=watch follows the named run in the named state directory", function()
  local opts = setup("cmd")
  local id =
    make_run({ cmd = "clean", state = "finished", ok = true, started_at = 1, finished_at = 1 }, "  removed    a\n")
  Fs.write_file(Job.exit_path(id), "0\n")
  -- Another config is live; the run is found through job_state.
  setup("cmd_other")
  local e = env(nil, 1)
  local out = {}
  local function put(s)
    out[#out + 1] = s
  end
  assert_eq(Script.main({ cmd = "watch", job = id, job_state = opts.state_dir }, { print = put, watch = e }), 0)
  has(e.text(), "  removed    a\nDone in 0s")
  assert_eq(Job.state_dir(), Config.options.state_dir, "the pinned state directory is released")

  -- pane and keys reach the viewer.
  e = env()
  e.typed = { "x" }
  local args = { cmd = "watch", job = id, job_state = opts.state_dir, pane = true, keys = true }
  assert_eq(Script.main(args, { print = put, watch = e }), 0)
  has(plain(e.text()), "Press any key to close\n")

  assert_eq(Script.main({ cmd = "watch", job = "../x" }, { print = put, watch = env() }), 2)
  has(table.concat(out, "\n"), "not a run id: ../x")
  assert_true(Script.USAGE:find("watch", 1, true), "usage lists watch")
end)

--- Run `fn` with a `rex` whose `session.new_layer` is `new_layer` and whose CLI is `/bin/rex`.
local function with_rex(new_layer, fn)
  local had = type(rex) == "table"
  if not had then
    ---@diagnostic disable-next-line: missing-fields -- a bare stand-in; the test fills in what is used
    _G.rex = {}
  end
  local saved = { session = rex.session, layout = rex.layout, find = Process.find_rex_cli }
  rex.session = { new_layer = new_layer }
  rex.layout = {
    block = function(b)
      return { block = b }
    end,
  }
  Process.find_rex_cli = function()
    return "/bin/rex"
  end
  local ok, err = pcall(fn)
  rex.session, rex.layout, Process.find_rex_cli = saved.session, saved.layout, saved.find
  if not had then
    _G.rex = nil
  end
  if not ok then
    error(err, 0)
  end
end

T.test("ui: a started run opens the viewer in a floating pane", function()
  local opts = setup("ui")
  local id = make_run({ cmd = "sync", state = "started", started_at = os.time() }, "")
  local calls = {}
  with_rex(function(args)
    calls[#calls + 1] = args
    return { layer_id = "layer:1", block_ids = { "block:1" }, revision = 2 }
  end, function()
    local argv = assert(Job.watch_argv(id, { pane = true }))
    local line = table.concat(argv, " ")
    has(line, "/bin/rex --autostart=false ")
    has(line, " do " .. Job.script_path() .. " cmd=watch ")
    has(line, "job=" .. id)
    has(line, "job_state=" .. opts.state_dir)
    has(line, "pane=true")

    assert_eq(UI.open_run(id), true)
    assert_eq(#calls, 1)
    local a = calls[1]
    assert_eq(table.concat(a.bounds, ","), "0.15,0.15,0.7,0.7", "the default bounds")
    assert_eq(a.focus, true)
    assert_eq(a.layout.block.flavor, "com.superlogical.terminal.shell")
    assert_eq(a.layout.block.options.shell, "none")
    local command = a.layout.block.options.command
    if Platform.windows then
      assert_eq(table.concat(command, " "), line)
    else
      assert_eq(command[1] .. " " .. command[2], "/bin/sh -c")
      assert_eq(command[3], Watch.PANE_SH, "a shell sets the terminal up for single keys first")
      assert_eq(table.concat(command, " ", 5), line, "then runs the viewer")
      has(
        Watch.PANE_SH,
        'then export CLUTCH_PANE_KEYS=1; else export CLUTCH_PANE_KEYS=0; fi; exec "$@"',
        "without stty the viewer runs without keys"
      )
    end

    -- Started: the pane, and no picker. Last Background Run opens the same view.
    UI.show_started("Plugins: Sync", { started = true, id = id, log = Job.log_path(id) })
    UI.show_job()
    assert_eq(#calls, 3)
  end)
end)

T.test("ui: without a pane the palette reports the run", function()
  local picks = {}
  local function with_pick(fn)
    with_rex(function()
      return nil, "no window"
    end, function()
      local saved = rex.ui
      rex.ui = {
        pick = function(p)
          picks[#picks + 1] = p
          return nil, "cancelled"
        end,
      }
      local ok, err = pcall(fn)
      rex.ui = saved
      if not ok then
        error(err, 0)
      end
    end)
  end

  setup("ui_fallback")
  local id = make_run({ cmd = "sync", state = "started", started_at = os.time() }, "")
  with_pick(function()
    local opened, err = UI.open_run(id)
    assert_eq(opened, false)
    assert_eq(err, "no window")
    UI.show_started("Plugins: Sync", { started = true, id = id, log = Job.log_path(id) })
    assert_eq(#picks, 1, "falls back to the picker")
    assert_eq(picks[1].items[1].title, "Started in the background")
    -- A run that didn't start never opens a pane.
    UI.show_started("Plugins: Sync", { started = false, error = "busy", busy = "busy" })
    assert_eq(picks[2].items[1].title, "Another operation is running")
  end)

  -- `ui.pane = false` turns the pane off; custom bounds are passed on.
  setup("ui_off", { ui = { pane = false } })
  id = make_run({ cmd = "sync", state = "started", started_at = os.time() }, "")
  local called = false
  with_rex(function()
    called = true
    return {}
  end, function()
    local opened, err = UI.open_run(id)
    assert_eq(opened, false)
    assert_eq(err, "ui.pane is off")
    assert_eq(called, false)
  end)
  setup("ui_bounds", { ui = { pane = { bounds = { 0, 0, 1, 0.5 } } } })
  id = make_run({ cmd = "sync", state = "started", started_at = os.time() }, "")
  with_rex(function(args)
    assert_eq(table.concat(args.bounds, ","), "0,0,1,0.5")
    return {}
  end, function()
    assert_eq(UI.open_run(id), true)
  end)
end)

T.test("watch: opened in place of an operation that didn't start, it says so first", function()
  local opts = setup("blocked")
  local id = make_run(
    { cmd = "update", state = "finished", ok = true, started_at = 990, finished_at = 993 },
    "  updated    a 1 -> 2 fix\n"
  )
  Fs.write_file(Job.exit_path(id), "0\n")
  local note = "Sync didn't start: this was running. Start it again once it is done."

  -- In the pane: under the title, in yellow, above the run's output.
  local e = env()
  assert_eq(Watch.main({ id = id, pane = true, blocked = "sync" }, e), 0)
  has(e.text(), "\27[33m" .. note .. "\27[0m\n")
  local text = plain(e.text())
  local at = assert(text:find(note, 1, true), text)
  assert_true(assert(text:find("Plugins: Update", 1, true)) < at, "the running operation's title comes first")
  assert_true(at < assert(text:find("updated    a", 1, true)), "then the note, then the output")

  -- Run by hand: the same words, as they are.
  e = env()
  assert_eq(Watch.main({ id = id, blocked = "sync" }, e), 0)
  assert_eq(e.text():sub(1, #note + 1), note .. "\n")
  lacks(e.text(), "\27", "no escape sequences")

  -- Nothing is said for a name that isn't a command's, or when there is no run to show.
  e = env()
  assert_eq(Watch.main({ id = id, blocked = "nonsense" }, e), 0)
  lacks(e.text(), "didn't start")
  e = env()
  assert_eq(Watch.main({ id = "1-1-1", blocked = "sync" }, e), 1)
  lacks(e.text(), "didn't start")

  -- The script passes on a command's name and nothing else.
  local function put() end
  e = env()
  local args = { cmd = "watch", job = id, job_state = opts.state_dir, blocked = "self-update" }
  assert_eq(Script.main(args, { print = put, watch = e }), 0)
  has(e.text(), "Update clutch.rex didn't start: ")
  e = env()
  args = { cmd = "watch", job = id, job_state = opts.state_dir, blocked = "\27[31mSync" }
  assert_eq(Script.main(args, { print = put, watch = e }), 0)
  lacks(e.text(), "didn't start")
  lacks(e.text(), "\27")
end)

--- Another process: a separate copy of the lock module, with its own helper.
local function other_process()
  local saved = package.loaded["clutch.manage.oplock"]
  package.loaded["clutch.manage.oplock"] = nil
  local copy = require("clutch.manage.oplock")
  package.loaded["clutch.manage.oplock"] = saved
  return copy
end

--- The status of a run of `cmd` that is working (or in `state`).
local function status(cmd, state)
  return { cmd = cmd, state = state or "running", started_at = os.time() }
end

--- Another process running background run `id`: it claims the lock when it takes it and takes
--- the claim back when it lets go, as the script does.
local function process_of(id)
  local p = other_process()
  p.on_acquire = function(identity)
    Job.note_lock(id, identity)
  end
  p.on_release = function(identity)
    Job.clear_lock(identity)
  end
  return p
end

--- Whom a Sync started now is told to be in its way; the lock must be held.
---@return string?
local function blocker()
  local res = Job.start("sync")
  assert_eq(res.started, false)
  assert_true(res.busy ~= nil, "busy")
  return res.blocker
end

--- The holder's line in the lock file, which must be held by another process.
---@return string
local function held_line()
  local held, _, line = Oplock.held()
  assert_eq(held, true)
  return assert(line, "the lock file names its holder")
end

--- The file claiming the hold `line`.
---@return string
local function claim_of(line)
  return assert(Job.lock_path(line), "not a holder's line: " .. tostring(line))
end

T.test("job: a start refused as busy names the run that holds the lock, and no other", function()
  setup("holder")
  local install = make_run(status("install"), "")
  local A, B = process_of(install), other_process()
  local saved = { alive = Job.alive, remove = os.remove, open = io.open }
  local ok, err = pcall(function()
    -- An Install in another process takes the lock and claims that hold.
    assert_true(A.acquire(), "the Install takes the lock")
    assert_eq(blocker(), install)
    local line = held_line()
    local claim = claim_of(line)
    assert_eq(Fs.read_file(claim), install .. "\n", "the claim to this hold names the run")
    local lock_file = assert(Fs.read_file(Oplock.path()))

    -- A Check for Updates started by hand is the latest run now. It works without the lock,
    -- so it is in nobody's way.
    local check = make_run(status("check"), "")
    assert_eq(Job.last().id, check)
    assert_eq(blocker(), install)
    -- So is an Update started by hand, published before it asks for the lock it won't get.
    local update = make_run(status("update"), "")
    assert_eq(Job.last().id, update)
    assert_eq(blocker(), install)

    -- Unix checks the holder PID. Windows checks it in the viewer, never in the server.
    Fs.write_file(Job.pid_path(install), "4242\n")
    local alive = false
    ---@diagnostic disable-next-line: duplicate-set-field -- whether the process exists is the test's to say
    Job.alive = function(pid)
      assert_true(not Platform.windows, "server probed the worker")
      assert_eq(tonumber(pid), 4242)
      return alive
    end
    assert_eq(blocker(), Platform.windows and install or nil)
    alive = true
    assert_eq(blocker(), install, "a process that may be alive is")

    -- A run that isn't working any more isn't in the way, whatever is claimed for it: started
    -- and not reported in, reloading, finished, or gone with an exit status.
    for _, state in ipairs({ "started", "reloading", "finished" }) do
      Job.write_run(install, status("install", state))
      assert_eq(blocker(), nil, state)
    end
    Job.write_run(install, status("install"))
    assert_eq(blocker(), install)
    Fs.write_file(Job.exit_path(install), "1\n")
    assert_eq(blocker(), nil, "exited")
    os.remove(Job.exit_path(install))

    -- A claim that names nothing, something that isn't a run, or a run there isn't: nobody.
    for _, content in ipairs({ "", "../x\n", "1-2-3\n" }) do
      Fs.write_file(claim, content)
      assert_eq(blocker(), nil, content)
    end
    Fs.write_file(claim, install .. "\n")
    assert_eq(blocker(), install)
    -- Only a holder's line names a claim: the file's name is made from it.
    for _, bad in ipairs({ "", "../x", "1-2-3", "1-2-3 4/../x", "1-2-3 4\n", " 1-2-3 4", ("1"):rep(120) .. "-2-3 4" }) do
      assert_eq(Job.lock_path(bad), nil, bad)
      assert_eq(Job.lock_holder(bad), nil, bad)
      assert_eq(Job.note_lock(install, bad), false, bad)
    end
    assert_eq(Job.lock_path(nil), nil)
    assert_eq(Job.note_lock("../x", line), false, "nor is a claim made for something that isn't a run")

    -- The Install lets the lock go the ordinary way, and takes its claim back first. Its
    -- status still says running while it writes its result.
    A.release()
    assert_true(not Fs.exists(claim), "the claim is gone before the lock is free")
    assert_eq(Job.run(install).state, "running")

    -- The next holder is no background run (an operation called from Lua): nobody is named.
    assert_true(B.acquire())
    assert_eq(blocker(), nil)
    assert_true(held_line() ~= line, "a hold has a line of its own")
    if not Platform.windows then
      -- A holder has the lock a moment before the lock file has its line: until then the file
      -- still has the Install's. Put that line back in place (the file is never replaced; on
      -- Windows only the holder can write it) and ask in that moment.
      local f = assert(io.open(Oplock.path(), "w"))
      f:write(lock_file)
      f:close()
      assert_eq(held_line(), line, "the lock file has the Install's line again")
      assert_eq(blocker(), nil, "a run that released the lock is not its holder")
    end
    B.release()

    -- A claim that can't be removed is emptied. One that can't be emptied either stays, and
    -- `clear_lock` says so.
    Fs.write_file(claim, install .. "\n")
    rawset(os, "remove", function()
      return nil, "Permission denied"
    end)
    assert_eq(Job.clear_lock(line), true)
    assert_eq(Fs.read_file(claim), "")
    -- Also when it can't be read: only a claim that isn't there needs nothing done.
    Fs.write_file(claim, install .. "\n")
    rawset(io, "open", function(path, mode)
      if path == claim and mode ~= "w" then
        return nil, path .. ": permission denied", 13
      end
      return saved.open(path, mode)
    end)
    assert_eq(Job.clear_lock(line), true)
    rawset(io, "open", saved.open)
    assert_eq(Fs.read_file(claim), "", "a claim that can't be read is emptied all the same")
    Fs.write_file(claim, install .. "\n")
    rawset(io, "open", function(path, mode)
      if mode == "w" then
        return nil, "Permission denied"
      end
      return saved.open(path, mode)
    end)
    assert_eq(Job.clear_lock(line), false)
    rawset(os, "remove", saved.remove)
    rawset(io, "open", saved.open)
    assert_eq(Fs.read_file(claim), install .. "\n")
    assert_eq(Job.clear_lock(line), true)
    assert_true(not Fs.exists(claim))
    assert_eq(Job.clear_lock(line), true, "nothing to take back")
  end)
  Job.alive = saved.alive
  rawset(os, "remove", saved.remove)
  rawset(io, "open", saved.open)
  A.on_acquire, A.on_release = nil, nil
  A.release()
  B.release()
  assert_true(ok, err)
end)

T.test("job: pruning removes only claims known to be dead", function()
  setup("claims")
  local working = make_run(status("install"), "")
  local saved = { rename = Fs.rename, read = Fs.read_file, keep = Job.KEEP_RUNS }
  local ok, err = pcall(function()
    local live = "10-20-30 40"
    assert_true(Job.note_lock(working, live))

    -- A pruning (every start runs one) while another run publishes its claim: the claim is
    -- written beside its name and renamed into place, and the pruning comes in between.
    local late = make_run(status("update"), "")
    local pruned = 0
    ---@diagnostic disable-next-line: duplicate-set-field -- the moment between the write and the rename is the test's
    Fs.rename = function(from, to, guard)
      if to == claim_of("11-21-31 41") then
        pruned = pruned + 1
        assert_true(Fs.exists(from), "the claim is written, under another name")
        Job.prune_runs()
        assert_true(Fs.exists(from), "a pruning leaves a claim that is being published alone")
      end
      return saved.rename(from, to, guard)
    end
    assert_eq(Job.note_lock(late, "11-21-31 41"), true, "the claim is published")
    Fs.rename = saved.rename
    assert_eq(pruned, 1)
    assert_eq(Fs.read_file(claim_of("11-21-31 41")), late .. "\n")

    -- What isn't a claim by its name is never touched, whatever it holds.
    local done = make_run(status("update", "finished"), "")
    local strays = {
      Util.join(Job.claims_dir(), "12-22-32-42.tmp.1797000000.123456"),
      Util.join(Job.claims_dir(), "12-22-32"),
      Util.join(Job.claims_dir(), "notes"),
    }
    for _, stray in ipairs(strays) do
      Fs.write_file(stray, done .. "\n")
    end
    Fs.mkdir_p(Util.join(Job.claims_dir(), "13-23-33-43"))

    -- The finished run's claim, read at a bad moment: a claim that can't be read stays, and so
    -- does one whose run's status can't be.
    assert_true(Job.note_lock(done, "14-24-34 44"))
    for _, unreadable in ipairs({ claim_of("14-24-34 44"), Job.run_path(done) }) do
      ---@diagnostic disable-next-line: duplicate-set-field -- which read fails is the test's to say
      Fs.read_file = function(path)
        if path == unreadable then
          return nil, "Input/output error"
        end
        return saved.read(path)
      end
      Job.prune_runs()
      Fs.read_file = saved.read
      assert_eq(Fs.read_file(claim_of("14-24-34 44")), done .. "\n", unreadable)
    end

    -- Claims that say nothing certain stay: of a run that hasn't reported in, of a run there is
    -- no record of, and one that names no run.
    local unconfirmed = make_run(status("sync", "started"), "")
    assert_true(Job.note_lock(unconfirmed, "15-25-35 45"))
    Fs.write_file(claim_of("16-26-36 46"), "1-2-3\n")
    Fs.write_file(claim_of("17-27-37 47"), "../x\n")
    -- Claims of runs that are over go: finished, reloading, gone with an exit status. So does
    -- one its holder could only empty.
    local reloading = make_run(status("sync", "reloading"), "")
    local exited = make_run(status("build"), "")
    Fs.write_file(Job.exit_path(exited), "137\n")
    assert_true(Job.note_lock(reloading, "18-28-38 48"))
    assert_true(Job.note_lock(exited, "19-29-39 49"))
    Fs.write_file(claim_of("20-30-40 50"), "")

    Job.prune_runs()
    for _, line in ipairs({ live, "11-21-31 41", "15-25-35 45", "16-26-36 46", "17-27-37 47" }) do
      assert_true(Fs.exists(claim_of(line)), "stays: " .. line)
    end
    for _, line in ipairs({ "14-24-34 44", "18-28-38 48", "19-29-39 49", "20-30-40 50" }) do
      assert_true(not Fs.exists(claim_of(line)), "goes: " .. line)
    end
    for _, stray in ipairs(strays) do
      assert_eq(Fs.read_file(stray), done .. "\n", stray)
    end
    assert_true(Fs.is_dir(Util.join(Job.claims_dir(), "13-23-33-43")))
    assert_eq(Fs.read_file(claim_of(live)), working .. "\n")

    -- A run that is removed takes its claim along: here a finished one, as the oldest beyond
    -- the number kept.
    assert_true(Job.note_lock(done, "21-31-41 51"))
    Fs.write_file(Job.run_path(done), "{ not json")
    Job.prune_runs()
    assert_true(Fs.exists(claim_of("21-31-41 51")), "its status can't be read: nothing is known")
    Job.write_run(done, status("update", "finished"))
    Job.KEEP_RUNS = 0
    Job.prune_runs(working)
    Job.KEEP_RUNS = saved.keep
    assert_true(not Fs.exists(Job.run_dir(done)), "the run is removed")
    assert_true(not Fs.exists(claim_of("21-31-41 51")), "and its claim with it")
    assert_true(Fs.exists(claim_of(live)), "the working run's claim is still there")
  end)
  Fs.rename, Fs.read_file, Job.KEEP_RUNS = saved.rename, saved.read, saved.keep
  assert_true(ok, err)
end)

T.test("job: pruning keeps a run it can't read or can't remove, and its claim", function()
  setup("claims_kept")
  --- A run reserved `age` seconds ago that says it is running; not the latest run.
  local function old_run(age)
    local id = ("%d-%d-1"):format(os.time() - age, math.random(100000, 999999))
    Fs.mkdir_p(Job.run_dir(id))
    Fs.write_file(Job.log_path(id), "clutch.rex install\n")
    Job.write_run(id, { cmd = "install", state = "running", started_at = os.time() - age, log = Job.log_path(id) })
    return id
  end
  local saved = { read_all = Fs.read_all, read_file = Fs.read_file, rm_rf = Fs.rm_rf, alive = Job.alive }
  local ok, err = pcall(function()
    -- An Install that has held the lock for 80 seconds, and a newer Check that is the latest run.
    local install = old_run(Job.CONFIRM_SECONDS + 20)
    assert_true(Job.note_lock(install, "10-20-30 40"))
    make_run(status("check"), "")
    -- One pruning in which the Install's status is there and can't be read.
    local failed = 0
    for _, name in ipairs({ "read_all", "read_file" }) do
      Fs[name] = function(path)
        if path == Job.run_path(install) then
          failed = failed + 1
          return nil, "Input/output error", false
        end
        return saved[name](path)
      end
    end
    Job.prune_runs()
    Fs.read_all, Fs.read_file = saved.read_all, saved.read_file
    assert_true(failed > 0, "the pruning looked at the status")
    assert_eq(Job.run(install).state, "running", "the status is kept")
    assert_eq(Fs.read_file(Job.log_path(install)), "clutch.rex install\n", "and the log")
    assert_eq(Fs.read_file(claim_of("10-20-30 40")), install .. "\n", "and the claim")

    -- A run abandoned a day ago, its process gone, is removed with its claim. When the removal
    -- fails the run is still there, and so is its claim.
    local dead = old_run(Job.ABANDON_SECONDS + 10)
    Fs.write_file(Job.pid_path(dead), "4242\n")
    assert_true(Job.note_lock(dead, "11-21-31 41"))
    ---@diagnostic disable-next-line: duplicate-set-field -- whether the process exists is the test's to say
    Job.alive = function(pid)
      return tonumber(pid) ~= 4242
    end
    local refused = 0
    ---@diagnostic disable-next-line: duplicate-set-field -- a removal that fails
    Fs.rm_rf = function(path)
      assert_eq(path, Job.run_dir(dead))
      refused = refused + 1
      return false, "Permission denied"
    end
    Job.prune_runs()
    Fs.rm_rf = saved.rm_rf
    assert_eq(refused, 1)
    assert_eq(Job.run(dead).state, "running")
    assert_eq(Fs.read_file(claim_of("11-21-31 41")), dead .. "\n", "a run that wasn't removed keeps its claim")
    Job.prune_runs()
    assert_true(not Fs.exists(Job.run_dir(dead)), "the run is removed")
    assert_true(not Fs.exists(claim_of("11-21-31 41")), "and its claim with it")
    assert_eq(Fs.read_file(claim_of("10-20-30 40")), install .. "\n")
    assert_eq(Job.run(install).state, "running")
  end)
  Fs.read_all, Fs.read_file, Fs.rm_rf, Job.alive = saved.read_all, saved.read_file, saved.rm_rf, saved.alive
  assert_true(ok, err)
end)

T.test("job: a run that lost the lock can't unseat the run that holds it now", function()
  setup("lost")
  local install = make_run(status("install"), "")
  local update = make_run(status("update"), "")
  local A, B = process_of(install), process_of(update)
  local ok, err = pcall(function()
    assert_true(A.acquire(), "the Install takes the lock")
    assert_eq(blocker(), install)
    local lost = held_line()

    -- The Install's helper exits: it has lost the lock and hasn't noticed. An Update
    -- takes the lock and claims its own hold.
    kill_holder(Oplock.path())
    assert_true(B.acquire(), "the Update takes the lock")
    assert_eq(blocker(), update)
    local now = held_line()
    assert_true(now ~= lost)
    assert_eq(Fs.read_file(claim_of(lost)), install .. "\n", "the Install still claims the hold it lost")

    -- The Install claims its hold once more, late: that is a file of its own.
    assert_true(Job.note_lock(install, lost))
    assert_eq(blocker(), update)

    -- The Install ends and cleans up after itself: its claim goes, the Update's stays.
    A.release()
    assert_true(not Fs.exists(claim_of(lost)), "a run without the lock claims nothing")
    assert_eq(Fs.read_file(claim_of(now)), update .. "\n")
    assert_eq(blocker(), update, "the holder is still the one named")

    B.release()
    assert_true(not Fs.exists(claim_of(now)))
  end)
  for _, p in ipairs({ A, B }) do
    p.on_acquire, p.on_release = nil, nil
    p.release()
  end
  assert_true(ok, err)
end)

T.test("ui: a start refused as busy opens the pane of the run that holds the lock", function()
  setup("ui_busy")
  local calls, picks = {}, {}
  local message = "Another clutch.rex operation is running (lock /x/.oplock)"
  local function busy(holder)
    return { started = false, cmd = "sync", busy = message, error = message, blocker = holder }
  end
  with_rex(function(args)
    calls[#calls + 1] = table.concat(args.layout.block.options.command, " ")
    return { layer_id = "layer:1" }
  end, function()
    local saved = rex.ui
    rex.ui = {
      pick = function(p)
        picks[#picks + 1] = p
        return nil, "cancelled"
      end,
    }
    local ok, err = pcall(function()
      -- The lock names no background run (the latest one is running all the same): the
      -- picker says that something is running, and no run is shown on a guess.
      local latest = make_run({ cmd = "check", state = "running", started_at = os.time() }, "")
      UI.show_started("Plugins: Sync", busy(nil))
      assert_eq(#calls, 0)
      assert_eq(picks[1].items[1].title, "Another operation is running")
      assert_eq(picks[1].items[1].subtitle, message)

      local install = make_run({ cmd = "install", state = "running", started_at = os.time() }, "")
      make_run({ cmd = "check", state = "running", started_at = os.time() }, "")

      -- With panes disabled the picker answers even if the lock names a run.
      local pane = Config.options.ui.pane
      Config.options.ui.pane = false
      UI.show_started("Plugins: Sync", busy(install))
      Config.options.ui.pane = pane
      assert_eq(#calls, 0)
      assert_eq(picks[2].items[1].title, "Another operation is running")
      assert_eq(picks[2].items[1].subtitle, message)

      -- It names one: that run's pane, told which operation didn't start.
      UI.show_started("Plugins: Sync", busy(install))
      assert_eq(#calls, 1)
      assert_eq(#picks, 2, "no picker")
      has(calls[1], " cmd=watch ")
      has(calls[1], " blocked=sync ")
      has(calls[1], " job=" .. install .. " ")
      has(calls[1], " pane=true")
      lacks(calls[1], latest)

      -- A start that failed for another reason never shows a run, and neither does a session
      -- on another Rex server.
      UI.show_started("Plugins: Sync", { started = false, cmd = "sync", error = "no CLI", blocker = install })
      assert_eq(picks[3].items[1].title, "Could not start")
      UI.show_started("Plugins: Sync", busy(install), { origin = "palette", server = "windows" })
      assert_eq(picks[4].items[1].title, "Another operation is running")
      assert_eq(#calls, 1)
    end)
    rex.ui = saved
    if not ok then
      error(err, 0)
    end
  end)
end)

T.finish()
