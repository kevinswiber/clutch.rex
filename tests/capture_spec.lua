-- Capped reads must preserve the exact bytes copied from Git, including on Windows.
local script_path = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("\\", "/")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local TestGit = require("helpers.git")
local T = require("helpers.build").new("capture")

local dir = Util.join(T.tmp, "repo")
TestGit.run(T.tmp, { "init", "-q", "-b", "main", dir })

local function run(args, limit)
  return assert(Git.exec(args, { cwd = dir, env = TestGit.env(), timeout = 5, max_stdout = limit }))
end

local function blob(bytes)
  assert(Fs.write_file(Util.join(dir, "data"), bytes))
  local oid = TestGit.run(dir, { "hash-object", "-w", "--no-filters", "data" })
  return { "cat-file", "blob", oid }
end

T.test("the cap counts raw bytes and only flags an extra byte", function()
  local bytes = "a\r\n\0b\255"
  local args = blob(bytes)
  for _, limit in ipairs({ 0, #bytes - 1, #bytes, #bytes + 1 }) do
    local res = run(args, limit)
    T.assert_true(res.ok)
    T.assert_eq(res.stdout, bytes:sub(1, limit))
    T.assert_eq(res.truncated, limit < #bytes)
    T.assert_eq(res.stderr, "")
  end
  local empty = run(blob(""), 0)
  T.assert_true(empty.ok)
  T.assert_eq(empty.stdout, "")
  T.assert_eq(empty.truncated, false)
end)

T.test("a capture drains the rest of a large blob and keeps the exit status", function()
  local bytes = ("hello\0\r\n"):rep(65536)
  local res = run(blob(bytes), 32769)
  T.assert_true(res.ok)
  T.assert_eq(res.code, 0)
  T.assert_eq(res.stdout, bytes:sub(1, 32769))
  T.assert_eq(res.truncated, true)
end)

T.test("a failed command keeps its status and drops stderr only for a capped read", function()
  local args = { "cat-file", "blob", "missing-blob" }
  local uncapped = run(args)
  T.assert_true(not uncapped.ok and uncapped.stderr ~= "")
  local res = run(args, 16)
  T.assert_true(not res.ok)
  T.assert_eq(res.code, uncapped.code)
  T.assert_eq(res.stdout, "")
  T.assert_eq(res.stderr, "")
  T.assert_eq(res.truncated, false)
end)

T.test("a Windows server wraps the command once and sees failures after the limit", function()
  local Native = require("clutch.core.native")
  local Platform = require("clutch.core.platform")
  local windows, console, command, backend = Platform.windows, Process.has_console, Native.command, Process._backend
  Platform.windows, Process.has_console = true, false
  rawset(Native, "command", function(mode, ...)
    return { "helper", mode, ... }
  end)
  Process._backend = {
    start = function(argv, opts)
      T.assert_eq(table.concat(argv, " "), "helper exec -- git.exe status")
      T.assert_eq(opts.text, false)
      T.assert_eq(opts.stderr, false)
      return {
        wait = function()
          opts.stdout("a\r")
          opts.stdout("\n")
          opts.stdout("further output")
          return { ok = false, code = 7, timed_out = false }
        end,
      }
    end,
  }
  local ok, res = pcall(Process.exec, { "git.exe", "status" }, { max_stdout = 3 })
  Platform.windows, Process.has_console, Process._backend = windows, console, backend
  rawset(Native, "command", command)
  assert(ok, res)
  assert(res)
  T.assert_true(not res.ok)
  T.assert_eq(res.code, 7)
  T.assert_eq(res.stdout, "a\r\n")
  T.assert_eq(res.truncated, true)
end)

if type(rex) == "table" then
  T.test("the command timeout still reaches the caller", function()
    local sleep = assert(require("helpers.host").tool("sleep"))
    local res = assert(Process.exec({ sleep, "2" }, { timeout = 0.1, max_stdout = 8 }))
    T.assert_true(not res.ok)
    T.assert_eq(res.timed_out, true)
  end)
end

T.finish()
