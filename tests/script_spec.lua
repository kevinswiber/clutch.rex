-- Tests for bin/clutch.lua (lua/clutch/script.lua) and background runs (lua/clutch/manage/job.lua).
--
-- clutch-test: config-load (tests/run.sh runs this file with `rex config check`; see AGENTS.md)
--
--   rex config check tests/script_spec.lua
--   luajit tests/script_spec.lua
--   lua5.4 tests/script_spec.lua
--
-- Under a standalone interpreter, when a `rex` binary is found, it also starts a scratch Rex
-- server (temp socket, state, HOME, and XDG dirs) and runs bin/clutch.lua through `rex do`
-- against it. Set CLUTCH_TEST_NO_SERVER=1 to skip that, or CLUTCH_TEST_REX to pick the binary.

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Job = require("clutch.manage.job")
local Process = require("clutch.core.process")
local Script = require("clutch.script")
local Util = require("clutch.core.util")
local TestGit = require("helpers.git")
local clutch = require("clutch")
local marks = _G --[[@as table<string, any>]] -- markers set by plugin code that tests load

local passed, failed, skipped = 0, 0, 0

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    error(
      (msg or "Assertion failed")
        .. "\n  expected: "
        .. Util.inspect(expected)
        .. "\n  actual:   "
        .. Util.inspect(actual),
      2
    )
  end
end

local function assert_true(val, msg)
  if not val then
    error(msg or "Expected truthy value", 2)
  end
end

local function test(name, fn)
  local ok, err = xpcall(fn, function(e)
    return debug.traceback(tostring(e), 2)
  end)
  if ok then
    passed = passed + 1
    io.stderr:write("  PASS  " .. name .. "\n")
  else
    failed = failed + 1
    io.stderr:write("  FAIL  " .. name .. "\n" .. tostring(err) .. "\n")
  end
end

local function skip(name, why)
  skipped = skipped + 1
  io.stderr:write("  SKIP  " .. name .. ": " .. why .. "\n")
end

local function getenv(name)
  local v = os.getenv(name)
  if v == nil or v == "" then
    return nil
  end
  return v
end

-- Child processes run elsewhere, so make root_dir absolute.
if root_dir:sub(1, 1) ~= "/" then
  local res = assert(Process.exec({ "pwd" }, { timeout = 5 }))
  root_dir = Util.trim(res.stdout) .. "/" .. root_dir:gsub("^%./?", "")
  root_dir = root_dir:gsub("/$", "")
end

math.randomseed(os.time() + math.floor((os.clock() * 1000000) % 1000000))
local tmp_root = "/tmp/clutch_rex_script_test_" .. tostring(os.time()) .. "_" .. tostring(math.random(10000, 99999))
Fs.mkdir_p(tmp_root)
TestGit.setup(tmp_root)

--- A one-commit plugin repo at `dir`.
local function make_plugin(dir, module)
  Fs.mkdir_p(Util.join(dir, "lua", module))
  Fs.write_file(
    Util.join(dir, "lua", module, "init.lua"),
    "local M = {}\nfunction M.setup(opts) _G.__" .. module .. " = opts end\nreturn M\n"
  )
  TestGit.run(dir, { "init", "-q" })
  TestGit.run(dir, { "add", "-A" })
  TestGit.run(dir, { "commit", "-q", "-m", "init" })
  return "file://" .. dir
end

--- A Rex config file that sets clutch.rex up with paths under `base`.
---@return string path, table paths
local function make_config(base, specs_lua, extra_lua)
  local paths = {
    config = Util.join(base, "config", "init.lua"),
    root = Util.join(base, "data"),
    lockfile = Util.join(base, "config", "clutch-lock.json"),
    state = Util.join(base, "state"),
  }
  Fs.write_file(
    paths.config,
    table.concat({
      extra_lua or "",
      ("require(%q).setup(%s, {"):format("clutch", specs_lua),
      ("  root = %q, lockfile = %q, state_dir = %q,"):format(paths.root, paths.lockfile, paths.state),
      "})",
      "_G.__after_setup = true",
      "",
    }, "\n")
  )
  return paths.config, paths
end

local function clear(t)
  for k in pairs(t) do
    t[k] = nil
  end
end

local function collector()
  local out = {}
  return out, function(s)
    out[#out + 1] = s
  end
end

---------------------------------------------------------------------------

io.stderr:write("Running clutch.rex script tests in " .. _VERSION .. "...\n")

test("script: usage, unknown command, missing config, config without setup", function()
  local out, put = collector()
  assert_eq(Script.main({}, { print = put }), 2, "no cmd")
  assert_true(out[1]:find("usage:", 1, true), "usage printed")
  assert_eq(Script.main({ cmd = "frobnicate" }, { print = put }), 2, "unknown cmd")

  clear(out)
  assert_eq(Script.main({ cmd = "status", config = Util.join(tmp_root, "nope.lua") }, { print = put }), 1)

  local bare = Util.join(tmp_root, "bare", "init.lua")
  Fs.write_file(bare, "_G.__bare_ran = true\n")
  clear(out)
  assert_eq(Script.main({ cmd = "status", config = bare }, { print = put }), 1)
  assert_true(marks.__bare_ran, "config ran")
  assert_true(table.concat(out, "\n"):find("never called", 1, true), "explains missing setup()")

  local broken = Util.join(tmp_root, "broken", "init.lua")
  Fs.write_file(broken, "error('boom', 0)\n")
  clear(out)
  assert_eq(Script.main({ cmd = "status", config = broken }, { print = put }), 1)
  assert_true(table.concat(out, "\n"):find("boom", 1, true), "reports config error")
end)

test("script: install from the config's spec, reload, status file, then nothing to do", function()
  local base = Util.join(tmp_root, "install")
  local url = make_plugin(Util.join(base, "src", "alpha.rex"), "alpha")
  local config, paths = make_config(
    base,
    ("{ { url = %q, name = %q, opts = { v = 1 }, build = function() _G.__alpha_built = true end } }"):format(
      url,
      "alpha.rex"
    ),
    -- Handlers and timers must not keep a script alive; the script stubs these out.
    "if type(rex) == 'table' and rex.on then rex.on('x', function() end) end"
  )
  local reloads = 0
  local function reload()
    reloads = reloads + 1
    return { reloaded = true }
  end

  _G.__after_setup = nil
  local out, put = collector()
  local code = Script.main({ cmd = "install", config = config }, { print = put, reload = reload })
  local text = table.concat(out, "\n")
  assert_eq(code, 0, "install exit status:\n" .. text)
  assert_eq(_G.__after_setup, nil, "config stops at setup()")
  assert_eq(marks.__alpha, nil, "plugins are not loaded by the script")
  assert_true(marks.__alpha_built, "build function from the spec ran")
  assert_true(text:find("installed  alpha.rex", 1, true), "summary:\n" .. text)
  assert_eq(reloads, 1, "reloads after a change")
  assert_true(Fs.is_file(Util.join(paths.root, "alpha.rex", "lua", "alpha", "init.lua")), "installed under root option")
  assert_true(Fs.is_file(paths.lockfile), "lockfile option honored")
  assert_eq(Config.config_file, config)

  local last = Job.last()
  assert(last, "status file written") -- built-in assert: LuaLS narrows `last` through it
  assert_eq(last.cmd, "install")
  assert_eq(last.state, "finished")
  assert_eq(last.ok, true)
  assert_eq(last.changed, true)

  clear(out)
  code = Script.main({ cmd = "install", config = config, json = true }, { print = put, reload = reload })
  assert_eq(code, 0)
  assert_eq(reloads, 1, "no reload when nothing changed")
  local data = Util.json_decode(out[1])
  assert_eq(data.changed, false)
  assert_eq(data.ok, true)
  assert_eq(#data.result.installed, 0)

  clear(out)
  code = Script.main({ cmd = "status", config = config }, { print = put })
  assert_eq(code, 0)
  assert_true(table.concat(out, "\n"):find("alpha.rex", 1, true))
end)

test("script: failures exit 1 and reload=false skips the reload", function()
  local base = Util.join(tmp_root, "fail")
  local good = make_plugin(Util.join(base, "src", "good.rex"), "good")
  local config = make_config(
    base,
    ("{ { url = %q, name = 'good.rex' }, { url = %q, name = 'gone.rex' } }"):format(
      good,
      "file://" .. base .. "/src/gone.rex"
    )
  )
  local reloads = 0
  local out, put = collector()
  local code = Script.main({ cmd = "install", config = config, reload = false }, {
    print = put,
    reload = function()
      reloads = reloads + 1
      return { reloaded = true }
    end,
  })
  local text = table.concat(out, "\n")
  assert_eq(code, 1, text)
  assert_eq(reloads, 0)
  assert_true(text:find("FAILED     gone.rex", 1, true), text)
  assert_true(text:find("reload=false", 1, true), text)
  -- The failed plugin is remembered so install.missing doesn't retry it on the next reload.
  assert_eq(
    Util.trim(Fs.read_file(Util.join(base, "state", "jobs", "install-missing")) or ""):match("\n(.*)$"),
    "gone.rex"
  )
end)

test("job: argv for background runs", function()
  Config.config_file = "/cfg/init.lua"
  local argv = Job.script_argv("/bin/rex", "sync", { plugin = "a", force = true, reload = false }, "unix:///s.sock")
  assert_eq(
    table.concat(argv, " "),
    table.concat({
      "/bin/rex",
      "--autostart=false",
      "--server",
      "unix:///s.sock",
      "do",
      Job.script_path(),
      "cmd=sync",
      "config=/cfg/init.lua",
      "force=true",
      "plugin=a",
      "reload=false",
    }, " ")
  )
  assert_true(Job.script_path():find("/bin/clutch.lua$"), Job.script_path())
  assert_true(Fs.is_file(Job.script_path()), "bin/clutch.lua exists at " .. Job.script_path())
end)

test("install.missing: starts one background install, never waits, guards against loops", function()
  local base = Util.join(tmp_root, "missing")
  local url_a = make_plugin(Util.join(base, "src", "a.rex"), "a")
  local url_b = make_plugin(Util.join(base, "src", "b.rex"), "b")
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
      started[#started + 1] = { argv = argv, opts = o }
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
    assert_true(line:find(Job.log_path(Job.last().id), 1, true), "output goes to the run's log: " .. line)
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

    -- Off by default.
    Fs.write_file(Util.join(opts.state_dir, "jobs", "install-missing"), "0\nold\n")
    clutch.setup(
      { { url = url_a, name = "a.rex" } },
      { root = opts.root, lockfile = opts.lockfile, state_dir = opts.state_dir }
    )
    assert_eq(#started, 2, "install.missing defaults to false")
  end)
  Process._backend, Process.find_rex_cli = saved_backend, saved_find
  if not ok then
    error(err, 0)
  end
end)

---------------------------------------------------------------------------
-- bin/clutch.lua through `rex do`, against a scratch server (standalone interpreters only:
-- starting a server doesn't fit in `rex config check`'s 5 seconds).
---------------------------------------------------------------------------

local function which(name)
  if name:find("/", 1, true) then
    return Fs.is_file(name) and name or nil
  end
  local res = Process.exec({ "/bin/sh", "-c", 'command -v "$0"', name }, { timeout = 5 })
  local p = res and res.ok and Util.trim(res.stdout) or ""
  return p ~= "" and p or nil
end

local rex_bin = type(rex) ~= "table"
    and getenv("CLUTCH_TEST_NO_SERVER") ~= "1"
    and (getenv("CLUTCH_TEST_REX") or which("rex"))
  or nil
if type(rex) == "table" then
  skip("rex do bin/clutch.lua", "runs only under a standalone interpreter")
elseif not rex_bin then
  skip("rex do bin/clutch.lua", "no `rex` binary (or CLUTCH_TEST_NO_SERVER=1)")
else
  test("rex do bin/clutch.lua against a scratch Rex server", function()
    local base = Util.join(tmp_root, "server")
    local url = make_plugin(Util.join(base, "src", "srv.rex"), "srv")
    -- The server's own config load finds clutch.rex only through package.path; without it the
    -- reload fails (and the script now says so).
    local config, paths = make_config(
      base,
      ("{ { url = %q, name = 'srv.rex', opts = {} } }"):format(url),
      ("package.path = %q .. package.path"):format(root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;")
    )
    local sock = Util.join(base, "rex.sock")
    local env = {
      "/usr/bin/env",
      "-i",
      "PATH=" .. (os.getenv("PATH") or "/usr/bin:/bin"),
      "HOME=" .. Util.join(base, "home"),
      "XDG_CONFIG_HOME=" .. Util.join(base, "xdg", "config"),
      "XDG_DATA_HOME=" .. Util.join(base, "xdg", "data"),
      "XDG_STATE_HOME=" .. Util.join(base, "xdg", "state"),
      "GIT_CONFIG_NOSYSTEM=1",
      "GIT_CONFIG_GLOBAL=/dev/null",
      "REX_SERVER=unix://" .. sock,
    }
    Fs.mkdir_p(Util.join(base, "home"))
    local function cmd(args)
      local argv = {}
      for _, a in ipairs(env) do
        argv[#argv + 1] = a
      end
      argv[#argv + 1] = rex_bin
      for _, a in ipairs(args) do
        argv[#argv + 1] = a
      end
      return argv
    end

    local server = cmd({
      "server",
      "run",
      "--listen",
      "unix://" .. sock,
      "--state-dir",
      Util.join(base, "rexstate"),
      "--restore=false",
      "--config",
      config,
    })
    assert_true(Process.start(server, { detach = true }), "start scratch server")
    local up = false
    for _ = 1, 100 do
      local r = Process.exec(cmd({ "--autostart=false", "api", "call", "server.status" }), { timeout = 5 })
      if r and r.ok then
        up = true
        break
      end
      Process.exec({ "sleep", "0.05" }, { timeout = 5 })
    end
    assert_true(up, "scratch server did not come up")

    local ok, err = pcall(function()
      local res = assert(Process.exec(
        cmd({
          "--autostart=false",
          "do",
          Util.join(root_dir, "bin", "clutch.lua"),
          "cmd=install",
          "config=" .. config,
        }),
        { timeout = 120 }
      ))
      local text = res.stdout .. res.stderr
      assert_eq(res.code, 0, text)
      assert_true(text:find("installed  srv.rex", 1, true), text)
      assert_true(text:find("Reloaded the Rex config.", 1, true), text)
      assert_true(Fs.is_dir(Util.join(paths.root, "srv.rex")), "installed")

      -- A failing command exits nonzero through rex.stop.
      res = assert(
        Process.exec(
          cmd({ "--autostart=false", "do", Util.join(root_dir, "bin", "clutch.lua"), "cmd=nope" }),
          { timeout = 60 }
        )
      )
      assert_eq(res.code, 2, res.stdout .. res.stderr)
    end)
    Process.exec(cmd({ "--autostart=false", "api", "call", "server.stop" }), { timeout = 10 })
    if not ok then
      error(err, 0)
    end
  end)
end

if failed == 0 then
  Fs.rm_rf(tmp_root)
else
  io.stderr:write("Kept fixtures for inspection: " .. tmp_root .. "\n")
end

io.stderr:write(string.format("\nResults: %d passed, %d failed, %d skipped\n", passed, failed, skipped))
if failed > 0 then
  error("clutch.rex script suite failed (" .. tostring(failed) .. " failure(s))", 0)
end
