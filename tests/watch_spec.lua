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
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Progress = require("clutch.manage.progress")
local Script = require("clutch.script")
local UI = require("clutch.ui")
local Util = require("clutch.core.util")
local Watch = require("clutch.watch")
local clutch = require("clutch")
local T = require("helpers.build").new("watch")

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
  has(text, "Reloaded the Rex config.\n\n✓ Done in 2s\nPress Enter to close\n")
  assert_eq(e.waits, 1, "waits for Enter before the pane closes")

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
    if n == 2 then
      Fs.write_file(Job.exit_path(id), "0\n")
    end
  end)
  assert_eq(Watch.main({ id = id, pane = true }, e), 1)
  assert_eq(e.sleeps, 2)
  assert_eq(e.waits, 1, "waits for Enter")
  has(plain(e.text()), "Press Enter to close\n")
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

  -- The second ask comes REFOCUS_LOOK looks in, not earlier.
  id = running()
  e = env(ends_at(id, Watch.REFOCUS_LOOK - 2))
  Watch.main({ id = id, pane = true }, e)
  assert_eq(e.focused, 1, "the run ended before the second ask")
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
  has(plain(raw), "\n✗ Failed in 9s\nLog: " .. Job.log_path(id) .. "\nPress Enter to close\n")
  has(raw, "\27]7501;state=error:app=clutch.rex\27\\")
  assert_eq(e.sleeps, 0, "a run that already ended is shown at once")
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

T.test("watch: a run with no output shows its summary, and no run says so", function()
  setup("none")
  local e = env()
  assert_eq(Watch.main({}, e), 0)
  assert_eq(e.text(), "No background run yet\n")
  e = env()
  assert_eq(Watch.main({ pane = true }, e), 0)
  has(plain(e.text()), "Plugins: Background Run\n\nNo background run yet\nPress Enter to close\n")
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
  if Platform.windows then
    io.stderr:write("  SKIP  (no floating pane on Windows; tests/win_spec.lua checks that)\n")
    return
  end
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
    assert_eq(command[1] .. " " .. command[2], "/bin/sh -c")
    assert_eq(command[3], Watch.PANE_SH, "a shell sets the terminal up for single keys first")
    assert_eq(table.concat(command, " ", 5), line, "then runs the viewer")
    has(Watch.PANE_SH, 'exec "$@" keys=true; else exec "$@"', "without stty the viewer runs without keys")

    -- Started: the pane, and no picker. Last Background Run opens the same view.
    UI.show_started("Plugins: Sync", { started = true, id = id, log = Job.log_path(id) })
    UI.show_job()
    assert_eq(#calls, 3)
  end)
end)

T.test("ui: without a pane the palette reports the run", function()
  if Platform.windows then
    io.stderr:write("  SKIP  (no floating pane on Windows; tests/win_spec.lua checks that)\n")
    return
  end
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

T.finish()
