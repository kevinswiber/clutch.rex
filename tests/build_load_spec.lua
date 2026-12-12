-- dev, dir, and symlinked plugins are never held back; untracked installs are adopted.
-- clutch-test: config-load

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Builds = require("clutch.manage.builds")
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("build_load")
local marks = _G --[[@as table<string, any>]] -- markers set by plugin code that tests load

T.test("dev, dir, and symlinked plugins are never held back; untracked installs are adopted", function()
  local base = Util.join(T.tmp, "exempt")
  local opts = T.options(base)
  local local_repo = T.make_repo("delta", "delta")
  local linked_repo = T.make_repo("eps", "eps")
  local plain = T.make_repo("zeta", "zeta")

  -- A checkout installed before build tracking has no build record.
  local zeta_spec = { url = plain.url, name = "zeta", opts = {}, build = "true" }
  require("helpers.git").run(T.tmp, { "clone", "-q", plain.work, Util.join(opts.root, "zeta") })
  T.load({ zeta_spec }, opts, { "zeta" })
  Fs.mkdir_p(opts.root)
  local link = Util.join(opts.root, "eps")
  require("helpers.host").dir_link(linked_repo.work, link)
  -- Failed records for the local plugins must not matter.
  Fs.write_file(
    Builds.path(),
    assert(Util.json_encode({
      delta = { commit = local_repo.head(), build = "exit 1", ok = false, error = "boom" },
      eps = { commit = linked_repo.head(), build = "exit 1", ok = false, error = "boom" },
    }))
  )

  local spec = {
    { dir = local_repo.work, name = "delta", opts = {}, build = "exit 1" },
    { url = linked_repo.url, name = "eps", opts = {}, build = "exit 1" },
    zeta_spec,
  }
  T.load(spec, opts, { "delta", "eps", "zeta" })
  T.assert_true(Config.plugins.eps._.is_symlink, "eps is a symlink under the root")
  T.assert_true(marks.__delta, "dir plugin loads")
  T.assert_true(marks.__eps, "symlinked plugin loads")
  T.assert_true(marks.__zeta, "plugin with no record loads")

  local res = clutch.build()
  T.assert_eq(#res.built, 0, "nothing is built: " .. Util.inspect(res))
  local rec = T.records(opts).zeta
  T.assert_true(rec and rec.adopted, "the untracked install is adopted on the first operation")
  T.assert_eq(rec.commit, plain.head())

  -- Adopted means tracked: a checkout that moves without a build now needs one.
  local recs = T.records(opts)
  recs.zeta.commit = string.rep("0", 40)
  Fs.write_file(Builds.path(), assert(Util.json_encode(recs)))
  T.load(spec, opts, { "delta", "eps", "zeta" })
  T.assert_eq(marks.__zeta, nil, "held back after the checkout moved")
  T.assert_true(Config.plugins.zeta._.needs_build:find("checkout moved", 1, true), Config.plugins.zeta._.needs_build)
end)

T.finish()
