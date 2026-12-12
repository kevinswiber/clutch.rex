-- install.missing starts one background build for held-back plugins.
-- clutch-test: config-load

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Builds = require("clutch.manage.builds")
local Fs = require("clutch.core.fs")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local TestGit = require("helpers.git")
local T = require("helpers.build").new("build_auto")

T.test("install.missing starts one background build for held-back plugins", function()
  local base = Util.join(T.tmp, "auto")
  local opts = T.options(base)
  local repo = T.make_repo("eta", "eta")
  local spec = { { url = repo.url, name = "eta", opts = {}, build = "true" } }
  TestGit.run(T.tmp, { "clone", "-q", repo.work, Util.join(opts.root, "eta") })
  T.load(spec, opts, { "eta" })
  local recs = { eta = { commit = repo.head(), build = "true", ok = false, error = "boom" } }
  Fs.write_file(Builds.path(), assert(Util.json_encode(recs)))

  local started = {}
  local saved_backend, saved_find = Process._backend, Process.find_rex_cli
  Process._backend = {
    start = function(argv, launch_opts)
      started[#started + 1] = table.concat(require("helpers.host").launch(argv, launch_opts), " ")
      return { pid = 1 }, nil
    end,
  }
  Process.find_rex_cli = function()
    return "/fake/rex"
  end
  local ok, err = pcall(function()
    local auto = T.options(base, { install = { missing = true } })
    T.load(spec, auto, { "eta" })
    T.assert_eq(#started, 1, "one background run")
    T.assert_true(started[1]:find("cmd=build", 1, true) and started[1]:find("reload=true", 1, true), started[1])
    T.load(spec, auto, { "eta" })
    T.assert_eq(#started, 1, "not again right after (reload loop guard)")
  end)
  Process._backend, Process.find_rex_cli = saved_backend, saved_find
  if not ok then
    error(err, 0)
  end
end)

T.finish()
