-- Git lifecycle tests for clutch.rex: install, build, lockfile, check, update, pin, and semver.
-- Restore and clean, after the same install and update, are in tests/git_restore_spec.lua.
-- Runs cleanly under Rex GopherLua 5.1 (`rex config check tests/git_spec.lua`),
-- LuaJIT (`luajit tests/git_spec.lua`), and Lua 5.4 (`lua tests/git_spec.lua`).

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Util = require("clutch.core.util")
local clutch = require("clutch")

local passed = 0
local failed = 0

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    error(
      (msg or "Assertion failed")
        .. "\n  expected: "
        .. Util.inspect(expected)
        .. "\n  actual:   "
        .. Util.inspect(actual),
      2
    )
  end
end

local function assert_true(val, msg)
  if not val then
    error(msg or "Expected truthy value", 2)
  end
end

local function test(name, fn)
  local ok, err = xpcall(fn, function(e)
    return debug.traceback(tostring(e), 2)
  end)
  if ok then
    passed = passed + 1
    io.stderr:write("  PASS  " .. name .. "\n")
  else
    failed = failed + 1
    io.stderr:write("  FAIL  " .. name .. "\n" .. tostring(err) .. "\n")
  end
end

local tmp_root = "/tmp/clutch_rex_git_test_" .. tostring(os.time()) .. "_" .. tostring(math.random(10000, 99999))
Fs.mkdir_p(tmp_root)

-- Fixture git runs hermetically (see tests/helpers/git.lua).
package.path = root_dir .. "/tests/?.lua;" .. package.path
local TestGit = require("helpers.git")
TestGit.setup(tmp_root)
local Lifecycle = require("helpers.lifecycle")

io.stderr:write("Running clutch.rex git lifecycle tests in " .. _VERSION .. "...\n")

test("git lifecycle: install, build, lockfile, check, update, pin, semver", function()
  local L = Lifecycle.new(tmp_root)
  local repo_a, repo_b = L.repo_a, L.repo_b
  assert_true(L.v10 ~= L.v12)

  clutch.setup(L.spec, L.opts)
  assert_true(not Config.plugins["plug-a"]._.installed)

  -- 1. Install
  local inst = clutch.install()
  assert_eq(#inst.installed, 3, "should install all 3 plugins")
  assert_eq(#inst.failed, 0, "no install failures: " .. Util.inspect(inst.failed))
  assert_eq(L.built(), 1, "build hook should run on install")
  assert_true(Fs.fast_file_exists(L.lock_path), "lockfile should be written")

  local st1 = L.commits(clutch.status())
  assert_eq(st1["plug-ver"], L.v12, "semver ^1.0 should pick v1.2.0 over v2.0.0")
  assert_eq(st1["plug-a"], repo_a.first_commit)

  -- Push new commits & tag
  local a_second, v13 = L.push_updates()

  -- 2. Check updates
  local chk = clutch.check()
  assert_eq(#chk.updates, 2, "should find updates for plug-a and plug-ver")
  assert_eq(#chk.pinned, 1, "plug-b should be reported pinned")

  -- 3. Update
  local upd = clutch.update()
  assert_eq(#upd.updated, 2, "should update plug-a and plug-ver")
  assert_eq(#upd.pinned, 1)
  assert_eq(#upd.failed, 0, "no update failures: " .. Util.inspect(upd.failed))
  assert_eq(L.built(), 2, "build hook should re-run on update")

  local st2 = L.commits(clutch.status())
  assert_eq(st2["plug-a"], a_second)
  assert_eq(st2["plug-b"], repo_b.first_commit, "pinned plugin must stay at first commit")
  assert_eq(st2["plug-ver"], v13, "semver ^1.0 should advance to v1.3.0")
end)

Fs.rm_rf(tmp_root)

io.stderr:write(string.format("\nResults: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  error("clutch.rex git test suite failed (" .. tostring(failed) .. " failure(s))", 0)
end
