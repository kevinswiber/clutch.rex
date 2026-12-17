-- A pending decision can change between setup and the first use of a lazy plugin.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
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
local Loader = require("clutch.core.loader")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.revision").new("rev_lazy")
local eq, check = T.assert_eq, T.assert_true

T.test("a previously registered action and a lazy dependent respect a later revocation", function()
  local _, _, reload, _, spec = T.fixture("later")
  local invoked, loaded = false, false
  spec[1].lazy = true
  spec[1].actions = { {
    name = "rev_test",
    run = function()
      invoked = true
    end,
  } }
  spec[2] = {
    name = "depends",
    virtual = true,
    lazy = true,
    dependencies = { "later" },
    config = function()
      loaded = true
    end,
  }
  local p = reload()
  T.install(p)
  p = reload()
  check(not p._.loaded)
  check(not Config.plugins.depends._.held_back)
  local action = p._.registered.actions.rev_test
  T.decide(p, "revoke")
  local ok, err = pcall(action.run, {}, {})
  check(not ok and tostring(err):find("held back", 1, true), tostring(err))
  eq(invoked, false)
  eq(rawget(_G, "__later"), nil)
  Loader.load("depends")
  eq(loaded, false)
  check(Config.plugins.depends._.held_back)
end)

T.test("an active plugin cannot read another module after revocation or an edit", function()
  local repo, p, reload = T.fixture("running")
  repo.commit("lua/running/extra.lua", "_G.__extra = 1\nreturn 1\n")
  T.install(p)
  p = reload()
  eq(rawget(_G, "__running"), true)
  T.decide(p, "revoke")
  check(not pcall(require, "running.extra"))
  eq(rawget(_G, "__extra"), nil)
  T.grant(p, "current")
  p = reload()
  eq(rawget(_G, "__running"), true)
  assert(Fs.write_file(Util.join(p.dir, "lua/running/extra.lua"), "_G.__extra = 2\nreturn 2\n"))
  -- An action runs off the config chunk's stack (decision 24).
  local ok, err = coroutine.resume(coroutine.create(function()
    require("running.extra")
  end))
  check(not ok)
  check(tostring(err):find("Revision approval", 1, true), tostring(err))
  check(tostring(err):find("approved commit", 1, true), tostring(err))
  eq(rawget(_G, "__extra"), nil)
  reload()
  eq(rawget(_G, "__running"), nil)
  local status = clutch.status()
  check(status.plugins[1].revision_hold)
end)

T.finish()
