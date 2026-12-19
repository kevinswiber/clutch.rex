-- Tests for which runs ask the Rex server its API revision when a new clutch.rex declares a
-- requirement (`Me.asks_server`, docs/decisions.md 44). Only an installation's own
-- bin/clutch.lua sets the flag, right before it calls `Script.main`: a direct `Script.main` run
-- asks nothing, and neither does an update in the same Lua state after it.
--
--   tests/run.sh rex tests/self_update_requires_ask_spec.lua
--   luajit tests/self_update_requires_ask_spec.lua
--   lua5.4 tests/self_update_requires_ask_spec.lua
--
-- `Me.server_api_revision` is the real one here. Under `rex do`, the last test runs an
-- installation's bin/clutch.lua with `rex do` against the runner's scratch Rex server. Holding
-- back updates and restores is in tests/self_update_requires_spec.lua, reading `requires.json`
-- in tests/self_update_requires_read_spec.lua.

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fixture = require("helpers.me_fixture")
local Fs = require("clutch.core.fs")
local Lock = require("clutch.manage.lock")
local Me = require("clutch.manage.me")
local Process = require("clutch.core.process")
local Script = require("clutch.script")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")

local passed, failed = 0, 0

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

math.randomseed(os.time() + math.floor((os.clock() * 1000000) % 1000000))
local tmp_root = require("helpers.tmp").root("self_update_requires_ask")
Fs.mkdir_p(tmp_root)
local fx = Fixture.new(tmp_root)
local real_me = Config.me

--- `requires.json` text.
---@param revision integer
---@param version? string
---@return string
local function requires(revision, version)
  if version then
    return ('{ "rex": { "api_revision": %d, "version": "%s" } }\n'):format(revision, version)
  end
  return ('{ "rex": { "api_revision": %d } }\n'):format(revision)
end

--- Commit `requires.json` with `text` in the upstream at `work`. Returns the new commit.
---@param work string
---@param text string
---@return string
local function commit_requires(work, text)
  assert(Fs.write_file(Util.join(work, "requires.json"), text))
  TestGit.run(work, { "add", "--", "requires.json" })
  TestGit.run(work, { "commit", "-q", "-m", "requires.json" })
  return TestGit.run(work, { "rev-parse", "HEAD" })
end

--- Staging and swap directories left in the plugin root.
local function leftovers(root)
  local out = {}
  for _, e in ipairs(Fs.list_dir(root)) do
    if e.name:sub(1, 9) == ".staging-" or e.name:sub(1, 5) == ".old-" then
      out[#out + 1] = e.name
    end
  end
  return out
end

--- A config file for `Script.main` and bin/clutch.lua that sets clutch.rex up from `url`.
---@param opts table
---@param url string
---@return string path
local function write_config(opts, url)
  local cfg = Util.join(opts.config_dir, "init.lua")
  assert(Fs.write_file(cfg, ("require('clutch').setup({ { %q } }, %s)\n"):format(url, Util.inspect(opts))))
  return cfg
end

io.stderr:write("Running clutch.rex Rex requirement asking tests in " .. _VERSION .. "...\n")

test("a direct Script.main run asks the server nothing, and neither does an update after it", function()
  local up = fx.upstream("clutch.rex")
  local opts = fx.options(Util.join(tmp_root, "direct"))
  local me_dir = fx.clone(up.url, Util.join(opts.root, "clutch.rex"))
  Config.me = me_dir
  clutch.setup({ { up.url } }, opts)
  assert(Lock.update())
  local head, lock = fx.head(me_dir), assert(Fs.read_file(opts.lockfile))
  commit_requires(up.work, requires(57, "1.1"))
  local cfg = write_config(opts, up.url)

  -- Under `rex do` this file's own `rex.call` reaches the scratch server: count what asks it.
  local calls = 0
  local real_call = type(rex) == "table" and rex.call or nil
  if real_call then
    rex.call = function(method, ...)
      if method == "server.version" then
        calls = calls + 1
      end
      return real_call(method, ...)
    end
  end
  local why = real_call and "only a clutch.rex run under rex do asks it, and this is not one"
    or "this is not running in Rex"
  local held = "needs Rex 1.1 or later (API revision 57), and this Rex server could not be asked for its API revision: "
    .. why
  local console = Process.has_console
  local out = {}
  local function put(s)
    out[#out + 1] = s
  end
  local ok, err = pcall(function()
    assert_eq(Me.asks_server, false, "nothing in this file's Lua state set it")
    -- A usage return, then a real command.
    assert_eq(Script.main({}, { print = put }), 2)
    assert_eq(Me.asks_server, false, "a usage return leaves it unset")
    out = {}
    local code = Script.main({ cmd = "self-update", config = cfg }, {
      print = put,
      reload = function()
        error("nothing changed, so nothing reloads")
      end,
    })
    local text = table.concat(out, "\n")
    assert_eq(code, 1, text)
    assert_true(text:find("FAILED     clutch.rex: " .. held, 1, true), text)
    assert_eq(Me.asks_server, false, "a real command leaves it unset")
    assert_eq(fx.head(me_dir), head, "the live checkout stays where it was")

    -- The same Lua state goes on: an update through the API can't ask either.
    local res = clutch.update()
    assert_eq(#res.failed, 1, Util.inspect(res))
    assert_eq(res.failed[1].name, "clutch.rex")
    assert_eq(res.failed[1].error, held)
    assert_eq(#res.updated, 0, Util.inspect(res))
    assert_eq(Me.asks_server, false)
    assert_eq(fx.head(me_dir), head, "the live checkout stays where it was")
    assert_eq(Fs.read_file(opts.lockfile), lock, "the lockfile still records the installed commit")
    assert_eq(#leftovers(opts.root), 0, Util.inspect(leftovers(opts.root)))
  end)
  if real_call then
    rex.call = real_call
  end
  Process.has_console = console
  assert_true(ok, tostring(err))
  assert_eq(calls, 0, "nothing asked the server")
end)

--- Copy the files under `from` to `to`, which may not exist yet.
---@param from string
---@param to string
local function copy_tree(from, to)
  Fs.mkdir_p(to)
  for _, e in ipairs(Fs.list_dir(from)) do
    if e.type == "directory" then
      copy_tree(e.path, Util.join(to, e.name))
    else
      assert(Fs.write_file(Util.join(to, e.name), assert(Fs.read_file(e.path))))
    end
  end
end

test("rex do bin/clutch.lua asks the scratch server, whose own API revision decides", function()
  local server = os.getenv("REX_SERVER")
  if type(rex) ~= "table" or rex.args == nil or not server or server == "" then
    io.stderr:write("        (skipped: needs rex do against the runner's scratch server)\n")
    return
  end
  local cli = os.getenv("CLUTCH_TEST_REX")
  if not cli or cli == "" then
    cli = Process.find_rex_cli()
  end
  assert_true(cli ~= nil, "no rex CLI to run bin/clutch.lua with (set CLUTCH_TEST_REX)")
  ---@cast cli string
  local answer = rex.call("server.version", {})
  local revision = type(answer) == "table" and answer.api_revision or nil
  assert_true(type(revision) == "number", "server.version gave " .. Util.inspect(answer))
  ---@cast revision integer

  -- An upstream with this checkout's lua/ and bin/clutch.lua, so that the installation's own
  -- bin/clutch.lua runs: `Config.me` is its checkout, in the plugin root, and nothing in this
  -- file's Lua state sets the flag for it.
  local work = Util.join(tmp_root, "real-upstream", "clutch.rex")
  copy_tree(Util.join(root_dir, "lua"), Util.join(work, "lua"))
  Fs.mkdir_p(Util.join(work, "bin"))
  local bin = assert(Fs.read_file(Util.join(root_dir, "bin", "clutch.lua")))
  assert(Fs.write_file(Util.join(work, "bin", "clutch.lua"), bin))
  TestGit.run(work, { "init", "-q", "-b", "main" })
  TestGit.run(work, { "add", "-A" })
  TestGit.run(work, { "commit", "-q", "-m", "clutch.rex" })
  local url = "file://" .. work
  local opts = fx.options(Util.join(tmp_root, "real"))
  local me_dir = fx.clone(url, Util.join(opts.root, "clutch.rex"))
  local cfg = write_config(opts, url)

  --- Run the installation's bin/clutch.lua with `rex do` against the scratch server.
  local function self_update()
    local argv = { cli, "--autostart=false", "do", Util.join(me_dir, "bin", "clutch.lua") }
    Util.list_extend(argv, { "cmd=self-update", "config=" .. cfg, "reload=false" })
    local res, err = Process.exec(argv, { timeout = 120, env = { REX_SERVER = server } })
    assert_true(res ~= nil, tostring(err))
    ---@cast res -?
    return res.code, res.stdout .. res.stderr
  end

  local same = commit_requires(work, requires(revision))
  local code, text = self_update()
  assert_eq(code, 0, text)
  assert_true(text:find("updated    clutch.rex", 1, true), text)
  assert_eq(fx.head(me_dir), same, "a requirement equal to the server's revision is met")

  commit_requires(work, requires(revision + 1))
  code, text = self_update()
  assert_eq(code, 1, text)
  local held = ("needs a Rex with API revision %d or later; this server has API revision %d. Upgrade Rex, then update again."):format(
    revision + 1,
    revision
  )
  assert_true(text:find("FAILED     clutch.rex: " .. held, 1, true), text)
  assert_eq(fx.head(me_dir), same, "the live checkout stays where it was")
  assert_eq(#leftovers(opts.root), 0, Util.inspect(leftovers(opts.root)))
  assert_eq(Me.asks_server, false, "the run's flag stayed in its own process")
end)

Config.me = real_me
Fs.rm_rf(tmp_root)

io.stderr:write(string.format("\nResults: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  error("clutch.rex Rex requirement asking test suite failed (" .. tostring(failed) .. " failure(s))", 0)
end
