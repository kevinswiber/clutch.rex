-- Rex ends what a command started, not only the command: when `rex.exec` times out, on
-- `handle:kill()`, and when the action or `rex do` script that started it ends. Rex 1.0.1 and
-- 1.1.0-preview.1 end only the command, and so does 1.1.0-preview.2 in a script. On Windows
-- clutch.rex puts the native helper's `exec` in front of a command because of that
-- (docs/decisions.md 41). This is about Rex alone: no command under test goes through
-- `clutch.core.process` or a helper.
--
--   tests/run.sh rex tests/exec_children_spec.lua
--   python tests/run-windows.py exec_children_spec.lua
--
-- The commands run in actions of a scratch server and in `rex do` scripts against it
-- (tests/helpers/exec_children.lua), since the two got the fix in different builds. Both are a Rex
-- of their own, so calling `rex.exec` from this file would test whatever runs it.
--
-- A Rex older than a fix skips what that fix covers. CLUTCH_TEST_EXEC_CHILDREN=1 runs those tests
-- there too, and they fail.

local script_path = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("\\", "/")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local Children = require("helpers.exec_children")
local Server = require("helpers.server")
local T = require("helpers.build").new("exec_children")
require("helpers.native").off()

io.stderr:write("Running clutch.rex exec children tests in " .. _VERSION .. "...\n")

local assert_eq, assert_true = T.assert_eq, T.assert_true

-- Rex 1.1.0-preview.2 (API revision 64) is the first with the fix in actions, and 1.1.0-preview.3
-- (API revision 65) the first with it in `rex do` scripts. Nothing in Rex's Lua tells
-- the two behaviors apart but the behavior itself, and a test that skips when children survive
-- could never fail. So the version decides whether this runs, and the children whether it
-- passes. The API revision stands for the version: a preview and a snapshot of the same build
-- have different version strings (docs/decisions.md 44).
local ACTIONS_FIXED = { revision = 64, version = "1.1.0-preview.2" }
local SCRIPTS_FIXED = { revision = 65, version = "1.1.0-preview.3" }

--- The timeout to try, and the one for when the child wasn't running yet at the first: Windows
--- PowerShell can be slow to start.
local TIMEOUT = Platform.windows and 5 or 1
local SLOW_TIMEOUT = Platform.windows and 15 or 10
--- How late a call may come back from its timeout, in seconds. On macOS builds without the fix take
--- one second longer, every time, while a child holds the output. A slow machine can be this late
--- once, so a late call is tried again and only three in a row fail. This can't catch a shorter
--- delay, or one that comes and goes.
local DELAY = 0.9
--- How many calls in a row have to come back late, or be over before their child runs, to fail.
local TRIES = 3
--- How long after its timeout a call counts as stuck. The look at the child is in there too.
local STUCK = 10

--- The file the child of case `case` writes its process ID to.
local function child_file(case)
  return Util.join(T.tmp, case .. ".pid")
end

local function write_config()
  local root = require("helpers.host").root(root_dir)
  local path = Util.join(T.tmp, "init.lua")
  assert(Fs.write_file(
    path,
    table.concat({
      ("package.path = %q .. package.path"):format(
        root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. root .. "/tests/?.lua;"
      ),
      "require('helpers.exec_children').define()",
      "",
    }, "\n")
  ))
  return path
end

--- A script that runs the case it is given, in the `rex do` process.
local function write_script()
  local root = require("helpers.host").root(root_dir)
  local path = Util.join(T.tmp, "case.lua")
  assert(Fs.write_file(
    path,
    table.concat({
      ("package.path = %q .. package.path"):format(
        root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. root .. "/tests/?.lua;"
      ),
      "return require('helpers.exec_children').script()",
      "",
    }, "\n")
  ))
  return path
end

local function note(text)
  io.stderr:write("        " .. text .. "\n")
end

--- The Rex the scratch server will be: what it is called, and its API revision.
local function version_of(rex_bin)
  local res = assert(Process.exec({ rex_bin, "version", "--json" }, { timeout = 20 }))
  local version = Util.json_decode(res.stdout)
  assert(type(version) == "table" and tonumber(version.api_revision), "rex version: " .. res.stdout .. res.stderr)
  return ("Rex %s (API revision %d) on %s"):format(version.rex_version, version.api_revision, version.platform),
    version.api_revision
end

--- Runs case `case` with its child's ID going to `file`: what it returned, and what the CLI said.
---@alias ExecChildrenRun fun(case: string, file: string, timeout: number, seconds?: number): any, string

---@param server TestServer
---@return ExecChildrenRun
local function in_action(server)
  return function(case, file, timeout, seconds)
    local fields = Util.json_encode({ file = file, seconds = seconds })
    return server.action(case, { timeout = timeout, fields = ',"args":' .. fields })
  end
end

---@param server TestServer
---@return ExecChildrenRun
local function in_script(server)
  local script = write_script()
  return function(case, file, timeout, seconds)
    local args = Util.json_encode({ case = case, file = file, seconds = seconds })
    local res = server.exec({ "do", script, "--json", "--args", args }, timeout)
    local text = res and (res.stdout .. res.stderr) or ""
    local decoded = res and res.ok and Util.json_decode(res.stdout) or nil
    return type(decoded) == "table" and decoded or nil, text
  end
end

---@param kind "action"|"script" where the commands run
---@param run_in ExecChildrenRun
---@param name string
local function run_cases(kind, run_in, name)
  local started = {}
  local the = "the " .. kind

  --- Run case `case` under the name `id`, which names its files.
  local function run(case, id, timeout, seconds)
    local file = child_file(kind .. "-" .. id)
    started[#started + 1] = file
    return run_in(case, file, timeout, seconds)
  end

  local function look(pid, what)
    return Children.look(Process.exec, Server.pause, pid, what)
  end

  --- Pass only when the child was gone.
  local function check(when, pid, state)
    if state == "running" then
      error(
        ("CHILD SURVIVED: %d seconds after %s, child %d was still running. %s ended only the command."):format(
          Children.GRACE,
          when,
          pid,
          name
        ),
        0
      )
    end
    assert_true(state == "gone", ("can't tell whether child %d was running after %s"):format(pid, when))
    note(("child %d was gone after %s"):format(pid, when))
  end

  -- First, since it also shows that a process that is there is seen.
  T.test("a detached command and its child outlive " .. the, function()
    local result, text = run("detach", "detach", 30)
    assert_true(result and result.done == true, the .. " failed: " .. text)
    Server.pause(1) -- what Rex ends with an action or script is gone long before
    assert_true(Children.running(Process.exec, result.command, "command") == true, "the detached command is gone")
    assert_true(Children.running(Process.exec, result.pid, "child") == true, "the detached command's child is gone")
    note(("detached command %d and its child %d were running after %s"):format(result.command, result.pid, the))
    assert(Fs.write_file(Children.stop_file(started[#started]), ""))
    assert_eq(look(result.pid, "child"), "gone", "the child after its stop file")
    assert_eq(look(result.command, "command"), "gone", "the command after its child")
  end)

  T.test("handle:kill() in " .. the .. " ends the command's child", function()
    local result, text = run("kill", "kill", 30)
    assert_true(result and result.pid, the .. " failed: " .. text)
    check("kill(), with " .. the .. " still going on", result.pid, result.child)
    assert_true(result.ended == true, "the command did not end within 5 seconds")
  end)

  T.test("the end of " .. the .. " ends the child of a command it started", function()
    local result, text = run("finish", "finish", 30)
    assert_true(result and result.done == true, the .. " failed: " .. text)
    assert_true(result.running == true, "the child was gone before " .. the .. " ended")
    check(the .. " that started its command", result.pid, look(result.pid, "child"))
  end)

  T.test("a rex.exec timeout in " .. the .. " ends the command's child, which holds its output", function()
    local limit = TIMEOUT
    local result, text
    -- Counted apart: a call whose child wasn't running yet says nothing about a delay.
    local unstarted, late = 0, 0
    local again
    repeat
      again = false
      result, text = run("timeout", "timeout" .. (unstarted + late + 1), limit + STUCK, limit)
      if result and not result.pid then
        note(("the child was not running yet at a %d second timeout"):format(limit))
        limit = SLOW_TIMEOUT
        unstarted = unstarted + 1
        again = unstarted < TRIES
      elseif result then
        note(("a %d second timeout came back after %.2f"):format(limit, result.seconds))
        if result.timed_out == true and result.child == "gone" and result.seconds - limit >= DELAY then
          late = late + 1
          again = late < TRIES
        end
      end
    until not again
    if not result then
      local pid = Children.child_of(started[#started])
      local state = pid and look(pid, "child") or "not started"
      error(
        ("rex.exec did not return within %d seconds of its %d second timeout. Its child: %s. %s"):format(
          STUCK,
          limit,
          state,
          text
        ),
        0
      )
    end
    assert_true(result.pid, "the child did not start: " .. result.said)
    assert_true(result.timed_out == true, "the command did not time out: " .. result.said)
    check("a timeout, with " .. the .. " still going on", result.pid, result.child)
    assert_true(
      result.seconds - limit < DELAY,
      ("a %d second timeout came back after %.2f, and late each time"):format(limit, result.seconds)
    )
  end)

  -- End what a failed case left. A stop file reaches nothing but the child it is for.
  for _, file in ipairs(started) do
    Fs.write_file(Children.stop_file(file), "")
  end
  for _, file in ipairs(started) do
    local pid = Children.child_of(file)
    if pid and look(pid, "child") ~= "gone" then
      note(("child %d is left, for %d seconds at most"):format(pid, Children.CHILD_SECONDS))
    end
  end
end

local rex_bin, why_not = Server.find_rex({ inside = true })
if not rex_bin then
  io.stderr:write("  SKIP  exec children: " .. why_not .. "\n")
else
  local name, revision = version_of(rex_bin)
  local force = os.getenv("CLUTCH_TEST_EXEC_CHILDREN") == "1"

  --- Whether to test what `fixed` covers on this Rex. Says so when not.
  local function covers(what, fixed)
    if force or revision >= fixed.revision then
      return true
    end
    io.stderr:write(
      ("  SKIP  exec children in %s: %s is older than the fix (Rex %s, API revision %d)\n"):format(
        what,
        name,
        fixed.version,
        fixed.revision
      )
    )
    return false
  end

  local actions = covers("actions", ACTIONS_FIXED)
  local scripts = covers("scripts", SCRIPTS_FIXED)
  if actions or scripts then
    note("the server is " .. name)
    T.test("a scratch server runs the commands", function()
      Server.with({ rex = rex_bin, base = T.tmp, config = write_config() }, function(server)
        if actions then
          run_cases("action", in_action(server), name)
        end
        if scripts then
          run_cases("script", in_script(server), name)
        end
      end)
    end)
  end
end

T.finish()
