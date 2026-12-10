-- A Rex action that Rex stops at its 30-second limit while it holds the operation lock must not
-- poison the next acquisition in the same Lua state (review 4). Rex stops the action without
-- unwinding its Lua stack, so `with_lock` never releases; the next action must take the lock
-- anew instead of re-entering the dead hold.
--
--   luajit tests/action_timeout_spec.lua
--
-- Starts a scratch Rex server (temp socket, state, HOME, and XDG dirs) whose config defines two
-- actions, runs one past the action limit, then runs the other. This takes about 35 seconds, so
-- it runs once: under LuaJIT, when a `rex` binary is found. The code under test runs in the
-- server's GopherLua whatever runs this file, so Lua 5.4 and `tests/run.sh rex` skip it (under
-- `rex do` the runner's own scratch server has a fixed config). Set CLUTCH_TEST_NO_SERVER=1 to
-- skip it, or CLUTCH_TEST_REX to pick the binary. CI runs it in the LuaJIT step.

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local T = require("helpers.build").new("action_timeout")

io.stderr:write("Running clutch.rex action timeout test in " .. _VERSION .. "...\n")

local assert_eq, assert_true = T.assert_eq, T.assert_true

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

local function which(name)
  if name:find("/", 1, true) then
    return Fs.is_file(name) and name or nil
  end
  local res = Process.exec({ "/bin/sh", "-c", 'command -v "$0"', name }, { timeout = 5 })
  local p = res and res.ok and Util.trim(res.stdout) or ""
  return p ~= "" and p or nil
end

--- The scratch server's config: clutch.rex set up under `base`, and two actions.
---   hold_long  holds the lock (through `with_lock`) for 40 seconds, past Rex's action limit.
---   try_lock   takes the lock, checks it with `ensure()`, and reports what happened.
local function write_config(base)
  local path = Util.join(base, "init.lua")
  Fs.write_file(
    path,
    table.concat({
      ("package.path = %q .. package.path"):format(root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;"),
      ("require('clutch').setup({}, { root = %q, lockfile = %q, state_dir = %q, config_dir = %q,"):format(
        Util.join(base, "data"),
        Util.join(base, "clutch-lock.json"),
        Util.join(base, "clutch-state"),
        base
      ),
      "  actions = { enabled = false }, install = { missing = false } })",
      "local Oplock = require('clutch.manage.oplock')",
      "local Process = require('clutch.core.process')",
      "rex.action({ name = 'hold_long', title = 'hold_long', run = function()",
      "  return Oplock.with_lock(function()",
      "    for _ = 1, 40 do Process.exec({ '/bin/sleep', '1' }, { timeout = 5 }) end",
      "    return 'finished'",
      "  end, function(err) return 'busy: ' .. err end)",
      "end })",
      "rex.action({ name = 'try_lock', title = 'try_lock', run = function()",
      "  local ok, res = pcall(Oplock.with_lock, function()",
      "    Oplock.ensure()",
      "    return 'acquired'",
      "  end, function(err) return 'busy: ' .. err end)",
      "  return ok and res or ('error: ' .. tostring(res))",
      "end })",
      "",
    }, "\n")
  )
  return path
end

local rex_bin = getenv("CLUTCH_TEST_NO_SERVER") ~= "1" and (getenv("CLUTCH_TEST_REX") or which("rex")) or nil
if type(rex) == "table" then
  io.stderr:write("  SKIP  action timeout: runs under LuaJIT only (see the header)\n")
elseif type(jit) ~= "table" then
  io.stderr:write("  SKIP  action timeout: runs under LuaJIT only (see the header)\n")
elseif not rex_bin then
  io.stderr:write("  SKIP  action timeout: no `rex` binary (or CLUTCH_TEST_NO_SERVER=1)\n")
else
  T.test("an action stopped at the time limit while holding the lock doesn't poison the next one", function()
    -- A short base path: a Unix socket path must fit in about 100 bytes.
    local base = T.tmp
    local sock = Util.join(base, "rex.sock")
    Fs.mkdir_p(Util.join(base, "home"))
    local config = write_config(base)
    local env = {
      "/usr/bin/env",
      "-i",
      "PATH=" .. (os.getenv("PATH") or "/usr/bin:/bin"),
      "HOME=" .. Util.join(base, "home"),
      "XDG_CONFIG_HOME=" .. Util.join(base, "xdg", "config"),
      "XDG_DATA_HOME=" .. Util.join(base, "xdg", "data"),
      "XDG_STATE_HOME=" .. Util.join(base, "xdg", "state"),
      "REX_SERVER=unix://" .. sock,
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
    local function action(name, timeout)
      local res = Process.exec(
        cmd({ "--autostart=false", "--timeout", tostring(timeout) .. "s", "api", "call", "client.action", ('{"action":"%s"}'):format(name) }),
        { timeout = timeout + 10 }
      )
      local text = res and (res.stdout .. res.stderr) or ""
      local decoded = res and res.ok and Util.json_decode(res.stdout) or nil
      return type(decoded) == "table" and decoded.result or nil, text
    end

    local server = cmd({
      "server", "run", "--listen", "unix://" .. sock, "--state-dir", Util.join(base, "rexstate"),
      "--restore=false", "--config", config,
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
      assert_eq((action("try_lock", 20)), "acquired", "the lock works before the timeout")
      local t0 = os.time()
      local result, text = action("hold_long", 60)
      assert_eq(result, nil, "Rex stops hold_long at its time limit: " .. text)
      assert_true(text:find("deadline", 1, true) or text:find("timeout", 1, true), text)
      assert_true(os.time() - t0 < 40, "it was stopped before it finished")
      -- Formerly: "lost the operation lock" until the config was reloaded.
      local r1, t1 = action("try_lock", 20)
      assert_eq(r1, "acquired", "the next action takes the lock: " .. t1)
      local r2, t2 = action("try_lock", 20)
      assert_eq(r2, "acquired", "and the one after: " .. t2)
    end)
    Process.exec(cmd({ "--autostart=false", "api", "call", "server.stop" }), { timeout = 10 })
    if not ok then
      error(err, 0)
    end
  end)
end

T.finish()
