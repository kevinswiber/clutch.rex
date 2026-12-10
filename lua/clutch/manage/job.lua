-- Background runs of `bin/clutch.lua`.
--
-- Rex stops a config load after 5 seconds and an action after 30, and kills the commands they
-- started. Git operations can take longer, so long operations run in a separate
-- `rex do <clutch.rex>/bin/clutch.lua cmd=...` process started with `detach = true`. That
-- process has no time limit; it writes its output to a log file and a small status file under
-- the state directory, and reloads the Rex config when it changed something.
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Oplock = require("clutch.manage.oplock")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")

---@class ClutchManageJob
local M = {}

--- Commands `bin/clutch.lua` accepts.
M.COMMANDS = {
  sync = true,
  install = true,
  update = true,
  clean = true,
  restore = true,
  build = true,
  check = true,
  status = true,
  verify = true,
  health = true,
  ["self-update"] = true,
}

--- How long the same set of missing plugins is not installed again on config load.
M.MISSING_RETRY_SECONDS = 600

---@return string
function M.script_path()
  return Util.join(Config.me, "bin", "clutch.lua")
end

---@return string
function M.dir()
  return Util.join(Config.options.state_dir, "jobs")
end

---@param cmd string
---@return string
function M.log_path(cmd)
  return Util.join(M.dir(), cmd .. ".log")
end

---@return string
function M.status_path()
  return Util.join(M.dir(), "last.json")
end

--- The status file of the most recent background run, if any.
---@return table?
function M.last()
  local content = Fs.read_file(M.status_path())
  if not content or content == "" then
    return nil
  end
  local ok, data = pcall(Util.json_decode, content)
  if ok and type(data) == "table" then
    return data
  end
  return nil
end

--- The end of a background run's log (at most `max` bytes, default 64 KiB).
---@param path string
---@param max? integer
---@return string?
function M.read_log(path, max)
  local content = Fs.read_file(path)
  if not content then
    return nil
  end
  max = max or 65536
  if #content > max then
    content = content:sub(-max)
  end
  return content
end

---@param data table
function M.write_status(data)
  Fs.write_file(M.status_path(), Util.json_encode(data) .. "\n")
end

--- Rewrite the status file with `data`, but only while it still belongs to the run `id`: a
--- run started since (e.g. by the config reload) owns it now.
---@param id string
---@param data table
---@return boolean written
function M.update_status(id, data)
  local last = M.last()
  if not last or last.id ~= id then
    return false
  end
  M.write_status(data)
  return true
end

--- The address of the Rex server running this Lua, so the background run talks to it and not
--- to some other server. Only asks the server inside an action: at config load `rex.call` fails.
---@param at_load? boolean
---@return string?
local function server_address(at_load)
  if not at_load and type(rex) == "table" and type(rex.call) == "function" then
    local ok, st = pcall(rex.call, "server.status")
    if ok and type(st) == "table" and type(st.listeners) == "table" then
      local first
      for _, l in ipairs(st.listeners) do
        if type(l) == "table" and type(l.endpoint) == "string" then
          if l.primary then
            return l.endpoint
          end
          first = first or l.endpoint
        end
      end
      if first then
        return first
      end
    end
  end
  local env = os.getenv("REX_SERVER")
  if env and env ~= "" then
    return env
  end
  return nil
end

---@param v any
---@return string?
local function arg_value(v)
  if v == nil then
    return nil
  end
  if type(v) == "table" then
    v = table.concat(v, ",")
  end
  return tostring(v)
end

--- argv for running `bin/clutch.lua` with `cmd` and `args` through the rex CLI.
---@param cli string
---@param cmd string
---@param args? table<string, any>
---@param server? string
---@return string[]
function M.script_argv(cli, cmd, args, server)
  local argv = { cli, "--autostart=false" }
  if server then
    argv[#argv + 1] = "--server"
    argv[#argv + 1] = server
  end
  argv[#argv + 1] = "do"
  argv[#argv + 1] = M.script_path()
  argv[#argv + 1] = "cmd=" .. cmd
  if Config.config_file then
    argv[#argv + 1] = "config=" .. Config.config_file
  end
  local keys = Util.tbl_keys(args or {})
  table.sort(keys)
  for _, k in ipairs(keys) do
    local v = arg_value(args[k])
    if v ~= nil and k ~= "cmd" and k ~= "config" then
      argv[#argv + 1] = k .. "=" .. v
    end
  end
  return argv
end

--- Start `bin/clutch.lua cmd=<cmd>` in the background and return without waiting.
---@param cmd string
---@param args? table<string, any> script arguments (plugin, force, dry_run, reload, ...)
---@param opts? {at_load?: boolean}
---@return {started: boolean, cmd: string, log?: string, error?: string, busy?: string}
function M.start(cmd, args, opts)
  opts = opts or {}
  if not M.COMMANDS[cmd] then
    return { started = false, cmd = cmd, error = "Unknown clutch.rex command: " .. tostring(cmd) }
  end
  local held, age = Oplock.held()
  if held then
    local msg = ("Another clutch.rex operation is running (lock %s%s)"):format(
      Oplock.path(),
      age and (", held for " .. age .. "s") or ""
    )
    return { started = false, cmd = cmd, busy = msg, error = msg }
  end
  local cli = Process.find_rex_cli()
  if not cli then
    return {
      started = false,
      cmd = cmd,
      error = "Could not locate the `rex` CLI; run `rex do " .. M.script_path() .. " cmd=" .. cmd .. "` yourself",
    }
  end
  if type(rex) ~= "table" or type(rex.exec) ~= "table" or type(rex.exec.start) ~= "function" then
    if not (Process._backend and Process._backend.start) then
      return { started = false, cmd = cmd, error = "rex.exec.start is not available" }
    end
  end

  local log = M.log_path(cmd)
  Fs.mkdir_p(M.dir())
  local argv = {
    "/bin/sh",
    "-c",
    'log=$1; shift; exec "$@" >"$log" 2>&1 </dev/null',
    "sh",
    log,
  }
  for _, a in ipairs(M.script_argv(cli, cmd, args, server_address(opts.at_load))) do
    argv[#argv + 1] = a
  end
  local handle, err = Process.start(argv, {
    detach = true,
    env = { REX_CLUTCH_NO_INSTALL = "1", CLUTCH_JOB_LOG = log },
  })
  if not handle then
    return { started = false, cmd = cmd, log = log, error = err or "Failed to start " .. M.script_path() }
  end
  M.write_status({ cmd = cmd, state = "started", started_at = os.time(), log = log })
  return { started = true, cmd = cmd, log = log }
end

---@return string[]
local function missing_plugins()
  local names = {}
  for _, plugin in pairs(Config.plugins) do
    if not plugin._.installed and not plugin._.is_local and not plugin.virtual and plugin.url then
      names[#names + 1] = plugin.name
    end
  end
  table.sort(names)
  return names
end

---@return string
local function guard_path()
  return Util.join(M.dir(), "install-missing")
end

--- Record that installing the plugins that are missing now was just attempted, so that
--- `install.missing` doesn't retry them on the config reload that follows.
function M.record_missing_attempt()
  local missing = missing_plugins()
  if #missing == 0 then
    os.remove(guard_path())
  else
    Fs.write_file(guard_path(), tostring(os.time()) .. "\n" .. table.concat(missing, ",") .. "\n")
  end
end

--- `install.missing`: start a background install of missing plugins, at most once per
--- `MISSING_RETRY_SECONDS` for the same set of plugins, and never while an operation runs.
--- The background run reloads the config when it installs something; on that reload nothing is
--- missing (or the same plugins failed again and the guard skips them), so reloads don't loop.
---@return {started: boolean, missing: string[], reason?: string, log?: string, error?: string}
function M.install_missing()
  local missing = missing_plugins()
  if #missing == 0 then
    return { started = false, missing = missing, reason = "none missing" }
  end
  local key = table.concat(missing, ",")
  local guard = guard_path()
  local prev = Fs.read_file(guard)
  if prev then
    local t, prev_key = prev:match("^(%d+)\n([^\n]*)")
    t = tonumber(t)
    if t and prev_key == key and os.time() - t < M.MISSING_RETRY_SECONDS then
      return { started = false, missing = missing, reason = "recently attempted" }
    end
  end
  if Oplock.held() then
    return { started = false, missing = missing, reason = "operation running" }
  end
  Fs.write_file(guard, tostring(os.time()) .. "\n" .. key .. "\n")
  local res = M.start("install", { reload = true }, { at_load = true })
  if res.started then
    Util.log("info", ("Installing %d missing plugin(s) in the background: %s (log: %s)"):format(#missing, key, res.log))
  else
    Util.log("warn", "Could not start background install: " .. tostring(res.error))
  end
  return { started = res.started, missing = missing, log = res.log, error = res.error }
end

--- `install.missing` for builds: start a background `cmd=build` for plugins held back because
--- their build hasn't run for their checkout. Same rules as `install_missing`: at most once per
--- `MISSING_RETRY_SECONDS` for the same set of plugins, never while an operation runs. A build
--- that fails again doesn't reload the config, and a reload doesn't retry it, so nothing loops.
---@param names string[] plugins that need a build
---@return {started: boolean, reason?: string, log?: string, error?: string}
function M.build_needed(names)
  if #names == 0 then
    return { started = false, reason = "nothing to build" }
  end
  local key = table.concat(names, ",")
  local guard = Util.join(M.dir(), "build-needed")
  local prev = Fs.read_file(guard)
  if prev then
    local t, prev_key = prev:match("^(%d+)\n([^\n]*)")
    t = tonumber(t)
    if t and prev_key == key and os.time() - t < M.MISSING_RETRY_SECONDS then
      return { started = false, reason = "recently attempted" }
    end
  end
  if Oplock.held() then
    return { started = false, reason = "operation running" }
  end
  Fs.write_file(guard, tostring(os.time()) .. "\n" .. key .. "\n")
  local res = M.start("build", { reload = true }, { at_load = true })
  if res.started then
    Util.log("info", ("Building %d plugin(s) in the background: %s (log: %s)"):format(#names, key, res.log))
  else
    Util.log("warn", "Could not start background build: " .. tostring(res.error))
  end
  return { started = res.started, log = res.log, error = res.error }
end

return M
