-- Minimal stand-in for Rex's config loader, for running an init.lua under plain
-- LuaJIT / Lua 5.1-5.4 when no `rex` binary is available (e.g. on CI runners).
--
--   luajit tests/bootstrap/rex_shim.lua /path/to/rex/init.lua
--
-- It provides only what the README bootstrap snippet and clutch.rex need outside Rex:
--   * a `rex` global with `rex.exec(argv, opts)` (synchronous, built on io.popen),
--     returning { ok, code, stdout, stderr, timed_out } like Rex does, and
--     `rex.exec.start(argv, opts)` (see below);
--   * Rex's default package.path entries for the config directory.
-- Everything else clutch.rex touches (`rex.action`, `rex.bind`, `rex.json`,
-- ...) is feature-detected by clutch and falls back when absent, as in the unit tests.
-- `opts.timeout` is accepted and ignored.

local init = arg and arg[1]
if not init or init == "" then
  io.stderr:write("usage: rex_shim.lua <init.lua>\n")
  os.exit(2)
end

local function shell_quote(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function read_all(path)
  local f = io.open(path, "r")
  if not f then
    return ""
  end
  local s = f:read("*a") or ""
  f:close()
  return s
end

local function exec(argv, opts)
  opts = opts or {}
  if type(argv) ~= "table" or #argv == 0 then
    return nil, "rex.exec: argv must be a non-empty list"
  end
  local prefix = {}
  if opts.cwd and opts.cwd ~= "" then
    prefix[#prefix + 1] = "cd " .. shell_quote(opts.cwd) .. " &&"
  end
  local envs = { "env" }
  if type(opts.env) == "table" then
    local keys = {}
    for k in pairs(opts.env) do
      keys[#keys + 1] = k
    end
    table.sort(keys)
    for _, k in ipairs(keys) do
      local v = opts.env[k]
      if v == false then
        envs[#envs + 1] = "-u " .. shell_quote(k)
      end
    end
    for _, k in ipairs(keys) do
      local v = opts.env[k]
      if v ~= false then
        envs[#envs + 1] = shell_quote(k .. "=" .. tostring(v))
      end
    end
  end
  local cmd = {}
  for i = 1, #argv do
    cmd[i] = shell_quote(argv[i])
  end
  local err_file, code_file = os.tmpname(), os.tmpname()
  local full = "{ "
    .. table.concat(prefix, " ")
    .. " "
    .. table.concat(envs, " ")
    .. " "
    .. table.concat(cmd, " ")
    .. "; } </dev/null 2>"
    .. shell_quote(err_file)
    .. "; printf '%s' $? >"
    .. shell_quote(code_file)
  local h = io.popen(full, "r")
  if not h then
    os.remove(err_file)
    os.remove(code_file)
    return nil, "rex.exec: failed to start " .. tostring(argv[1])
  end
  local stdout = h:read("*a") or ""
  h:close()
  local code = tonumber(read_all(code_file)) or 1
  local stderr = read_all(err_file)
  os.remove(err_file)
  os.remove(code_file)
  return { ok = code == 0, code = code, stdout = stdout, stderr = stderr, timed_out = false }, nil
end

--- rex.exec.start. With `detach = true` (the README bootstrap) the command runs in a background
--- shell and outlives this process, as in Rex. Otherwise it runs to completion right away and
--- the handle returns its result.
local function start(argv, opts)
  opts = opts or {}
  if not opts.detach then
    local res, err = exec(argv, opts)
    if not res then
      return nil, err
    end
    return {
      pid = 0,
      wait = function()
        return res, nil
      end,
      running = function()
        return false
      end,
      kill = function() end,
    },
      nil
  end
  local bg = { "/bin/sh", "-c", '"$@" </dev/null >/dev/null 2>&1 &', "sh" }
  for i = 1, #argv do
    bg[#bg + 1] = argv[i]
  end
  local res, err = exec(bg, { cwd = opts.cwd, env = opts.env })
  if not res or not res.ok then
    return nil, err or ("rex_shim: failed to start " .. tostring(argv[1]))
  end
  return {
    pid = 0,
    running = function()
      return false
    end,
    kill = function() end,
  }, nil
end

rex = {
  exec = setmetatable({ start = start }, { -- luacheck: ignore 111
    __call = function(_, argv, opts)
      return exec(argv, opts)
    end,
  }),
}

-- Rex puts the config directory first on package.path.
local config_dir = init:match("^(.*)/[^/]+$") or "."
package.path = config_dir .. "/?.lua;" .. config_dir .. "/?/init.lua;" .. package.path

local chunk, load_err = loadfile(init)
if not chunk then
  io.stderr:write("error " .. tostring(load_err) .. "\n")
  os.exit(1)
end
local ok, run_err = xpcall(chunk, function(e)
  return debug.traceback(tostring(e), 2)
end)
if not ok then
  io.stderr:write("error " .. tostring(run_err) .. "\n")
  os.exit(1)
end
