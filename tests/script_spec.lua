-- Tests for bin/clutch.lua (lua/clutch/script.lua) and background runs (lua/clutch/manage/job.lua).
--
--   tests/run.sh rex tests/script_spec.lua
--   luajit tests/script_spec.lua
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
local Script = require("clutch.script")
local Util = require("clutch.core.util")
local Server = require("helpers.server")
local TestGit = require("helpers.git")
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

-- Child processes run elsewhere, so make root_dir absolute.
root_dir = require("helpers.host").root(root_dir)

math.randomseed(os.time() + math.floor((os.clock() * 1000000) % 1000000))
local tmp_root = require("helpers.tmp").root("script")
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

test("script: a config can use the timer it starts, which never fires", function()
  local config = make_config(
    Util.join(tmp_root, "timers"),
    "{}",
    table.concat({
      "_G.__timers = {}",
      "for _, name in ipairs({ 'after', 'every' }) do",
      "  local timer = rex[name](0.01, function() _G.__timer_fired = true end)",
      "  local before = timer:active()",
      "  timer:cancel()",
      "  _G.__timers[name] = { before = before, after = timer:active() }",
      "  rex[name](0.01, function() _G.__timer_fired = true end)",
      "end",
      -- As in a config load, where it returns nothing.
      "_G.__timers.on = select('#', rex.on('session.created', function() end))",
    }, "\n")
  )
  local real = rawget(_G, "rex")
  if real == nil then
    -- Outside Rex there are no timers to stand in for: any call of these is a failure.
    local function refuse()
      error("the config reached the real function", 0)
    end
    rawset(_G, "rex", { on = refuse, after = refuse, every = refuse })
  end
  local used = rawget(_G, "rex")
  local after, every, on = used.after, used.every, used.on
  local ok, err = Script.load_config(config)
  local restored = used.after == after and used.every == every and used.on == on
  if real ~= nil then
    rex.sleep(0.1) -- a real timer would fire now
  end
  rawset(_G, "rex", real)

  assert_true(ok, err)
  for _, name in ipairs({ "after", "every" }) do
    assert_eq(marks.__timers[name].before, true, name .. ": active until it is canceled")
    assert_eq(marks.__timers[name].after, false, name .. ": not active after cancel()")
  end
  assert_eq(marks.__timers.on, 0, "rex.on returns nothing")
  assert_eq(marks.__timer_fired, nil, "no callback of the config runs")
  assert_true(restored, "the real functions are back")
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

test("an invalid filter fails in JSON without recording an install attempt", function()
  local base = Util.join(tmp_root, "selection")
  local config, paths = make_config(base, "{ { name = 'one', url = 'file:///unused' } }")
  local out, put = collector()
  local code = Script.main({ cmd = "sync", plugin = "One,typo", config = config, json = true }, { print = put })
  assert_eq(code, 1)
  local response = assert(Util.json_decode(out[1]))
  assert_eq(response.ok, false)
  assert_eq(response.changed, false)
  assert_eq(response.result.invalid_selection, true)
  assert_eq(response.result.install.failed[1].name, "typo")
  assert_true(not Fs.present(Util.join(paths.state, "jobs", "install-missing")))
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
  local argv = Job.script_argv("/bin/rex", "sync", { force = true, reload = false }, "unix:///s.sock")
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
      "reload=false",
    }, " ")
  )
  assert_true(Job.script_path():find("/bin/clutch.lua$"), Job.script_path())
  assert_true(Fs.is_file(Job.script_path()), "bin/clutch.lua exists at " .. Job.script_path())
end)

test("named management runs preserve the literal selection, flags and job across rex do", function()
  Config.config_file = "/cfg/init.lua"
  for _, cmd in ipairs({ "install", "update", "sync", "build", "restore", "check", "verify" }) do
    local argv = Job.script_argv("/bin/rex", cmd, {
      plugin = "null",
      force = true,
      reload = false,
      job = "1-2-3",
      job_state = "/state",
    }, "unix:///s.sock")
    assert_eq(
      table.concat(argv, " ", 1, #argv - 1),
      "/bin/rex --autostart=false --server unix:///s.sock do " .. Job.script_path() .. " --args"
    )
    local args = assert(Util.json_decode(argv[#argv]))
    assert_eq(args.cmd, cmd)
    assert_eq(args.plugin, "null")
    assert_eq(args.config, Config.config_file)
    assert_eq(args.force, true)
    assert_eq(args.reload, false)
    assert_eq(args.job, "1-2-3")
    assert_eq(args.job_state, "/state")
  end
  local argv = Job.script_argv("/bin/rex", "update", { plugin = { "1e3", "false" } })
  assert_eq(assert(Util.json_decode(argv[#argv])).plugin, "1e3,false")
end)

test("a direct script refuses ambiguous selections before loading the config", function()
  for _, name in ipairs({ 1000, false, "", " , " }) do
    local out, put = collector()
    local code = Script.main({ cmd = "update", plugin = name }, { print = put })
    assert_eq(code, 2)
    assert_true(table.concat(out):find("--args", 1, true))
  end
end)

---------------------------------------------------------------------------
-- bin/clutch.lua through `rex do`, against a scratch server (standalone interpreters only:
-- starting a server doesn't fit in `rex config check`'s 5 seconds).
---------------------------------------------------------------------------

local rex_bin, why_not = Server.find_rex()
if not rex_bin then
  skip("rex do bin/clutch.lua", why_not)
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
    Server.with({ rex = rex_bin, base = base, config = config }, function(server)
      local res =
        assert(server.exec({ "do", Util.join(root_dir, "bin", "clutch.lua"), "cmd=install", "config=" .. config }, 120))
      local text = res.stdout .. res.stderr
      assert_eq(res.code, 0, text)
      assert_true(text:find("installed  srv.rex", 1, true), text)
      assert_true(text:find("Reloaded the Rex config.", 1, true), text)
      assert_true(Fs.is_dir(Util.join(paths.root, "srv.rex")), "installed")

      -- A failing command exits nonzero through rex.stop.
      res = assert(server.exec({ "do", Util.join(root_dir, "bin", "clutch.lua"), "cmd=nope" }, 60))
      assert_eq(res.code, 2, res.stdout .. res.stderr)
    end)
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
