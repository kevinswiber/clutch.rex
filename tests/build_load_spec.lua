-- Build tracking at config load: reading the checked-out commit without git, exempt plugins,
-- adopting installs made before build tracking, and install.missing starting a build.
--
-- clutch-test: config-load (tests/run.sh runs this file with `rex config check`; see AGENTS.md)
--
--   rex config check tests/build_load_spec.lua
--   luajit tests/build_load_spec.lua
--   lua5.4 tests/build_load_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Builds = require("clutch.manage.builds")
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local TestGit = require("helpers.git")
local clutch = require("clutch")
local T = require("helpers.build").new("build_load")
local marks = _G --[[@as table<string, any>]] -- markers set by plugin code that tests load

io.stderr:write("Running clutch.rex build tracking (load) tests in " .. _VERSION .. "...\n")

T.test("head_commit reads HEAD, loose refs, packed refs, and detached HEADs without git", function()
  local repo = T.make_repo("heads", "heads")
  local sha = repo.head()
  T.assert_eq(Git.head_commit(repo.work), sha, "loose ref")
  TestGit.run(repo.work, { "pack-refs", "--all" })
  T.assert_true(not Fs.fast_file_exists(Util.join(repo.work, ".git", "refs", "heads", "main")), "ref was packed")
  T.assert_eq(Git.head_commit(repo.work), sha, "packed ref")
  local second = repo.commit("x.txt", "x\n")
  TestGit.run(repo.work, { "checkout", "-q", "--detach", sha })
  T.assert_eq(Git.head_commit(repo.work), sha, "detached HEAD")
  TestGit.run(repo.work, { "checkout", "-q", "main" })
  T.assert_eq(Git.head_commit(repo.work), second)
  T.assert_eq(Git.head_commit(Util.join(T.tmp, "nowhere")), nil)
end)

T.test("dev, dir, and symlinked plugins are never held back; untracked installs are adopted", function()
  local base = Util.join(T.tmp, "exempt")
  local opts = T.options(base)
  local local_repo = T.make_repo("delta", "delta")
  local linked_repo = T.make_repo("eps", "eps")
  local plain = T.make_repo("zeta", "zeta")

  -- zeta is installed with a build, then its record is deleted: as if installed before tracking.
  local zeta_spec = { url = plain.url, name = "zeta", opts = {}, build = "true" }
  T.load({ zeta_spec }, opts, { "zeta" })
  clutch.install()
  os.remove(Builds.path())

  Fs.mkdir_p(opts.root)
  local link = Util.join(opts.root, "eps")
  Process.exec({ "/bin/ln", "-s", linked_repo.work, link }, { timeout = 5 })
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

T.test("install.missing starts one background build for held-back plugins", function()
  local base = Util.join(T.tmp, "auto")
  local opts = T.options(base)
  local repo = T.make_repo("eta", "eta")
  local spec = { { url = repo.url, name = "eta", opts = {}, build = "true" } }
  T.load(spec, opts, { "eta" })
  clutch.install()
  local recs = T.records(opts)
  recs.eta.ok = false
  Fs.write_file(Builds.path(), assert(Util.json_encode(recs)))

  local started = {}
  local saved_backend, saved_find = Process._backend, Process.find_rex_cli
  Process._backend = {
    start = function(argv)
      started[#started + 1] = table.concat(argv, " ")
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
