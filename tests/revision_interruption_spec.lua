-- Exercise a real pending record, failure and a clean retry.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir
  .. "/lua/?.lua;"
  .. root_dir
  .. "/lua/?/init.lua;"
  .. root_dir
  .. "/tests/?.lua;"
  .. package.path

local Builds = require("clutch.manage.builds")
local Fs = require("clutch.core.fs")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.revision").new("rev_interruption")
local eq, check = T.assert_eq, T.assert_true

local F = require("helpers.force").new(T)
T.test("an interrupted rebuild cannot inherit success for the same commit", function()
  local _, p, reload, opts = T.fixture("interrupted", "echo ran >> built")
  T.install(p)
  p = reload()
  eq(rawget(_G, "__interrupted"), true)
  local before = T.records(opts)[p.name]
  local interrupted = false
  F.patched(Builds, "record", function()
    return function()
      interrupted = true
      error("interrupted before successful record")
    end
  end, function()
    local ok, why = pcall(clutch.build, { plugins = p.name })
    check(not ok and tostring(why):find("interrupted before successful record", 1, true), Util.inspect(why))
  end)
  check(interrupted)
  eq(T.records(opts)[p.name].pending, true)
  p = reload()
  eq(rawget(_G, "__interrupted"), nil)
  check(T.status_of(p.name).needs_build)
  local result = clutch.build()
  eq(#result.built, 1, Util.inspect(result))
  eq(T.records(opts)[p.name].approval, before.approval)
  reload()
  eq(rawget(_G, "__interrupted"), true)
end)

T.test("generated Lua stops the next step and a failed build keeps the plugin held", function()
  local _, p, reload, opts = T.fixture("generated", {
    "test -f clean || echo 'return 1' > generated.lua",
    { "git", "status", "--porcelain" },
    "echo ran > second",
  })
  T.grant(p, "install")
  local result = clutch.install()
  check(T.denied(result):find("Lua"), Util.inspect(result))
  eq(T.records(opts)[p.name].ok, false)
  eq(Fs.present(Util.join(p.dir, "second")), false)
  p = reload()
  eq(rawget(_G, "__generated"), nil)
  T.denied(clutch.build({ plugins = p.name, force = true }))
  assert(os.remove(Util.join(p.dir, "generated.lua")))
  assert(Fs.write_file(Util.join(p.dir, "clean"), "ok\n"))
  eq(#clutch.build().built, 1)
  check(Fs.present(Util.join(p.dir, "second")))
  reload()
  eq(rawget(_G, "__generated"), true)
end)

T.finish()
