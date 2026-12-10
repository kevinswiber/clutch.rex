-- Shell loader writers: approve, revoke, and every loader regeneration run under the operation
-- lock, and a revoke can't be overwritten by a regeneration that was already running. Pruning,
-- failed writes, and temp paths are in tests/shell_prune_spec.lua.
--
--   rex config check tests/shell_sync_spec.lua
--   luajit tests/shell_sync_spec.lua
--   lua5.4 tests/shell_sync_spec.lua
--
-- Another process is played by fresh copies of the shell and lock modules (their own lock
-- token and depth), run from hooks around filesystem calls, so interleavings are deterministic.

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Shell = require("clutch.manage.shell")
local clutch = require("clutch")
local T = require("helpers.build").new("shell_sync")

io.stderr:write("Running clutch.rex shell loader concurrency tests in " .. _VERSION .. "...\n")

local assert_eq, assert_true = T.assert_eq, T.assert_true

local Sh = require("helpers.shell").new(T)
local fixture, other_process, patch = Sh.fixture, Sh.other_process, Sh.patch
local sourced, assert_sourced_exist = Sh.sourced, Sh.assert_sourced_exist

T.test("approve, revoke, and sync report busy while another process holds the lock", function()
  fixture("busy")
  assert_true(Shell.approve("shplug"))
  local before = { trust = Fs.read_file(Shell.trust_path()), zsh = Fs.read_file(Shell.loader_path("zsh")) }
  local _, O = other_process()
  assert_true(O.acquire(), "the other process takes the lock")
  local ok, err = Shell.revoke("shplug")
  assert_true(not ok, "revoke must not run concurrently with another operation")
  assert_true(tostring(err):find("Another clutch.rex operation", 1, true), tostring(err))
  local ok2 = Shell.approve("shplug", "zsh")
  assert_true(not ok2, "approve must not either")
  local st = Shell.sync_loaders()
  assert_true(st.busy, "sync reports busy")
  assert_eq(Fs.read_file(Shell.trust_path()), before.trust, "trust unchanged")
  assert_eq(Fs.read_file(Shell.loader_path("zsh")), before.zsh, "loaders unchanged")
  O.release()
  assert_true(Shell.revoke("shplug"), "revoke works once the lock is free")
  assert_eq(#sourced(), 0, "revoked hooks are no longer sourced")
end)

T.test("a revoke can't be overwritten by a regeneration that was already running", function()
  fixture("revoke_race")
  assert_true(Shell.approve("shplug"))
  local S2 = other_process()
  local fired, revoke_ok = false, nil
  -- Process B revokes while process A (an update) is between computing and writing loaders.
  local unpatch = patch(Fs, "write_file", function(orig, path, content)
    if not fired and path == Shell.loader_path("zsh") then
      fired = true
      revoke_ok = S2.revoke("shplug")
    end
    return orig(path, content)
  end)
  local pok, perr = pcall(Shell.sync_loaders)
  unpatch()
  assert_true(pok, tostring(perr))
  assert_true(fired, "the race was staged")
  if revoke_ok then
    assert_eq(#sourced(), 0, "revoke returned, so no loader may source the revoked hooks")
  end
  assert_sourced_exist("after the race")
  assert_true(S2.revoke("shplug"), "revoke runs once A is done")
  assert_eq(#sourced(), 0, "revoked")
end)

T.finish()
