-- The optional native helper: one program that does with operating system calls what the rest of
-- the library otherwise starts `find`, `mkdir`, `shasum` or a `cmd` line for. The protocol and
-- the operations are in docs/native-helper.md; why it works this way is decision 41.
--
-- A caller asks `M.call` first and does the work in Lua when the answer is nil, so a missing,
-- old or broken helper never changes what the library can do.
--
-- Rex stops a command when the config load, action or script that started it ends, and runs
-- actions interleaved in one Lua state, each in a coroutine of its own. So every coroutine has a
-- helper of its own: answers can't be taken by another action, and none is left waiting on a
-- helper that ended with someone else's action.
local Platform = require("clutch.core.platform")
local Util = require("clutch.core.util")

---@class ClutchCoreNative
local M = {}

--- The protocol this client speaks; also the directory the default helper is installed in.
M.PROTOCOL = "1"

--- Seconds a helper may take to start and say what it can do, to answer a question, and to make
--- a change. It is dropped after the first one it misses, so one that hangs costs a config load,
--- which Rex stops after 5 seconds, no more than the first and one of the others.
M.HELLO_TIMEOUT, M.QUESTION_TIMEOUT, M.TIMEOUT = 1, 1, 2

--- Bytes of arguments a request may have: under the 64 MiB a helper takes, framing included.
M.MAX_REQUEST = 60 * 1024 * 1024

--- Operations that may take longer. No config load asks for these.
local TIMEOUTS = { ["fs.remove"] = 30, ["fs.rename"] = 10, ["hash.sha256"] = 10 }

--- Operations that are the same done twice. When the helper stops before it answers one of
--- these, the caller does it in Lua. Any other may have been done already, so it has failed.
local REPEATABLE = {
  ["fs.stat"] = true,
  ["fs.list"] = true,
  ["fs.mkdirs"] = true,
  ["hash.sha256"] = true,
  ["proc.which"] = true,
  ["proc.parent"] = true,
  ["proc.alive"] = true,
  ["lock.held"] = true,
}

--- How often an answer is looked for without a pause (it usually takes well under 0.1 ms, and
--- Rex's `h:wait(t)` waits all of `t` whatever arrives), and after that with a short one.
local SPINS, SHORT_PAUSES = 2000, 100

---@class ClutchNativeHelper
---@field handle RexExecHandle
---@field buf string output not read yet
---@field said string what it wrote to standard error
---@field ops table<string, true> what it can do
---@field version string

---@type string? the helper's path; nil when there is none to use
local path
---@type string? why there is none, or why the one at `path` isn't used
local problem
--- Set once the helper at `path` failed: it isn't started again before the next `M.setup`.
local failed = false
---@type table<thread|string, ClutchNativeHelper>
local helpers = {}
---@type string? the version of the helper last started
local version

--- Tests: starts the helper in place of `rex.exec.start`.
---@type fun(argv: string[], opts: table): table?, string?
M._start = nil

---@param ... string
---@return string
function M.encode(...)
  local parts = {}
  for i = 1, select("#", ...) do
    local field = tostring((select(i, ...)))
    parts[#parts + 1] = #field .. ":"
    parts[#parts + 1] = field
  end
  local body = table.concat(parts)
  return #body .. "\n" .. body
end

--- The first whole message in `buf`.
---@param buf string
---@return string[]|false|nil fields nil when it isn't all there yet, false when it isn't a message
---@return string rest what follows it
function M.decode(buf)
  local newline = buf:find("\n", 1, true)
  if not newline then
    if #buf > 20 then
      return false, buf
    end
    return nil, buf
  end
  local size = tonumber(buf:sub(1, newline - 1):match("^%d+$"))
  if not size then
    return false, buf
  end
  local last = newline + size
  if #buf < last then
    return nil, buf
  end
  local fields, at = {}, newline + 1
  while at <= last do
    local colon = buf:find(":", at, true)
    local length = colon and tonumber(buf:sub(at, colon - 1):match("^%d+$"))
    if not colon or not length or colon + length > last then
      return false, buf
    end
    fields[#fields + 1] = buf:sub(colon + 1, colon + length)
    at = colon + length + 1
  end
  return fields, buf:sub(last + 1)
end

--- Give up on the helper at `path`, and say so once.
---@param why string
local function give_up(why)
  problem = why
  if not failed then
    failed = true
    Util.log("warn", ("Not using the native helper %s: %s"):format(tostring(path), why))
  end
end

--- End a helper that is of no use any more. Waits a moment for it to be gone, so that what it
--- was asked for last has happened by then or never will.
---@param handle RexExecHandle
local function stop(handle)
  handle:kill("SIGKILL")
  handle:wait(1)
end

--- Send one request and wait for its answer.
---@param helper ClutchNativeHelper
---@param timeout number
---@param ... string
---@return string[]? fields
---@return string? err why there is no answer; the helper is of no use after that
local function ask(helper, timeout, ...)
  local handle = helper.handle
  local ok, err = handle:write(M.encode(...))
  if not ok then
    return nil, tostring(err or "could not write to it")
  end
  -- Counted in pauses, and by the clock (real time under Rex) in case one takes longer than asked.
  local waited, tries, began = 0, 0, os.clock()
  while true do
    local fields, rest = M.decode(helper.buf)
    if fields then
      helper.buf = rest
      return fields, nil
    end
    if fields == false then
      stop(handle)
      return nil, "it answered with something else than the protocol"
    end
    local pause = tries < SPINS and 0 or tries < SPINS + SHORT_PAUSES and 0.001 or 0.01
    tries = tries + 1
    waited = waited + pause
    if waited > timeout or os.clock() - began > timeout then
      stop(handle)
      return nil, ("no answer in %g seconds"):format(timeout)
    end
    local result = handle:wait(pause)
    if result and not M.decode(helper.buf) then
      local said = Util.trim(helper.said)
      return nil, ("it exited with code %s%s"):format(tostring(result.code), said ~= "" and (": " .. said) or "")
    end
  end
end

---@return ClutchNativeHelper?
local function start()
  local run = M._start or (type(rex) == "table" and type(rex.exec) == "table" and rex.exec.start)
  if not run then
    problem = "a helper runs only under Rex"
    return nil
  end
  ---@type ClutchNativeHelper
  local helper = { handle = nil, buf = "", said = "", ops = {}, version = "" } ---@diagnostic disable-line: assign-type-mismatch
  local handle, err = run({ path, "serve" }, {
    stdin = true,
    -- Names may hold a carriage return and a line feed; Rex drops the first on Windows otherwise.
    text = false,
    stdout = function(data)
      helper.buf = helper.buf .. data
    end,
    stderr = function(data)
      helper.said = (helper.said .. data):sub(1, 500)
    end,
  })
  if not handle then
    give_up(tostring(err or "it did not start"))
    return nil
  end
  helper.handle = handle
  local hello, why = ask(helper, M.HELLO_TIMEOUT, "hello", M.PROTOCOL)
  if not hello then
    give_up(why or "no answer")
    return nil
  end
  if hello[1] ~= "ok" or hello[3] ~= M.PROTOCOL then
    -- Field 3 is the protocol it speaks, or its message when it refused.
    give_up(("it doesn't speak protocol %s (it said %s)"):format(M.PROTOCOL, tostring(hello[3])))
    handle:close_stdin()
    return nil
  end
  helper.version = hello[4] or ""
  version = helper.version
  for i = 5, #hello do
    helper.ops[hello[i]] = true
  end
  return helper
end

--- The running coroutine's helper, started when it has none (or the one it had ended with the
--- action that started it: Rex uses a coroutine again).
---@return ClutchNativeHelper?
local function current()
  if not path or failed then
    return nil
  end
  local owner = coroutine.running() or "main"
  local helper = helpers[owner]
  if helper and helper.handle:running() then
    return helper
  end
  for co, other in pairs(helpers) do
    if not other.handle:running() then
      helpers[co] = nil
    end
  end
  helpers[owner] = start()
  return helpers[owner]
end

--- Ask the helper for operation `op`.
---
--- Nil means there is no answer to be had: do it in Lua. False means the operation was tried and
--- failed. For a change that is final: it may have happened, or been refused for a reason, and
--- doing it again another way would be wrong. A question (what changes nothing) may still be
--- asked in Lua. The code is one of the protocol's, or `lost` when the helper stopped before it
--- answered: then a change may have been made, and whoever asked for it has to look.
---@param op string
---@param ... string
---@return string[]|false|nil results
---@return string? err
---@return string? code
function M.call(op, ...)
  local helper = current()
  if not helper or not helper.ops[op] then
    return nil
  end
  local size = 0
  for i = 1, select("#", ...) do
    size = size + #tostring((select(i, ...)))
  end
  if size > M.MAX_REQUEST then
    return nil
  end
  local timeout = TIMEOUTS[op] or REPEATABLE[op] and M.QUESTION_TIMEOUT or M.TIMEOUT
  local fields, why = ask(helper, timeout, op, ...)
  if not fields then
    give_up(why or "no answer")
    if REPEATABLE[op] then
      return nil
    end
    return false, ("the native helper stopped during %s: %s"):format(op, tostring(why)), "lost"
  end
  if fields[1] == "ok" then
    table.remove(fields, 1)
    return fields
  end
  if fields[2] == "unsupported" then
    return nil
  end
  return false, fields[3] or "the native helper failed", fields[2] or "other"
end

--- Drop the helper after an answer that can't be right, as after one that never came.
---@param why string
function M.reject(why)
  local helper = helpers[coroutine.running() or "main"]
  if helper then
    stop(helper.handle)
  end
  give_up(why)
end

--- Whether the helper can do operation or mode `op`.
---@param op string
---@return boolean
function M.has(op)
  local helper = current()
  return helper ~= nil and helper.ops[op] == true
end

--- The command that runs the helper in another mode (`lock`, `run`, `exec`), or nil when it has none.
---@param mode string
---@param ... string
---@return string[]?
function M.command(mode, ...)
  return M.has(mode) and { path, mode, ... } or nil
end

--- What there is to say about the helper: nil when none is configured.
---@return {path?: string, version?: string, problem?: string}?
function M.status()
  if not path and not problem then
    return nil
  end
  current()
  return { path = path, version = not problem and version or nil, problem = problem }
end

--- Where `native = true` looks for the helper: beside the plugin root, where the build of
--- native.rex puts it (a build's REX_DATA_DIR is this directory).
---@param root string
---@return string
function M.default_path(root)
  return Util.join(
    Util.dirname(root),
    "clutch-native",
    "v" .. M.PROTOCOL,
    "clutch-native" .. (Platform.windows and ".exe" or "")
  )
end

--- Choose the helper from the `native` option, or from REX_CLUTCH_NATIVE when that is set.
--- Reads no more than whether the file is there, so it costs a config load nothing.
---@param option? boolean|string
---@param root? string the plugin root
function M.setup(option, root)
  for _, helper in pairs(helpers) do
    helper.handle:close_stdin()
  end
  helpers = {}
  path, problem, failed, version = nil, nil, false, nil
  local env = os.getenv("REX_CLUTCH_NATIVE")
  if env and env ~= "" then
    option = env ~= "0" and env
  end
  if option == nil or option == false then
    return
  end
  local wanted
  if option == true then
    wanted = root and M.default_path(root)
  elseif type(option) == "string" and not option:find("%z") then
    wanted = Util.norm(option)
  end
  if not wanted or not Platform.is_abs(wanted) then
    problem = "native must be true, false or an absolute path"
    Util.log("warn", problem .. ". Using Lua only.")
    return
  end
  if Platform.kind(wanted) ~= "file" then
    problem = "there is no program at " .. wanted
    -- With `true` that is how every first sync starts, before the helper is built.
    Util.log(option == true and "info" or "warn", "Not using a native helper: " .. problem)
    return
  end
  path = wanted
end

M.setup()

return M
