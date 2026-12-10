-- Build tracking: build records in <state_dir>/builds.json, holding back a plugin whose build
-- failed, and which plugins `cmd=build` builds. See tests/build_load_spec.lua for the rest.
--
--   rex config check tests/build_spec.lua
--   luajit tests/build_spec.lua
--   lua5.4 tests/build_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Git = require("clutch.manage.git")
local Script = require("clutch.script")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("build")

io.stderr:write("Running clutch.rex build tracking tests in " .. _VERSION .. "...\n")

T.test("records builds; a failed build at a new commit holds the plugin back until it builds", function()
  local repo = T.make_repo("alpha", "alpha")
  local base = Util.join(T.tmp, "hold")
  local opts = T.options(base)
  -- The build fails while the repo contains a file named `broken`.
  local spec = { { url = repo.url, name = "alpha", opts = {}, build = "test ! -f broken" } }

  T.load(spec, opts, { "alpha" })
  local inst = clutch.install()
  T.assert_eq(#inst.failed, 0, Util.inspect(inst.failed))
  T.assert_eq(inst.built[1], "alpha")
  local rec = T.records(opts).alpha
  T.assert_true(rec, "record written after install")
  T.assert_eq(rec.commit, repo.head(), "record has the installed commit")
  T.assert_eq(rec.ok, true)
  T.assert_eq(rec.build, "test ! -f broken", "record has the build spec")
  T.assert_true(type(rec.time) == "number")
  T.assert_eq(Git.head_commit(Config.plugins.alpha.dir), Git.info(Config.plugins.alpha.dir).commit)

  T.load(spec, opts, { "alpha" })
  T.assert_true(_G.__alpha, "built plugin loads")
  T.assert_eq(Config.plugins.alpha._.needs_build, nil)

  local bad = repo.commit("broken", "1\n")
  local upd = clutch.update()
  T.assert_eq(#upd.failed, 1, Util.inspect(upd))
  rec = T.records(opts).alpha
  T.assert_eq(rec.commit, bad, "record moves to the new commit")
  T.assert_eq(rec.ok, false)
  T.assert_true(rec.error and rec.error ~= "", "record keeps the error")

  T.load(spec, opts, { "alpha" })
  T.assert_eq(_G.__alpha, nil, "held back: setup() never ran")
  T.assert_true(not Config.plugins.alpha._.loaded, "held back: not loaded")
  T.assert_eq(Config.plugins.alpha._.needs_build, "the last build failed")
  T.assert_true(not pcall(require, "alpha"), "held back: its modules don't load on require")

  local st = T.status_of("alpha")
  T.assert_eq(st.needs_build, "the last build failed")
  T.assert_eq(st.held_back, true)
  T.assert_true(st.build and st.build.error, "status shows the last build error")
  local warned = false
  for _, c in ipairs(clutch.health().checks) do
    if c.label == "alpha" and c.detail:find("needs build", 1, true) then
      warned = true
    end
  end
  T.assert_true(warned, "health warns")
  local ver = clutch.verify()
  T.assert_eq(ver.ok, false, "verify reports the pending build")
  local text = Script.format("status", clutch.status())
  T.assert_true(text:find("not loaded, needs build: the last build failed", 1, true), text)
  text = Script.format("build", clutch.build({ plugins = "nope" }))
  T.assert_true(text:find("nothing to do", 1, true), text)

  -- Fixed upstream: sync updates and builds, and the plugin loads again.
  local good = repo.commit("broken", nil)
  local sync = clutch.sync()
  T.assert_eq(#sync.update.failed, 0, Util.inspect(sync.update.failed))
  T.assert_eq(#sync.build.built, 0, "update built it; sync doesn't build it twice")
  rec = T.records(opts).alpha
  T.assert_eq(rec.commit, good)
  T.assert_eq(rec.ok, true)
  T.assert_eq(rec.error, nil)
  T.load(spec, opts, { "alpha" })
  T.assert_true(_G.__alpha, "loads after a good build")
end)

T.test("cmd=build builds only what needs it; a changed build spec needs a build; force rebuilds all", function()
  local repo_b = T.make_repo("beta", "beta")
  local repo_g = T.make_repo("gamma", "gamma")
  local base = Util.join(T.tmp, "select")
  local opts = T.options(base)
  local counts = { beta = 0, gamma = 0 }
  local function counter(name)
    return function()
      counts[name] = counts[name] + 1
    end
  end
  local spec = {
    { url = repo_b.url, name = "beta", opts = {}, build = counter("beta") },
    { url = repo_g.url, name = "gamma", opts = {}, build = counter("gamma") },
  }
  T.load(spec, opts, { "beta", "gamma" })
  clutch.install()
  T.assert_eq(counts.beta, 1)
  T.assert_eq(counts.gamma, 1)
  T.assert_eq(T.records(opts).gamma.build, "function")

  local res = clutch.build()
  T.assert_eq(#res.built, 0, "nothing needs a build")
  T.assert_eq(#res.up_to_date, 2)
  T.assert_eq(counts.beta + counts.gamma, 2)
  local text = Script.format("build", res)
  T.assert_true(text:find("2 already built for their commit", 1, true), text)

  -- gamma's build step changes: it needs a build and is held back; beta still loads.
  local spec2 = {
    spec[1],
    { url = repo_g.url, name = "gamma", opts = {}, build = { "/bin/sh", "-c", "true" } },
  }
  T.load(spec2, opts, { "beta", "gamma" })
  T.assert_true(_G.__beta, "beta loads")
  T.assert_eq(_G.__gamma, nil, "gamma held back")
  T.assert_eq(Config.plugins.gamma._.needs_build, "the build step changed since the last build")

  res = clutch.build()
  T.assert_eq(table.concat(res.built, ","), "gamma", "builds only gamma")
  T.assert_eq(counts.beta, 1, "beta not rebuilt")
  T.assert_eq(T.records(opts).gamma.build, 'argv: "/bin/sh" "-c" "true"')
  T.load(spec2, opts, { "beta", "gamma" })
  T.assert_true(_G.__gamma, "gamma loads after its build")

  res = clutch.build({ force = true })
  T.assert_eq(#res.built, 2, "force rebuilds every plugin with a build")
  T.assert_eq(counts.beta, 2)

  res = clutch.build({ plugins = "beta" })
  T.assert_eq(table.concat(res.built, ","), "beta", "naming a plugin builds it")
  T.assert_eq(counts.beta, 3)
end)


T.finish()
