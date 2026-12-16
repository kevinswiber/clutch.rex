-- install.missing at config load. The source URLs must never be cloned.
-- clutch-test: config-load

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Job = require("clutch.manage.job")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("install_missing")
local assert_eq, assert_true = T.assert_eq, T.assert_true

T.test("install.missing: starts one background install, never waits, guards against loops", function()
  local base = Util.join(T.tmp, "missing")
  local url_a = "file://" .. Util.join(base, "src", "a.rex")
  local url_b = "file://" .. Util.join(base, "src", "b.rex")
  local opts = {
    root = Util.join(base, "data"),
    lockfile = Util.join(base, "lock.json"),
    state_dir = Util.join(base, "state"),
    install = { missing = true },
  }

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
  local ok, err = pcall(function()
    clutch.setup({ { url = url_a, name = "a.rex" } }, opts)
    assert_eq(#started, 1, "first load starts a background install")
    local s = started[1]
    assert_eq(s.opts.detach, true, "detached")
    local line = table.concat(s.argv, " ")
    assert_true(line:find("/fake/rex --autostart=false", 1, true), line)
    assert_true(line:find("cmd=install", 1, true) and line:find("reload=true", 1, true), line)
    local log = Job.log_path(Job.last().id)
    assert_eq(s.opts.env.CLUTCH_JOB_LOG, log)
    if require("clutch.core.native").has("run") and require("clutch.core.platform").windows then
      -- The native helper takes the log from CLUTCH_JOB_LOG alone.
      assert_eq(s.opts.env.CLUTCH_LOG, nil)
    elseif require("clutch.core.platform").windows then
      assert_eq(s.opts.env.CLUTCH_LOG, require("clutch.core.win").operand(log))
    else
      assert_true(line:find(log, 1, true), "output goes to the run's log: " .. line)
    end
    assert_eq(s.opts.env.REX_CLUTCH_NO_INSTALL, "1")
    assert_true(not Fs.is_dir(Util.join(opts.root, "a.rex")), "setup did not clone")
    assert_eq(Job.last().state, "started")

    clutch.setup({ { url = url_a, name = "a.rex" } }, opts)
    assert_eq(#started, 1, "same missing set right after: no second launch (reload loop guard)")

    clutch.setup({ { url = url_a, name = "a.rex" }, { url = url_b, name = "b.rex" } }, opts)
    assert_eq(#started, 2, "a different missing set launches again")

    -- An operation in progress (lock held) also suppresses the launch.
    -- Another process holds it: a separate copy of the lock module, with its own helper.
    local saved_oplock = package.loaded["clutch.manage.oplock"]
    package.loaded["clutch.manage.oplock"] = nil
    local other = require("clutch.manage.oplock")
    package.loaded["clutch.manage.oplock"] = saved_oplock
    assert_true(other.acquire(), "another process takes the lock")
    Fs.write_file(Util.join(opts.state_dir, "jobs", "install-missing"), "0\nold\n")
    clutch.setup({ { url = url_a, name = "a.rex" } }, opts)
    assert_eq(#started, 2, "lock held: no launch")
    local res = Job.start("sync")
    assert_eq(res.started, false)
    assert_true(res.busy, "busy reported")
    other.release()

    -- So does a lock file that can't be read. The load after it tries again: the guard file
    -- wasn't written.
    local restore = require("helpers.oplock").unreadable(other.path())
    local loaded, why = pcall(clutch.setup, { { url = url_a, name = "a.rex" } }, opts)
    restore()
    assert_true(loaded, why)
    assert_eq(#started, 2, "lock unknown: no launch")
    clutch.setup({ { url = url_a, name = "a.rex" } }, opts)
    assert_eq(#started, 3, "readable again: it launches")

    -- Off by default.
    Fs.write_file(Util.join(opts.state_dir, "jobs", "install-missing"), "0\nold\n")
    clutch.setup(
      { { url = url_a, name = "a.rex" } },
      { root = opts.root, lockfile = opts.lockfile, state_dir = opts.state_dir }
    )
    assert_eq(#started, 3, "install.missing defaults to false")
  end)
  Process._backend, Process.find_rex_cli = saved_backend, saved_find
  if not ok then
    error(err, 0)
  end
end)

T.finish()
