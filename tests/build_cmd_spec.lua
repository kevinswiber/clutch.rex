-- Which plugins `cmd=build` builds: only those that need it, those whose build spec changed, and
-- all of them with force. Split from tests/build_spec.lua to keep each file well under Rex's
-- config-load limit.
--
--   rex config check tests/build_cmd_spec.lua
--   luajit tests/build_cmd_spec.lua
--   lua5.4 tests/build_cmd_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Script = require("clutch.script")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("build_cmd")

io.stderr:write("Running clutch.rex build tracking tests in " .. _VERSION .. "...\n")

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
