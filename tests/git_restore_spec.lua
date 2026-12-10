-- git lifecycle tests for clutch.rex, continued: restore from an earlier lockfile after an update,
-- and clean. The install, check, and update steps they build on are asserted in tests/git_spec.lua;
-- split from it to keep each file well under Rex's config-load limit.
--
--   rex config check tests/git_restore_spec.lua
--   luajit tests/git_restore_spec.lua
--   lua5.4 tests/git_restore_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("git_restore")
local Lifecycle = require("helpers.lifecycle")

io.stderr:write("Running clutch.rex git restore and clean tests in " .. _VERSION .. "...\n")

T.test("git lifecycle: restore an earlier lockfile after an update, then clean", function()
  local L = Lifecycle.new(T.tmp)
  clutch.setup(L.spec, L.opts)
  local inst = clutch.install()
  T.assert_eq(#inst.failed, 0, "no install failures: " .. Util.inspect(inst.failed))
  local saved_lock = Fs.read_file(L.lock_path)
  local before = L.commits(clutch.status())

  L.push_updates()
  local upd = clutch.update()
  T.assert_eq(#upd.updated, 2, "update moves plug-a and plug-ver: " .. Util.inspect(upd))
  T.assert_eq(#upd.failed, 0, "no update failures: " .. Util.inspect(upd.failed))

  -- Restore from the lockfile saved after the install
  Fs.write_file(L.lock_path, saved_lock)
  local rest = clutch.restore()
  T.assert_eq(#rest.restored, 2, "should restore plug-a and plug-ver to locked commits")
  T.assert_eq(#rest.failed, 0)
  local after = L.commits(clutch.status())
  for _, name in ipairs({ "plug-a", "plug-b", "plug-ver" }) do
    T.assert_eq(after[name], before[name], name .. " back at its locked commit")
  end

  -- Clean an unmanaged directory (and verify dry_run)
  local orphan = Util.join(L.plug_root, "orphan-plugin")
  Fs.mkdir_p(orphan)
  Fs.write_file(Util.join(orphan, "README.md"), "orphan\n")
  local dry = clutch.clean({ dry_run = true })
  T.assert_eq(#dry.removed, 1)
  T.assert_true(Fs.is_dir(orphan), "dry_run must not delete directory")

  local cln = clutch.clean()
  T.assert_eq(#cln.removed, 1)
  T.assert_true(not Fs.is_dir(orphan), "clean must delete unmanaged directory")
end)

T.finish()
