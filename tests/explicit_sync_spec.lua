-- Sync leaves cleanup for a separate Clean whenever explicit dependencies are enabled.
local script_path = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("\\", "/")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir
  .. "/lua/?.lua;"
  .. root_dir
  .. "/lua/?/init.lua;"
  .. root_dir
  .. "/tests/?.lua;"
  .. package.path

local Fs = require("clutch.core.fs")
local Script = require("clutch.script")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("explicit_sync")

T.test("the Sync removal rule holds with discovery enabled, disabled or given no files", function()
  for _, reader in ipairs({ "enabled", "disabled", "empty" }) do
    for _, explicit in ipairs({ false, true }) do
      local base = Util.join(T.tmp, reader .. tostring(explicit))
      local opts = T.options(base, {
        security = { explicit_dependencies = explicit },
        pkg = { enabled = reader ~= "disabled", files = reader == "empty" and {} or nil },
      })
      local host = { name = "host", dir = Util.join(base, "host"), lazy = true }
      local edit = Util.join(opts.root, "retired", "work.txt")
      local pin = ("a"):rep(40)
      assert(Fs.write_file(Util.join(host.dir, "clutch.lua"), "return {}"))
      assert(Fs.write_file(edit, "edits"))
      assert(Fs.write_file(opts.lockfile, assert(Util.json_encode({ retired = { commit = pin } }))))
      local function entry()
        return assert(Util.json_decode(assert(Fs.read_file(opts.lockfile)))).retired
      end
      clutch.setup({ host }, opts)
      local sync = clutch.sync({ plugins = "host" })
      T.assert_true(not Script.failed("sync", sync), Script.format("sync", sync))
      T.assert_eq(sync.clean.deferred ~= nil, explicit, reader)
      if explicit then
        T.assert_eq(Fs.read_file(edit), "edits")
        T.assert_eq(entry().commit, pin)
        T.assert_true(clutch.clean({ dry_run = true }).deferred)
        clutch.setup({ host }, opts)
        T.assert_eq(clutch.clean({ dry_run = true }).removed[1], "retired")
        T.assert_eq(clutch.clean().removed[1], "retired")
      else
        T.assert_eq(sync.clean.removed[1], "retired")
      end
      T.assert_eq(Fs.read_file(edit), nil)
      T.assert_eq(entry(), nil)
    end
  end
end)

T.finish()
