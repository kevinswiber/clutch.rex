-- A scratch Rex server of a test's own.
--
-- The scratch server `tests/run.sh rex` starts has a fixed, empty config. A test that needs a
-- server with a config of its own (its own actions, a config that breaks, a real `rex do`)
-- starts one here: socket, state, HOME, and XDG dirs under a directory the test names, and an
-- environment with nothing of the caller's but PATH. Its clients get the same environment, with
-- REX_SERVER naming it, so neither the server nor a client can reach the Rex server you work in.
--
-- On Windows a server listens on a named pipe of its own, and it and its clients get the caller's
-- environment with these settings on top: `tests/run-windows.py` has already isolated it.
--
-- Only under a standalone interpreter, when a `rex` binary is found:
--
--   local Server = require("helpers.server")
--   local rex_bin, why = Server.find_rex()
--   if not rex_bin then
--     io.stderr:write("  SKIP  scratch server: " .. why .. "\n")
--   else
--     T.test("...", function()
--       Server.with({ rex = rex_bin, base = base, config = config }, function(server)
--         local res = server.exec({ "do", script, "cmd=install" }, 120)
--         local result, text = server.action("my_action", { timeout = 20 })
--       end)
--     end)
--   end
--
-- A test of what Rex itself does passes `{ inside = true }` to `find_rex` and also runs inside
-- Rex: CI has the preview of Rex, and Windows, only there.

local Fs = require("clutch.core.fs")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")

local M = {}

local function getenv(name)
  local v = os.getenv(name)
  return (v ~= nil and v ~= "") and v or nil
end

local function which(name)
  if name:find("/", 1, true) then
    return Fs.is_file(name) and name or nil
  end
  local res = Process.exec({ "/bin/sh", "-c", 'command -v "$0"', name }, { timeout = 5 })
  local p = res and res.ok and Util.trim(res.stdout) or ""
  return p ~= "" and p or nil
end

--- The `rex` binary to start a scratch server with: `$CLUTCH_TEST_REX`, else `rex` on PATH.
--- Nil and the reason inside Rex (the code under test runs in the scratch server's GopherLua
--- whatever runs the test, so the standalone runs cover it), with CLUTCH_TEST_NO_SERVER=1, or
--- when there is no binary. With `inside`, inside Rex too.
---@param opts? {inside?: boolean}
---@return string? rex_bin
---@return string? why
function M.find_rex(opts)
  if type(rex) == "table" and not (opts and opts.inside) then
    return nil, "runs only under a standalone interpreter"
  end
  local bin = nil
  if getenv("CLUTCH_TEST_NO_SERVER") ~= "1" then
    bin = getenv("CLUTCH_TEST_REX") or (Platform.windows and Process.find_rex_cli() or which("rex"))
  end
  if not bin then
    return nil, "no `rex` binary (or CLUTCH_TEST_NO_SERVER=1)"
  end
  return bin, nil
end

--- Wait between two looks at something another process does.
---@param seconds number
function M.pause(seconds)
  if type(rex) == "table" then
    rex.sleep(seconds)
  else
    Process.exec({ "sleep", tostring(seconds) }, { timeout = seconds + 5 })
  end
end

---@class TestServerOptions
---@field rex string the `rex` binary (see `M.find_rex`)
---@field base string the directory for the socket, state, HOME, and XDG dirs; keep it short, a Unix socket path must fit in about 100 bytes
---@field config string the server's config file
---@field env? string[] more `NAME=value` settings for the server and its clients
---@field server_env? string[] more `NAME=value` settings for the server alone; one may replace REX_SERVER
---@field cwd? string the server's working directory, which a relative path in its config is looked up in; the caller's when nil

---@class TestServer
---@field address string the server's listener, `unix://<base>/rex.sock` or a named pipe
---@field cmd fun(args: string[]): string[] argv that runs `rex --autostart=false <args>` as a client of the server; on Windows without the environment `exec` gives it
---@field exec fun(args: string[], timeout: number): ClutchProcessResult?, string? run `cmd(args)`, for at most `timeout` seconds
---@field action fun(name: string, opts?: {timeout?: number, fields?: string}): any, string run a config file action as a client does; see `M.start`
---@field stop fun() ask the server to stop; inside Rex, also wait until it has

--- Start a scratch server and wait until it answers. Raises when it doesn't come up.
---
--- `server.action(name, opts)` calls `client.action` with `--timeout opts.timeout` (seconds,
--- default 20) and returns what the action returned (nil when the call failed) and everything
--- the CLI printed. `opts.fields` is JSON appended inside the request, starting with a comma,
--- such as `,"server":"windows","servers":[{"name":"windows","id":"w1"}]`.
---@param opts TestServerOptions
---@return TestServer
function M.start(opts)
  local base = opts.base
  local address = "unix://" .. Util.join(base, "rex.sock")
  if Platform.windows then
    address = "npipe:////./pipe/" .. base:match("[^/\\]+$")
  end
  Fs.mkdir_p(Util.join(base, "home"))
  local env = {
    "PATH=" .. (os.getenv("PATH") or "/usr/bin:/bin"),
    "HOME=" .. Util.join(base, "home"),
    "XDG_CONFIG_HOME=" .. Util.join(base, "xdg", "config"),
    "XDG_DATA_HOME=" .. Util.join(base, "xdg", "data"),
    "XDG_STATE_HOME=" .. Util.join(base, "xdg", "state"),
    "GIT_CONFIG_NOSYSTEM=1",
    "GIT_CONFIG_GLOBAL=/dev/null",
    "REX_SERVER=" .. address,
  }
  for _, setting in ipairs(opts.env or {}) do
    env[#env + 1] = setting
  end

  --- `rex <args>` with `env`, then `extra` settings: `env -i` sets them, and on Windows, which
  --- has no `env`, the second value does.
  ---@return string[] argv
  ---@return table<string, string|false>? set
  local function argv_for(extra, args)
    local argv, set = {}, nil
    if Platform.windows then
      set = { REX_SESSION = false, REX_BLOCK = false, REX_CLIENT = false, REX_CONFIG = false }
    else
      argv = { "/usr/bin/env", "-i" }
    end
    for _, settings in ipairs({ env, extra }) do
      for _, setting in ipairs(settings) do
        if set then
          local name, value = setting:match("^([^=]+)=(.*)$")
          set[name] = value
        else
          argv[#argv + 1] = setting
        end
      end
    end
    argv[#argv + 1] = opts.rex
    for _, a in ipairs(args) do
      argv[#argv + 1] = a
    end
    return argv, set
  end

  local function cmd(args)
    local with_flag = { "--autostart=false" }
    for _, a in ipairs(args) do
      with_flag[#with_flag + 1] = a
    end
    return argv_for({}, with_flag)
  end
  local function exec(args, timeout)
    local argv, set = cmd(args)
    return Process.exec(argv, { timeout = timeout, env = set })
  end
  local function action(name, o)
    o = o or {}
    local timeout = o.timeout or 20
    local request = ('{"action":"%s"%s}'):format(name, o.fields or "")
    local res = exec({ "--timeout", tostring(timeout) .. "s", "api", "call", "client.action", request }, timeout + 10)
    local text = res and (res.stdout .. res.stderr) or ""
    local decoded = res and res.ok and Util.json_decode(res.stdout) or nil
    return type(decoded) == "table" and decoded.result or nil, text
  end
  ---@type ClutchProcessHandle?
  local handle
  local function stop()
    exec({ "api", "call", "server.stop" }, 10)
    -- Windows can't remove the files of a server that is still running. Outside Rex the handle
    -- knows nothing of the server, and neither call does anything.
    if handle and not handle:wait(15) then
      handle:kill()
    end
  end
  ---@type TestServer
  local server = { address = address, cmd = cmd, exec = exec, action = action, stop = stop }

  local run, run_env = argv_for(opts.server_env or {}, {
    "server",
    "run",
    "--listen",
    address,
    "--state-dir",
    Util.join(base, "rexstate"),
    "--restore=false",
    "--config",
    opts.config,
  })
  local err
  handle, err = Process.start(run, { detach = true, cwd = opts.cwd, env = run_env })
  if not handle then
    error("could not start the scratch server: " .. tostring(err), 0)
  end
  for _ = 1, 100 do
    local r = exec({ "api", "call", "server.status" }, 5)
    if r and r.ok then
      return server
    end
    M.pause(0.05)
  end
  -- It may still be starting: don't leave it behind.
  stop()
  local said = handle:wait(1)
  error("scratch server did not come up" .. (said and ": " .. said.stderr or ""), 0)
end

--- Start a scratch server, run `fn(server)`, and stop the server whether or not `fn` raised.
--- Re-raises what `fn` raised.
---@param opts TestServerOptions
---@param fn fun(server: TestServer)
function M.with(opts, fn)
  local server = M.start(opts)
  local ok, err = pcall(fn, server)
  server.stop()
  if not ok then
    error(err, 0)
  end
end

return M
