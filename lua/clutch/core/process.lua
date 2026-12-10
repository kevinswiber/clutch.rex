local Util = require("clutch.core.util")

---@class ClutchProcessResult
---@field ok boolean
---@field code integer
---@field stdout string
---@field stderr string
---@field timed_out boolean

---@class ClutchProcessHandle
---@field pid? integer
---@field wait fun(self: ClutchProcessHandle, timeout?: number): ClutchProcessResult?, string?
---@field running fun(self: ClutchProcessHandle): boolean
---@field kill fun(self: ClutchProcessHandle, signal?: string)

---@class ClutchCoreProcess
local M = {}

---@type table<string, string|false>
local bin_cache = {}

-- Optional test/host override backend: { exec = fn, start = fn }
M._backend = nil

local function shell_quote(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function fallback_exec(argv, opts)
  opts = opts or {}
  local parts = {}
  if opts.cwd and opts.cwd ~= "" then
    parts[#parts + 1] = "cd " .. shell_quote(opts.cwd) .. " &&"
  end
  if type(opts.env) == "table" then
    for k, v in pairs(opts.env) do
      if v == false then
        parts[#parts + 1] = "env -u " .. shell_quote(k)
      else
        parts[#parts + 1] = k .. "=" .. shell_quote(v)
      end
    end
  end
  local cmd_parts = {}
  for i = 1, #argv do
    cmd_parts[i] = shell_quote(argv[i])
  end
  local err_file = os.tmpname()
  local code_file = os.tmpname()
  local full = table.concat(parts, " ")
  if full ~= "" then
    full = full .. " "
  end
  full = "{ " .. full .. table.concat(cmd_parts, " ") .. "; } 2>" .. shell_quote(err_file)
    .. "; printf '%s' $? >" .. shell_quote(code_file)

  local handle = io.popen(full, "r")
  if not handle then
    os.remove(err_file)
    os.remove(code_file)
    return nil, "Failed to run command: " .. tostring(argv[1])
  end
  local stdout = handle:read("*a") or ""
  handle:close()
  local code = 1
  local cf = io.open(code_file, "r")
  if cf then
    code = tonumber(cf:read("*a")) or 1
    cf:close()
  end
  local stderr = ""
  local ef = io.open(err_file, "r")
  if ef then
    stderr = ef:read("*a") or ""
    ef:close()
  end
  os.remove(err_file)
  os.remove(code_file)
  return {
    ok = code == 0,
    code = code,
    stdout = stdout,
    stderr = stderr,
    timed_out = false,
  }, nil
end

--- Run a command synchronously using argv (never through a shell inside Rex).
---@param argv string[]
---@param opts? {cwd?: string, env?: table<string, string|false>, timeout?: number}
---@return ClutchProcessResult?
---@return string?
function M.exec(argv, opts)
  if M._backend and M._backend.exec then
    return M._backend.exec(argv, opts)
  end
  if type(rex) == "table" and rex.exec ~= nil then
    local res, err = rex.exec(argv, opts)
    if not res then
      return nil, err or ("Failed to execute " .. tostring(argv[1]))
    end
    return res, nil
  end
  return fallback_exec(argv, opts)
end

--- Start a command asynchronously, returning a handle supporting :wait(), :running(), :kill().
---@param argv string[]
---@param opts? {cwd?: string, env?: table<string, string|false>, timeout?: number}
---@return ClutchProcessHandle?
---@return string?
function M.start(argv, opts)
  if M._backend and M._backend.start then
    return M._backend.start(argv, opts)
  end
  if type(rex) == "table" and type(rex.exec) == "table" and type(rex.exec.start) == "function" then
    return rex.exec.start(argv, opts)
  end
  if opts and opts.detach then
    -- Outside Rex: hand the command to a background shell and return at once.
    local inner = { "/bin/sh", "-c", '"$@" </dev/null >/dev/null 2>&1 &', "sh" }
    for i = 1, #argv do
      inner[#inner + 1] = argv[i]
    end
    local result, err = fallback_exec(inner, { cwd = opts.cwd, env = opts.env })
    if not result or not result.ok then
      return nil, err or "Failed to start " .. tostring(argv[1])
    end
    return {
      pid = 0,
      wait = function()
        return nil, "detached"
      end,
      running = function()
        return false
      end,
      kill = function() end,
    }, nil
  end
  -- Fallback synchronous wrapper for non-Rex environments (e.g. unit tests under luajit/lua)
  local result, err = fallback_exec(argv, opts)
  if not result then
    return nil, err
  end
  return {
    pid = 0,
    wait = function()
      return result, nil
    end,
    running = function()
      return false
    end,
    kill = function() end,
  }, nil
end

--- Locate an executable binary, checking common macOS/Linux paths since the
--- Rex server's PATH may not include Homebrew or user bin directories.
---@param name string
---@param extra_paths? string[]
---@return string?
function M.which(name, extra_paths)
  if bin_cache[name] ~= nil then
    return bin_cache[name] or nil
  end
  local home = os.getenv("HOME") or ""
  local candidates = {}
  for _, p in ipairs(extra_paths or {}) do
    candidates[#candidates + 1] = p
  end
  for _, dir in ipairs({
    "/opt/homebrew/bin",
    "/usr/local/bin",
    "/usr/bin",
    "/bin",
    home .. "/.local/bin",
    home .. "/.nix-profile/bin",
  }) do
    candidates[#candidates + 1] = dir .. "/" .. name
  end

  for _, path in ipairs(candidates) do
    local res = M.exec({ "/bin/test", "-x", path }, { timeout = 2 })
    if res and res.ok then
      bin_cache[name] = path
      return path
    end
  end

  local res = M.exec({ "/bin/sh", "-lc", "command -v " .. name }, { timeout = 3 })
  if res and res.ok then
    local found = Util.trim(res.stdout)
    if found ~= "" then
      bin_cache[name] = found
      return found
    end
  end

  bin_cache[name] = false
  return nil
end

---@return string?
function M.find_git()
  return M.which("git")
end

--- Locate the `rex` CLI. The Rex server's PATH often lacks it (Rex for Mac bundles its own
--- copy), so `REX_BIN_DIR` and the app bundles are checked before the usual directories.
---@return string?
function M.find_rex_cli()
  local extra = {}
  local bin_dir = os.getenv("REX_BIN_DIR")
  if bin_dir and bin_dir ~= "" then
    extra[#extra + 1] = bin_dir .. "/rex"
  end
  local home = os.getenv("HOME") or ""
  extra[#extra + 1] = home
    .. "/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
  extra[#extra + 1] = "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
  return M.which("rex", extra)
end

function M.clear_cache()
  bin_cache = {}
end

return M
