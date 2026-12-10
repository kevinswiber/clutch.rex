-- bin/clutch.lua's config reload outcome across runs: an older run never overwrites a newer run's
-- status, a reload in flight shows as pending, and old run records are pruned. Split from
-- tests/script_reload_spec.lua to keep each file well under Rex's config-load limit.
--
--   tests/run.sh rex tests/script_reload_race_spec.lua
--   luajit tests/script_reload_race_spec.lua
--   lua5.4 tests/script_reload_race_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Job = require("clutch.manage.job")
local Script = require("clutch.script")
local UI = require("clutch.ui")
local Util = require("clutch.core.util")
local T = require("helpers.build").new("script_reload_race")

io.stderr:write("Running clutch.rex script reload tests in " .. _VERSION .. "...\n")

local Reload = require("helpers.reload").new(root_dir)
local make_config, with_fake_start, titles = Reload.make_config, Reload.with_fake_start, Reload.titles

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
  T.assert_true(newer and newer.started, "the newer run started: " .. Util.inspect(newer))
  T.assert_eq(#started, 1)
  local line = table.concat(started[1].argv, " ")
  T.assert_true(newer.id and line:find(" job=" .. newer.id, 1, true), "the run is told its id: " .. line)
  local last = Job.last()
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
      during = Job.last()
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
  local last = Job.last()
  T.assert_eq(last.state, "finished")
  T.assert_eq(last.reloaded, true)
  T.assert_eq(UI.job_lines(last)[#UI.job_lines(last)].title, "Reloaded the Rex config")
end)

T.test("old run records are pruned, and the latest is kept", function()
  local dir = Util.join(T.tmp, "prune_state")
  local Config = require("clutch.core.config")
  local saved = Config.options.state_dir
  Config.options.state_dir = dir
  local ok, err = pcall(function()
    with_fake_start(function()
      for _ = 1, Job.KEEP_RUNS + 5 do
        T.assert_true(Job.start("check").started)
      end
    end)
    T.assert_eq(#Fs.list_dir(Job.runs_dir()), Job.KEEP_RUNS, "only the newest runs are kept")
    T.assert_eq(Job.last().cmd, "check", "the latest run is still there")
  end)
  Config.options.state_dir = saved
  if not ok then
    error(err, 0)
  end
end)

T.finish()
