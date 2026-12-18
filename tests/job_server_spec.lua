-- Which Rex server a background run is given (`Job.start`'s `--server`). An action's API calls
-- go to the server that owns its session, so when the session is on another server
-- (`ctx.server` is set) `server.status` describes that server, not the one running the action:
-- the run must not be given its address, and must not wait for the call.
--
--   tests/run.sh rex tests/job_server_spec.lua
--   luajit tests/job_server_spec.lua
--   lua5.4 tests/job_server_spec.lua
--
-- Under a standalone interpreter, when a `rex` binary is found, it also runs the real
-- `clutch_sync` action on a scratch Rex server (temp socket, state, HOME, and XDG dirs), once
-- for a session on that server and once as a client does for a session on another server. Set
-- CLUTCH_TEST_NO_SERVER=1 to skip that, or CLUTCH_TEST_REX to pick the binary.

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Job = require("clutch.manage.job")
local TestGit = require("helpers.git")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local Server = require("helpers.server")
local T = require("helpers.build").new("job_server")

io.stderr:write("Running clutch.rex background run server tests in " .. _VERSION .. "...\n")

local assert_eq, assert_true = T.assert_eq, T.assert_true

local function getenv(name)
  local v = os.getenv(name)
  return (v ~= nil and v ~= "") and v or nil
end

-- Child processes run elsewhere, so make root_dir absolute.
root_dir = require("helpers.host").root(root_dir)

--- What another server answers `server.status` with: an address that only means something on
--- its own machine.
local REMOTE = "npipe:////./pipe/rex-S-1-5-21-1004336348-1177238915-682003330-512"
--- This server's primary listener, listed after another one.
local HERE = "unix:///clutch-test/here.sock"

--- Run `fn` with `fields` laid over the `rex` global, which is created when this isn't Rex.
local function with_rex(fields, fn)
  local had = type(rex) == "table"
  if not had then
    ---@diagnostic disable-next-line: missing-fields -- a bare stand-in; only `fields` are used
    _G.rex = {}
  end
  local saved = {}
  for k, v in pairs(fields) do
    saved[k] = rex[k]
    rex[k] = v
  end
  local ok, err = pcall(fn)
  for k in pairs(fields) do
    rex[k] = saved[k]
  end
  if not had then
    _G.rex = nil
  end
  if not ok then
    error(err, 0)
  end
end

--- Run `fn(started, asked)` with background starts faked (`started` collects each argv) and
--- with a `rex.call` that answers `server.status` as `answer` does (`asked` collects the calls).
local function with_server(answer, fn)
  local started, asked = {}, {}
  local saved_backend, saved_find = Process._backend, Process.find_rex_cli
  Process._backend = {
    start = function(argv, opts)
      started[#started + 1] = require("helpers.host").launch(argv, opts)
      return { pid = 1 }, nil
    end,
  }
  Process.find_rex_cli = function()
    return "/fake/rex"
  end
  local ok, err = pcall(with_rex, {
    call = function(method)
      asked[#asked + 1] = method
      return answer(method)
    end,
  }, function()
    fn(started, asked)
  end)
  Process._backend, Process.find_rex_cli = saved_backend, saved_find
  if not ok then
    error(err, 0)
  end
end

local function status_of(endpoints)
  return function(method)
    assert_eq(method, "server.status")
    return { listeners = endpoints }
  end
end

local function here_status()
  return status_of({ { endpoint = "tcp://127.0.0.1:7000" }, { endpoint = HERE, primary = true } })
end

local function remote_status()
  return status_of({ { endpoint = REMOTE, primary = true } })
end

--- The value after `--server` in a launch's argv, or nil.
local function server_arg(argv)
  for i, a in ipairs(argv) do
    if a == "--server" then
      return argv[i + 1]
    end
  end
  return nil
end

local function setup(name, extra)
  clutch.setup({}, T.options(Util.join(T.tmp, name), extra))
end

T.test("a run started from a session on this server is given this server's address", function()
  setup("here")
  with_server(here_status(), function(started, asked)
    local res = Job.start("sync", nil, { ctx = { origin = "palette", session_id = "session:1" } })
    assert_true(res.started, Util.inspect(res))
    assert_eq(#asked, 1, "asked the server once")
    assert_eq(server_arg(started[1]), HERE, "the primary listener: " .. table.concat(started[1], " "))
  end)
end)

T.test("a run started from a session on another server is not given that server's address", function()
  setup("remote")
  with_server(remote_status(), function(started, asked)
    local res = Job.start("sync", nil, { ctx = { origin = "palette", server = "windows" } })
    assert_true(res.started, Util.inspect(res))
    assert_eq(#asked, 0, "server.status would be answered by the other server, and can block")
    -- The config-load fallback: $REX_SERVER when this process has one, else the CLI's default.
    assert_eq(server_arg(started[1]), getenv("REX_SERVER"), table.concat(started[1], " "))
  end)
end)

T.test("a run the config load starts never asks a server", function()
  setup("load")
  with_server(remote_status(), function(started, asked)
    local res = Job.start("sync", nil, { at_load = true })
    assert_true(res.started, Util.inspect(res))
    -- What the config load starts (`install.missing`).
    assert_true(Job.build_needed({ "some.rex" }).started, "a background build starts")
    assert_eq(#started, 2)
    assert_eq(#asked, 0, "rex.call reaches no server while the config loads")
    for _, argv in ipairs(started) do
      assert_eq(server_arg(argv), getenv("REX_SERVER"), table.concat(argv, " "))
    end
  end)
end)

T.test("a run started without a context still asks the server", function()
  setup("default")
  with_server(here_status(), function(started, asked)
    local res = Job.start("sync")
    assert_true(res.started, Util.inspect(res))
    assert_eq(#asked, 1, "never the fallback without being told the server can't be asked")
    assert_eq(server_arg(started[1]), HERE, table.concat(started[1], " "))
  end)
end)

---------------------------------------------------------------------------
-- Every action that starts a background run passes its own context.
---------------------------------------------------------------------------

--- Register clutch.rex's actions with a stand-in `rex.action`, then run `fn(actions, calls)`
--- with `Job.start` recording its arguments in `calls` and `rex.ui.pick` answering from
--- `picks`: each entry is an id, or a function that chooses from the items it is given. Once
--- `picks` runs out, every picker is cancelled.
local function with_actions(name, picks, fn)
  local actions, calls = {}, {}
  local saved_start = Job.start
  ---@diagnostic disable-next-line: duplicate-set-field -- replaces Job.start on purpose
  Job.start = function(cmd, args, opts)
    calls[#calls + 1] = { cmd = cmd, args = args, opts = opts }
    return { started = true, cmd = cmd, log = "/fake/output.log", id = "1-1-1" }
  end
  local ok, err = pcall(with_rex, {
    action = function(spec)
      actions[spec.name] = spec
    end,
    ui = {
      pick = function(o)
        local choice = table.remove(picks, 1)
        if type(choice) == "function" then
          choice = choice(o.items)
        end
        if choice == nil then
          return nil, "cancelled"
        end
        return choice
      end,
    },
  }, function()
    setup(name, { actions = { enabled = true } })
    fn(actions, calls)
  end)
  Job.start = saved_start
  if not ok then
    error(err, 0)
  end
end

--- Picks the first plugin a status picker lists (clutch.rex itself, with an empty spec).
local function first_plugin(items)
  for _, item in ipairs(items) do
    if item.id:sub(1, 7) == "plugin:" then
      return item.id
    end
  end
  error("the status picker lists no plugin", 0)
end

T.test("each background action passes its context to Job.start", function()
  with_actions("actions", {}, function(actions, calls)
    local long = {
      clutch_install = "install",
      clutch_update = "update",
      clutch_self_update = "self-update",
      clutch_sync = "sync",
      clutch_clean = "clean",
      clutch_restore = "restore",
      clutch_check = "check",
      clutch_revision = "revision",
      clutch_build = "build",
    }
    for name, cmd in pairs(long) do
      local ctx = { origin = "api", server = "windows" }
      local before = #calls
      assert_true(actions[name], name .. " is registered")
      actions[name].run(ctx, {})
      assert_eq(#calls, before + 1, name .. " starts one background run")
      assert_eq(calls[#calls].cmd, cmd)
      assert_true(calls[#calls].opts and calls[#calls].opts.ctx == ctx, name .. " passes its context")
    end
  end)
end)

T.test("clutch_check opts into a preview only with the boolean flag and keeps build arguments private", function()
  with_actions("preview", {}, function(actions, calls)
    local ctx = { origin = "api", server = "windows" }
    local action = actions.clutch_check
    assert_eq(action.args.preview, "boolean?")
    assert_eq(action.args.show_build, nil)
    action.run(ctx, { plugin = "one", preview = true, show_build = true })
    assert_eq(#calls, 1)
    assert_eq(calls[1].cmd, "check")
    assert_eq(calls[1].args.plugin, "one")
    assert_eq(calls[1].args.preview, true)
    assert_eq(calls[1].args.show_build, nil)
    assert_eq(calls[1].opts.ctx, ctx)
    local ok = pcall(actions.clutch_update.run, ctx, { plugin = "one", preview = true })
    assert_true(not ok)
    assert_eq(#calls, 1, "a misplaced preview must not start an update")
    for _, flag in ipairs({ false, "true" }) do
      action.run(ctx, { plugin = "one", preview = flag })
      assert_eq(calls[#calls].args.preview, nil)
    end
  end)
end)

T.test("the pickers pass the context of the action that opened them", function()
  local ctx = { origin = "palette", server = "windows" }
  with_actions("review", { "local", "review:null" }, function(actions, calls)
    local manage = require("clutch.manage")
    local original = manage.status
    manage.status = function()
      return { plugins = { { name = "null", installed = true, revision = true, needs_approval = true } } }
    end
    local ok, err = pcall(actions.clutch_revision.run, ctx)
    manage.status = original
    assert_true(ok, err)
    assert_eq(#calls, 1)
    assert_eq(calls[1].args.plugin, "null")
    assert_eq(calls[1].args.target, "current")
    assert_eq(calls[1].opts.ctx, ctx)
  end)
  -- Plugins: Manage… > Sync.
  with_actions("home", { "local", "sync" }, function(actions, calls)
    actions.clutch.run(ctx)
    assert_eq(#calls, 1, "Sync starts a background run")
    assert_eq(calls[1].cmd, "sync")
    assert_true(calls[1].opts and calls[1].opts.ctx == ctx, "the hub passes the context")
  end)
  -- Plugins: Manage… > Manage a Plugin… > a plugin > Update.
  with_actions("home_detail", { "local", "plugin", first_plugin, "update" }, function(actions, calls)
    actions.clutch.run(ctx)
    assert_eq(#calls, 1, "Update starts a background run")
    assert_eq(calls[1].cmd, "update")
    assert_true(calls[1].args and calls[1].args.plugin, "for the plugin that was picked")
    assert_true(calls[1].opts and calls[1].opts.ctx == ctx, "the plugin's page passes the context")
  end)
  -- Plugins: Status > clutch.rex > Update clutch.rex. Status is a picker here: the session is on
  -- another server, so no pane opens.
  with_actions("status", { "local", first_plugin, "self-update" }, function(actions, calls)
    actions.clutch_status.run(ctx)
    assert_eq(#calls, 1, "Update clutch.rex starts a background run")
    assert_eq(calls[1].cmd, "self-update")
    assert_true(calls[1].opts and calls[1].opts.ctx == ctx, "the plugin's page passes the context")
  end)
end)

---------------------------------------------------------------------------
-- The real `clutch_sync` action on a scratch server (standalone interpreters only).
---------------------------------------------------------------------------

local rex_bin, why_not = Server.find_rex()
if not rex_bin then
  io.stderr:write("  SKIP  scratch server: " .. why_not .. "\n")
else
  T.test("Preview and Update select the same literal name through a real Rex worker", function()
    local opts = T.options(Util.join(T.tmp, "names"), { actions = { enabled = true } })
    local config = Util.join(opts.config_dir, "init.lua")
    local names = { "1e3", "1000", "null", "other" }
    local spec, expected, new = {}, {}, {}
    for i, name in ipairs(names) do
      local repo = T.make_repo("repo" .. i, "sample" .. i)
      spec[i] = { name = name, url = repo.url, lazy = true }
      expected[name] = repo.head()
      TestGit.run(T.tmp, { "clone", "-q", repo.url, Util.join(opts.root, name) })
      new[name] = repo.commit("build.sh", "echo " .. name .. "\n")
    end
    local by = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;"
    assert(
      Fs.write_file(
        config,
        ("package.path=%q..package.path\nrequire('clutch').setup(%s,%s)"):format(
          by,
          Util.inspect(spec),
          Util.inspect(opts)
        )
      )
    )
    Server.with({
      rex = rex_bin,
      config = config,
      base = Util.join(T.tmp, "nameserver"),
      env = { "REX_BIN_DIR=" .. Util.dirname(rex_bin), "GIT_ALLOW_PROTOCOL=file" },
    }, function(server)
      local function run(action, name, flag)
        local res = assert(server.exec({ "do", action, "plugin=" .. name, flag, "--json" }, 20))
        assert_true(res.ok, res.stderr .. res.stdout)
        local data = assert(Util.json_decode(res.stdout))
        local job = data.result or data
        assert_true(job.started and job.id, res.stdout)
        local exit = Util.join(opts.state_dir, "jobs", "runs", job.id, "exit")
        for _ = 1, 200 do
          if Fs.fast_file_exists(exit) then
            break
          end
          Process.exec({ "sleep", "0.05" }, { timeout = 5 })
        end
        local log = assert(Fs.read_file(job.log))
        assert_eq(tonumber(Fs.read_file(exit) or ""), 0, log)
        return log
      end
      local function check_heads()
        for _, name in ipairs(names) do
          assert_eq(TestGit.run(Util.join(opts.root, name), { "rev-parse", "HEAD" }), expected[name], name)
        end
      end
      for _, choice in ipairs({ "1e3", "null" }) do
        local log = run("clutch_check", choice, "preview=true")
        assert_true(log:find(new[choice], 1, true), log)
        check_heads()
        run("clutch_update", choice, "reload=false")
        expected[choice] = new[choice]
        check_heads()
      end
    end)
  end)

  T.test("clutch_sync manages the server that loaded it, whichever server holds the session", function()
    -- A short base path: a Unix socket path must fit in about 100 bytes.
    local base = Util.join(T.tmp, "srv")
    -- What the server process has in $REX_SERVER: not its own address, so the two can be told
    -- apart. Nothing connects to it: the `rex` the action finds is the stand-in below.
    local env_server = "unix:///clutch-test/from-env.sock"
    local state = Util.join(base, "clutch-state")
    -- The `rex` CLI the action starts in the background: it prints its arguments, which land in
    -- the run's log, and exits.
    local cli = Util.join(base, "bin", "rex")
    Fs.write_file(cli, "#!/bin/sh\nprintf '%s\\n' \"$@\"\n")
    assert(Process.exec({ "chmod", "+x", cli }, { timeout = 5 }))
    local config = Util.join(base, "init.lua")
    Fs.write_file(
      config,
      table.concat({
        ("package.path = %q .. package.path"):format(root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;"),
        ("require('clutch').setup({}, { root = %q, lockfile = %q, state_dir = %q, config_dir = %q,"):format(
          Util.join(base, "data"),
          Util.join(base, "clutch-lock.json"),
          state,
          base
        ),
        "  install = { missing = false } })",
        "",
      }, "\n")
    )
    Server.with({
      rex = rex_bin,
      base = base,
      config = config,
      server_env = { "REX_SERVER=" .. env_server, "REX_BIN_DIR=" .. Util.join(base, "bin") },
    }, function(server)
      --- Run `clutch_sync` as a client does (`fields` are those for a session on another
      --- server), wait for the stand-in CLI to exit, and return the server it was given.
      local function sync(fields)
        -- Before the fix the call for a session on another server never returned: 5 seconds
        -- is far more than the action needs.
        local result, text = server.action("clutch_sync", { timeout = 5, fields = fields })
        assert_true(type(result) == "table" and result.started, "clutch_sync started a run: " .. text)
        -- Job.start's result, as the assertion just checked.
        ---@cast result {started: boolean, id: string, log: string}
        local exit_file = Util.join(state, "jobs", "runs", result.id, "exit")
        for _ = 1, 100 do
          if Fs.is_file(exit_file) then
            break
          end
          Process.exec({ "sleep", "0.05" }, { timeout = 5 })
        end
        assert_true(Fs.is_file(exit_file), "the background run's CLI exited")
        local log = Fs.read_file(result.log) or ""
        assert_true(log:find("cmd=sync", 1, true), "the CLI was started with the script's arguments: " .. log)
        return log:match("%-%-server\n([^\n]*)"), log
      end

      local given, log = sync()
      assert_eq(given, server.address, "a session on this server: its own listener, not $REX_SERVER\n" .. log)
      given, log = sync(',"server":"windows","servers":[{"name":"windows","id":"w1"}]')
      assert_eq(given, env_server, "a session on another server: $REX_SERVER, without asking\n" .. log)
    end)
  end)
end

T.finish()
