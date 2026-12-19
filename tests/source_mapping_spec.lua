-- A URL change must respect the same tracking mappings as an ordinary Update.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("source_mapping")
local eq = T.assert_eq

local function install(name)
  local repo = T.make_repo(name, name)
  T.load({ { name = name, url = repo.url } }, T.options(Util.join(T.tmp, name)), {})
  local result = clutch.install()
  eq(#result.failed, 0, Util.inspect(result.failed))
  return repo, Config.plugins[name]
end

local function tracking(p)
  return TestGit.run(p.dir, { "for-each-ref", "--format=%(refname) %(objectname)", "refs/remotes/" })
end

local function update(p, chosen)
  local result = clutch.update({ plugins = p.name })
  eq(#result.failed, 0, Util.inspect(result.failed))
  eq(Git.get_origin(p.dir), p.url)
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), chosen)
  local pin = assert(Util.json_decode(assert(Fs.read_file(Config.options.lockfile))))[p.name]
  eq(pin.url, p.url)
  eq(pin.commit, chosen)
  eq(TestGit.run(p.dir, { "for-each-ref", "refs/clutch/check/" }), "")
end

local function move(repo, p, chosen)
  local moved = Util.join(T.tmp, p.name .. "_new")
  assert(Fs.rename(repo.work, moved))
  p.url = "file://" .. moved
  local before = tracking(p)
  local result = clutch.check({ plugins = p.name, preview = true })
  eq(#result.failed, 0, Util.inspect(result.failed))
  eq(result.preview.target, chosen)
  eq(tracking(p), before)
  eq(Git.get_origin(p.dir), repo.url)
  update(p, chosen)
end

local function pull_requests(p)
  TestGit.run(p.dir, { "config", "--add", "remote.origin.fetch", "+refs/pull/*/head:refs/remotes/origin/pr/*" })
  TestGit.run(p.dir, { "config", "--add", "remote.origin.fetch", "^refs/heads/skip/*" })
end

T.test("moving an unchanged repository preserves pull requests and branch exclusions", function()
  local repo, p = install("unchanged")
  local first = repo.head()
  pull_requests(p)
  TestGit.run(repo.work, { "update-ref", "refs/pull/1/head", first })
  TestGit.run(repo.work, { "branch", "skip/private" })
  update(p, first)
  eq(TestGit.run(p.dir, { "rev-parse", "refs/remotes/origin/pr/1" }), first)
  eq(TestGit.run(p.dir, { "for-each-ref", "refs/remotes/origin/skip/" }), "")
  local before = tracking(p)
  move(repo, p, first)
  eq(tracking(p), before)
  update(p, first)
  eq(tracking(p), before)
end)

T.test("moving a repository leaves unrelated packed refs that differ only in case alone", function()
  local repo, p = install("packed")
  local first = repo.head()
  TestGit.run(p.dir, { "config", "core.ignorecase", "true" })
  -- Packing the first spelling frees the loose path on insensitive volumes.
  for _, name in ipairs({ "V1", "v1" }) do
    TestGit.run(p.dir, { "update-ref", "refs/tags/" .. name, first })
    TestGit.run(p.dir, { "update-ref", "refs/remotes/kept/" .. name, first })
    TestGit.run(p.dir, { "pack-refs", "--all" })
  end
  local function kept()
    local args = { "for-each-ref", "--format=%(refname)", "refs/tags/V1", "refs/tags/v1", "refs/remotes/kept/" }
    return (TestGit.run(p.dir, args):gsub("\r\n", "\n"))
  end
  local before = kept()
  eq(before, "refs/remotes/kept/V1\nrefs/remotes/kept/v1\nrefs/tags/V1\nrefs/tags/v1")
  TestGit.run(repo.work, { "tag", "incoming" })
  move(repo, p, first)
  eq(kept(), before)
  eq(TestGit.run(p.dir, { "rev-parse", "refs/tags/incoming" }), first)
end)

T.test("a source switch refreshes and prunes mapped refs while checking out an excluded branch", function()
  local repo, p = install("changed")
  pull_requests(p)
  local first = repo.head()
  TestGit.run(repo.work, { "update-ref", "refs/pull/1/head", first })
  TestGit.run(repo.work, { "update-ref", "refs/pull/2/head", first })
  update(p, first)
  eq(TestGit.run(p.dir, { "rev-parse", "refs/remotes/origin/pr/2" }), first)

  local latest = repo.commit("build.sh", "echo main\n")
  TestGit.run(p.dir, { "tag", "local-only" })
  TestGit.run(p.dir, { "config", "--add", "remote.origin.fetch", "+refs/tags/*:refs/tags/*" })
  TestGit.run(repo.work, { "update-ref", "refs/pull/1/head", latest })
  TestGit.run(repo.work, { "update-ref", "-d", "refs/pull/2/head" })
  p.branch = "skip/release"
  TestGit.run(repo.work, { "checkout", "-q", "-b", p.branch })
  local chosen = repo.commit("build.sh", "echo chosen\n")
  local built
  p.build = function()
    built = Fs.read_file(Util.join(p.dir, "build.sh"))
  end
  move(repo, p, chosen)
  eq(built, "echo chosen\n")
  eq(TestGit.run(p.dir, { "rev-parse", "refs/tags/local-only" }), first)
  eq(TestGit.run(p.dir, { "rev-parse", "refs/remotes/origin/main" }), latest)
  eq(
    TestGit.run(p.dir, { "for-each-ref", "--format=%(refname) %(objectname)", "refs/remotes/origin/pr/" }),
    "refs/remotes/origin/pr/1 " .. latest
  )
  eq(TestGit.run(p.dir, { "for-each-ref", "refs/remotes/origin/skip/" }), "")
  eq(TestGit.run(p.dir, { "for-each-ref", "--format=%(upstream)", "refs/heads/skip/release" }), "")
end)

T.test("a pull request can supply a tracking ref but cannot authorize a commit", function()
  local repo, p = install("pull")
  local fork = T.make_repo("fork", "pull")
  TestGit.run(fork.work, { "checkout", "-q", "--detach" })
  local unmerged = fork.commit("build.sh", "echo unmerged\n")
  TestGit.run(fork.work, { "update-ref", "refs/pull/1/head", unmerged })
  TestGit.run(fork.work, { "checkout", "-q", "main" })
  local chosen = fork.commit("build.sh", "echo chosen\n")
  local mapping = "+refs/pull/*/head:refs/remotes/origin/pr/*"
  TestGit.run(p.dir, { "config", "remote.origin.fetch", mapping })
  TestGit.run(p.dir, { "config", "--add", "remote.origin.fetch", "+refs/pull/1/head:refs/remotes/origin/main" })
  local before = tracking(p)
  local lock = Fs.read_file(Config.options.lockfile)
  p.url, p.commit = fork.url, unmerged
  eq(#clutch.check({ plugins = p.name, preview = true }).failed, 1)
  local result = clutch.update({ plugins = p.name })
  eq(#result.failed, 1)
  T.assert_true(result.failed[1].error:find("fetched branches or tags", 1, true), result.failed[1].error)
  eq(Git.get_origin(p.dir), repo.url)
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), repo.head())
  eq(tracking(p), before)
  eq(Fs.read_file(Config.options.lockfile), lock)
  eq(TestGit.run(p.dir, { "for-each-ref", "refs/clutch/check/" }), "")
  p.commit = nil
  update(p, chosen)
  eq(TestGit.run(p.dir, { "rev-parse", "refs/remotes/origin/pr/1" }), unmerged)
  eq(TestGit.run(p.dir, { "rev-parse", "refs/remotes/origin/main" }), unmerged)
  eq(TestGit.run(p.dir, { "config", "branch.main.merge" }), "refs/heads/main")
end)

T.test("an origin without a fetch mapping leaves tracking refs alone", function()
  local repo, p = install("unmapped")
  TestGit.run(p.dir, { "config", "--unset-all", "remote.origin.fetch" })
  local before = tracking(p)
  move(repo, p, repo.commit("build.sh", "echo new\n"))
  eq(tracking(p), before)
end)

T.test("a missing origin adds Git's usual tracking alongside inherited mappings", function()
  local repo, p = install("absent")
  TestGit.run(p.dir, { "remote", "remove", "origin" })
  local chosen = repo.commit("build.sh", "echo new\n")
  TestGit.run(repo.work, { "update-ref", "refs/pull/1/head", chosen })
  -- A global mapping survives "remote remove" without defining a local
  -- origin. Restrict this gitconfig to Clutch's calls in the fixture.
  local config = Util.join(T.tmp, "inherited.gitconfig")
  TestGit.run(
    T.tmp,
    { "config", "--file", config, "remote.origin.fetch", "+refs/pull/*/head:refs/remotes/origin/pr/*" }
  )
  require("helpers.force").new(T).patched(Git, "exec", function(exec)
    return function(args, opts)
      if opts and opts.cwd == p.dir then
        opts.env = Util.tbl_deep_extend("force", opts.env or {}, { GIT_CONFIG_GLOBAL = config })
      end
      return exec(args, opts)
    end
  end, function()
    eq(Git.get_origin(p.dir), nil)
    update(p, chosen)
  end)
  eq(TestGit.run(p.dir, { "rev-parse", "refs/remotes/origin/main" }), chosen)
  eq(TestGit.run(p.dir, { "rev-parse", "refs/remotes/origin/pr/1" }), chosen)
  eq(TestGit.run(p.dir, { "rev-parse", "@{upstream}" }), chosen)
end)

local function switch_release(name, tag, branch)
  local _, p = install(name)
  local fork = T.make_repo(name .. "_fork", p.name)
  local release = fork.commit("build.sh", "echo release\n")
  TestGit.run(fork.work, { "tag", "release" })
  local upcoming = fork.commit("build.sh", "echo next\n")
  TestGit.run(fork.work, { "branch", "release/next" })
  local latest = fork.commit("build.sh", "echo main\n")
  local key = "remote.origin.fetch"
  TestGit.run(p.dir, { "config", key, "+" .. tag .. ":refs/remotes/origin/stable" })
  TestGit.run(p.dir, { "config", "--add", key, "+" .. branch .. ":refs/remotes/origin/next" })
  -- Repeated mappings for one source must still agree during the local import.
  TestGit.run(p.dir, { "config", "--add", key, "+" .. tag .. ":refs/remotes/origin/stable" })
  p.url = fork.url
  local built
  p.build = function()
    built = Fs.read_file(Util.join(p.dir, "build.sh"))
  end
  local preview = clutch.check({ plugins = p.name, preview = true })
  eq(preview.preview.target, latest)
  update(p, latest)
  eq(built, "echo main\n")
  eq(TestGit.run(p.dir, { "rev-parse", "refs/remotes/origin/stable" }), release)
  eq(TestGit.run(p.dir, { "rev-parse", "refs/remotes/origin/next" }), upcoming)
  eq(TestGit.run(p.dir, { "rev-parse", "refs/tags/release" }), release)
end

T.test("a switch keeps shorthand tag and branch sources that share a path prefix separate", function()
  switch_release("short_paths", "release", "release/next")
end)

T.test("fully qualified tag and branch sources give the same tracking refs", function()
  switch_release("full_paths", "refs/tags/release", "refs/heads/release/next")
end)

T.test("a shortened source cannot bypass a full branch exclusion during a switch", function()
  local repo, p = install("short")
  local fork = T.make_repo("other", "short")
  local chosen = fork.commit("build.sh", "echo other\n")
  TestGit.run(p.dir, { "config", "remote.origin.fetch", "+main:refs/remotes/origin/main" })
  TestGit.run(p.dir, { "config", "--add", "remote.origin.fetch", "^refs/heads/main" })
  local before = tracking(p)
  local lock = Fs.read_file(Config.options.lockfile)
  p.url = fork.url
  local result = clutch.update({ plugins = p.name })
  eq(#result.failed, 1)
  T.assert_true(result.failed[1].error:find("remote.origin.fetch", 1, true), result.failed[1].error)
  eq(Git.get_origin(p.dir), repo.url)
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), repo.head())
  eq(tracking(p), before)
  eq(Fs.read_file(Config.options.lockfile), lock)
  eq(TestGit.run(p.dir, { "for-each-ref", "refs/clutch/check/" }), "")
  TestGit.run(p.dir, { "config", "--unset-all", "remote.origin.fetch", "heads/main" })
  update(p, chosen)
  eq(TestGit.run(p.dir, { "rev-parse", "refs/remotes/origin/main" }), chosen)
end)

T.finish()
