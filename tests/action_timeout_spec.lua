-- A Rex action that Rex stops at its 30-second limit while it holds the operation lock must not
-- poison the next acquisition in the same Lua state (review 4), nor the change reporting of the
-- operations after it (review 9). Rex stops the action without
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
local Server = require("helpers.server")
local T = require("helpers.build").new("action_timeout")

io.stderr:write("Running clutch.rex action timeout test in " .. _VERSION .. "...\n")

local assert_eq, assert_true = T.assert_eq, T.assert_true

-- Child processes run elsewhere, so make root_dir absolute.
if root_dir:sub(1, 1) ~= "/" then
  local res = assert(Process.exec({ "pwd" }, { timeout = 5 }))
  root_dir = Util.trim(res.stdout) .. "/" .. root_dir:gsub("^%./?", "")
  root_dir = root_dir:gsub("/$", "")
end

--- The scratch server's config: clutch.rex set up under `base`, and two actions.
---   hold_long  a Clean that stalls inside the lock for 40 seconds, past Rex's action limit.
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
      -- An operation (a Clean, through `with_lock`) that stalls inside the lock for 40 seconds.
      "rex.action({ name = 'hold_long', title = 'hold_long', run = function()",
      "  local Builds = require('clutch.manage.builds')",
      "  local adopt = Builds.adopt",
      "  Builds.adopt = function()",
      "    Builds.adopt = adopt",
      "    for _ = 1, 40 do Process.exec({ '/bin/sleep', '1' }, { timeout = 5 }) end",
      "  end",
      "  require('clutch.manage').clean()",
      "  return 'finished'",
      "end })",
      "rex.action({ name = 'try_lock', title = 'try_lock', run = function()",
      "  local ok, res = pcall(Oplock.with_lock, function()",
      "    Oplock.ensure()",
      "    return 'acquired'",
      "  end, function(err) return 'busy: ' .. err end)",
      "  return ok and res or ('error: ' .. tostring(res))",
      "end })",
      -- A Clean that removes a fresh directory, then fails late (review 9): does the raised error
      -- still report the removal?
      ("local clean_root = %q"):format(Util.join(base, "data")),
      "rex.action({ name = 'clean_late', title = 'clean_late', run = function()",
      "  local Fs, Builds = require('clutch.core.fs'), require('clutch.manage.builds')",
      "  local Git, Manage = require('clutch.manage.git'), require('clutch.manage')",
      "  _G.__clean_n = (_G.__clean_n or 0) + 1",
      "  local name = 'stray' .. _G.__clean_n",
      "  local stray = clean_root .. '/' .. name",
      "  Fs.write_file(stray .. '/f.txt', 'x\\n')",
      "  local adopt = Builds.adopt",
      "  Builds.adopt = function(...)",
      "    if not Fs.exists(stray) then error('injected late failure', 0) end",
      "    return adopt(...)",
      "  end",
      "  local ok, err = pcall(Manage.clean)",
      "  Builds.adopt = adopt",
      "  if ok then return 'no error' end",
      "  if Fs.exists(stray) then return 'not removed: ' .. tostring(err) end",
      "  for _, c in ipairs(Git.partially_changed(err) or {}) do",
      "    if c.name == name and c.list == 'removed' then return 'reported' end",
      "  end",
      "  return 'unreported: ' .. tostring(err)",
      "end })",
      "",
    }, "\n")
  )
  return path
end

local rex_bin, why_not = Server.find_rex()
if type(rex) == "table" or type(rawget(_G, "jit")) ~= "table" then
  io.stderr:write("  SKIP  action timeout: runs under LuaJIT only (see the header)\n")
elseif not rex_bin then
  io.stderr:write("  SKIP  action timeout: " .. why_not .. "\n")
else
  T.test("an action stopped at the time limit while holding the lock doesn't poison the next one", function()
    -- A short base path: a Unix socket path must fit in about 100 bytes.
    local base = T.tmp
    Server.with({ rex = rex_bin, base = base, config = write_config(base) }, function(server)
      local function action(name, timeout)
        return server.action(name, { timeout = timeout })
      end

      assert_eq((action("try_lock", 20)), "acquired", "the lock works before the timeout")
      local c0, ct0 = action("clean_late", 20)
      assert_eq(c0, "reported", "a late-failing Clean reports its removal before the timeout: " .. ct0)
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
      -- The stopped action never unwound: two separate Cleans after it must not look nested
      -- (formerly a module-wide depth counter stayed raised and their changes went unreported).
      for i = 1, 2 do
        local c, ct = action("clean_late", 20)
        assert_eq(c, "reported", ("Clean %d after the timeout reports its removal: %s"):format(i, ct))
      end
    end)
  end)
end

T.finish()
