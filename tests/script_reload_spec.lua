-- bin/clutch.lua's config reload: reading `server.config_reload` diagnostics, recording the
-- outcome in jobs/last.json, showing it in Last Background Run, and the exit status.
--
--   rex config check tests/script_reload_spec.lua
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

local Fs = require("clutch.core.fs")
local Job = require("clutch.manage.job")
local Process = require("clutch.core.process")
local Script = require("clutch.script")
local UI = require("clutch.ui")
local Util = require("clutch.core.util")
local T = require("helpers.build").new("script_reload")

io.stderr:write("Running clutch.rex script reload tests in " .. _VERSION .. "...\n")

local function getenv(name)
  local v = os.getenv(name)
  return (v ~= nil and v ~= "") and v or nil
end

-- Child processes run elsewhere, so make root_dir absolute.
if root_dir:sub(1, 1) ~= "/" then
  local res = Process.exec({ "pwd" }, { timeout = 5 })
  root_dir = Util.trim(res.stdout) .. "/" .. root_dir:gsub("^%./?", "")
  root_dir = root_dir:gsub("/$", "")
end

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
  T.assert_eq(Script.reload_outcome(nil).reloaded, true, "no response body: nothing to object to")
end)

T.test("reload reads the server.config_reload response, not just whether it answered", function()
  local had_rex = type(rex) == "table"
  local saved = had_rex and rex.call or nil
  if not had_rex then
    _G.rex = {}
  end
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

T.test("a failed reload exits 1, is recorded in last.json, and shows in Last Background Run", function()
  local repo = T.make_repo("rl", "rl")
  local base = Util.join(T.tmp, "main")
  local config = make_config(base, ("{ { url = %q, name = 'rl', opts = {} } }"):format(repo.url))
  local out = {}
  local code = Script.main({ cmd = "install", config = config }, {
    print = function(s)
      out[#out + 1] = s
    end,
    reload = function()
      return { reloaded = false, error = "init.lua:7: broken", warnings = { "init.lua:1: odd" } }
    end,
  })
  local text = table.concat(out, "\n")
  T.assert_eq(code, 1, text)
  T.assert_true(text:find("installed  rl", 1, true), text)
  T.assert_true(text:find("Could not reload the Rex config: init.lua:7: broken", 1, true), text)
  T.assert_true(text:find("warning    init.lua:1: odd", 1, true), text)

  local last = Job.last()
  T.assert_eq(last.ok, false, "the run failed")
  T.assert_eq(last.changed, true)
  T.assert_eq(last.reload, true)
  T.assert_eq(last.reloaded, false)
  T.assert_eq(last.reload_error, "init.lua:7: broken")
  local lines = UI.job_lines(last)
  local shown = {}
  for _, l in ipairs(lines) do
    shown[#shown + 1] = l.title
  end
  shown = table.concat(shown, "\n")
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
  last = Job.last()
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
      Job.write_status({ id = "other", cmd = "build", state = "started", started_at = os.time() })
      return { reloaded = false, error = "x" }
    end,
  })
  T.assert_eq(code, 1)
  T.assert_eq(Job.last().id, "other", "the newer run's status stays")
end)

---------------------------------------------------------------------------
-- Against a scratch server (standalone interpreters only: starting a server doesn't fit in
-- `rex config check`'s 5 seconds).
---------------------------------------------------------------------------

local function which(name)
  if name:find("/", 1, true) then
    return Fs.is_file(name) and name or nil
  end
  local res = Process.exec({ "/bin/sh", "-c", 'command -v "$0"', name }, { timeout = 5 })
  local p = res and res.ok and Util.trim(res.stdout) or ""
  return p ~= "" and p or nil
end

local rex_bin = type(rex) ~= "table" and getenv("CLUTCH_TEST_NO_SERVER") ~= "1" and (getenv("CLUTCH_TEST_REX") or which("rex"))
  or nil
if type(rex) == "table" then
  io.stderr:write("  SKIP  scratch server: runs only under a standalone interpreter\n")
elseif not rex_bin then
  io.stderr:write("  SKIP  scratch server: no `rex` binary (or CLUTCH_TEST_NO_SERVER=1)\n")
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
    local sock = Util.join(base, "rex.sock")
    Fs.mkdir_p(Util.join(base, "home"))
    local env = {
      "/usr/bin/env", "-i",
      "PATH=" .. (os.getenv("PATH") or "/usr/bin:/bin"),
      "HOME=" .. Util.join(base, "home"),
      "XDG_CONFIG_HOME=" .. Util.join(base, "xdg", "config"),
      "XDG_DATA_HOME=" .. Util.join(base, "xdg", "data"),
      "XDG_STATE_HOME=" .. Util.join(base, "xdg", "state"),
      "GIT_CONFIG_NOSYSTEM=1",
      "GIT_CONFIG_GLOBAL=/dev/null",
      "REX_SERVER=unix://" .. sock,
      "REX_CLUTCH_PATH=" .. root_dir,
    }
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
      "server", "run", "--listen", "unix://" .. sock, "--state-dir", Util.join(base, "rexstate"),
      "--restore=false", "--config", config,
    })
    T.assert_true(Process.start(server, { detach = true }), "start scratch server")
    local up = false
    for _ = 1, 100 do
      local r = Process.exec(cmd({ "--autostart=false", "api", "call", "server.status" }), { timeout = 5 })
      if r and r.ok then
        up = true
        break
      end
      Process.exec({ "sleep", "0.05" }, { timeout = 5 })
    end
    T.assert_true(up, "scratch server did not come up")

    local ok, err = pcall(function()
      local res = Process.exec(
        cmd({ "--autostart=false", "do", Util.join(root_dir, "bin", "clutch.lua"), "cmd=install", "config=" .. config }),
        { timeout = 120 }
      )
      local text = res.stdout .. res.stderr
      T.assert_true(text:find("installed  brk", 1, true), text)
      T.assert_true(text:find("Could not reload the Rex config:", 1, true), text)
      T.assert_true(text:find("broken after install", 1, true), text)
      T.assert_true(res.code ~= 0, "exits nonzero: " .. text)
      local last = Util.json_decode(Fs.read_file(Util.join(paths.state, "jobs", "last.json")) or "{}")
      T.assert_eq(last.ok, false, Util.inspect(last))
      T.assert_eq(last.reloaded, false, Util.inspect(last))
      T.assert_true(tostring(last.reload_error):find("broken after install", 1, true), Util.inspect(last))
    end)
    Process.exec(cmd({ "--autostart=false", "api", "call", "server.stop" }), { timeout = 10 })
    if not ok then
      error(err, 0)
    end
  end)
end

T.finish()
