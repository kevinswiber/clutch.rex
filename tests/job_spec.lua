-- Background runs (`clutch.manage.job`): each run reserves its own directory for its status and
-- log, and a run that exits before it reports in is recorded as such.
--
--   tests/run.sh rex tests/job_spec.lua
--   luajit tests/job_spec.lua
--   lua5.4 tests/job_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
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

--- A launch that really runs the detached shell command, synchronously, with `rex` replaced by
--- `cli` (e.g. a program that exits at once, as `rex do` does when the server is gone).
local function run_launcher(argv)
  local res = Process.exec(argv, { timeout = 10 })
  if not res then
    return nil, "launcher failed"
  end
  return { pid = 1 }, nil
end

T.test("a run whose `rex do` exits before the script reports in is recorded as failed", function()
  setup("early_exit")
  local res
  with_start(run_launcher, "/usr/bin/false", function()
    res = Job.start("sync")
  end)
  assert_true(res.started, Util.inspect(res))
  local last = Job.last()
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
  local id = Job.reserve()
  Job.write_run(id, { cmd = "update", state = "running", started_at = os.time() })
  Job.publish(id)
  Fs.write_file(Job.exit_path(id), "137\n")
  local last = Job.last()
  assert_true(last.exited, Util.inspect(last))
  assert_true(UI.job_subtitle(last):find("without finishing", 1, true), UI.job_subtitle(last))
  Job.write_run(id, { cmd = "update", state = "finished", ok = true, started_at = os.time(), finished_at = os.time() })
  last = Job.last()
  assert_eq(last.exited, nil, "the exit record doesn't change a finished run")
  assert_eq(last.ok, true)
end)

T.test("a run that never reported in or exited shows as unconfirmed after a while", function()
  setup("unconfirmed")
  local UI = require("clutch.ui")
  local id = Job.reserve()
  Job.write_run(id, { cmd = "sync", state = "started", started_at = os.time() })
  Job.publish(id)
  assert_true(not Job.last().unconfirmed, "not right away")
  Job.write_run(id, { cmd = "sync", state = "started", started_at = os.time() - Job.CONFIRM_SECONDS - 5 })
  local last = Job.last()
  assert_true(last.unconfirmed, Util.inspect(last))
  assert_true(UI.job_subtitle(last):find("not confirmed", 1, true), UI.job_subtitle(last))
end)

T.test("a run recorded by an earlier version is still read", function()
  setup("legacy")
  Fs.mkdir_p(Job.runs_dir())
  Fs.write_file(Util.join(Job.runs_dir(), "100-1.json"), Util.json_encode({ id = "100-1", cmd = "sync", state = "finished", ok = true }))
  Job.publish("100-1")
  assert_eq(Job.last().cmd, "sync")
end)

T.finish()
