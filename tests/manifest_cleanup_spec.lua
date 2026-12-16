-- Switching metadata formats must not strand a helper that only Lua declared.
local script_path = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("\\", "/")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir
  .. "/lua/?.lua;"
  .. root_dir
  .. "/lua/?/init.lua;"
  .. root_dir
  .. "/tests/?.lua;"
  .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Script = require("clutch.script")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("manifest_cleanup")
local eq, yes = T.assert_eq, T.assert_true

T.test("an empty Lua list protects a Lua-only helper through Sync, reload and Clean", function()
  local repo = T.make_repo("helper", "fixture")
  local base = Util.join(T.tmp, "migration")
  local opts = T.options(base)
  local host = { name = "host", dir = Util.join(base, "host"), lazy = true }
  local consumer = { name = "consumer", virtual = true, lazy = true, dependencies = { host } }
  local edit = Util.join(opts.root, "helper", "work.txt")
  local pin = repo.head()
  local function kept()
    eq(Fs.read_file(edit), "local edit")
    local pins = assert(Util.json_decode(assert(Fs.read_file(opts.lockfile))))
    yes(pins.helper and pins.helper.commit == pin, "keep the original helper pin")
  end
  local function reload()
    clutch.setup({ consumer }, opts)
  end
  local lua = ('return { dependencies = { { %q, name = "helper" } } }'):format(repo.url)
  assert(Fs.write_file(Util.join(host.dir, "clutch.lua"), lua))
  reload()
  yes(Config.plugins.helper)
  eq(#clutch.install({ plugins = "helper" }).installed, 1)
  assert(Fs.write_file(edit, "local edit"))
  kept()

  for _, mode in ipairs({ "json", "prefer_json" }) do
    opts.pkg = { format = mode, files = {} }
    for _, explicit in ipairs({ false, true }) do
      opts.security = { explicit_dependencies = explicit }
      reload()
      eq(Config.plugins.helper, nil, "never run an excluded Lua file")
      eq(Config.plugins.host._.held_back ~= nil, explicit)
      eq(Config.plugins.consumer._.held_back ~= nil, explicit)
      yes(clutch.clean({ dry_run = true }).deferred, mode)
      local result = clutch.sync({ plugins = "host" })
      yes(not Script.failed("sync", result), Script.format("sync", result))
      yes(result.clean.deferred)
      kept()
      reload()
      yes(clutch.clean().deferred)
      kept()
    end
  end

  -- A valid manifest takes precedence. Reconsider the unused helper only after reload.
  assert(Fs.write_file(Util.join(host.dir, "clutch.json"), "{}"))
  yes(clutch.clean({ dry_run = true }).deferred)
  reload()
  eq(Config.plugins.host._.held_back, nil)
  eq(Config.plugins.consumer._.held_back, nil)
  eq(clutch.clean({ dry_run = true }).removed[1], "helper")
  kept()
end)

T.test("a Lua-only file appearing after setup stops cleanup under the lock", function()
  local base = Util.join(T.tmp, "late")
  local opts = T.options(base, { pkg = { format = "prefer_json", files = {} } })
  local host = { name = "host", dir = Util.join(base, "host"), lazy = true }
  Fs.mkdir_p(host.dir)
  local edit = Util.join(opts.root, "helper", "work.txt")
  assert(Fs.write_file(edit, "local edit"))
  clutch.setup({ host }, opts)
  eq(clutch.clean({ dry_run = true }).removed[1], "helper")
  assert(Fs.write_file(Util.join(host.dir, "rex-plugin.lua"), 'return { dependencies = { "owner/helper" } }'))
  yes(clutch.clean().deferred)
  eq(Fs.read_file(edit), "local edit")
end)

T.finish()
