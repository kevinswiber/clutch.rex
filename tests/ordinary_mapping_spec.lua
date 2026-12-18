-- Ref names can denote the same loose path even when lowercasing them gives different bytes.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Git = require("clutch.manage.git")
local Lock = require("clutch.manage.lock")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("ordinary_mapping")
local F = require("helpers.force").new(T)
local eq = T.assert_eq

local function fixture(name)
  local repo, dir = F.installed(name)
  return repo, dir, Config.plugins[name]
end

T.test("fetch destination shorthand ignores colliding local tags and source types", function()
  local repo, dir, p = fixture("destinations")
  local first = repo.head()
  TestGit.run(dir, { "tag", "mirror" })
  TestGit.run(repo.work, { "tag", "v1" })
  local latest = repo.commit("build.sh", "echo changed\n")
  for _, mapping in ipairs({
    -- Git accepts duplicate shorthand and overlapping full mappings.
    "+main:mirror",
    "+refs/heads/main:refs/remotes/origin/main",
    "+heads/main:refs/remotes/origin/main",
    "+main:mirror",
    "+refs/tags/v1:stable",
    "+main:tags/nightly",
    "+refs/heads/main:heads/second",
    "+main:remotes/upstream/main",
  }) do
    TestGit.run(dir, { "config", "--add", "remote.origin.fetch", mapping })
  end
  local result = clutch.update({ plugins = p.name })
  eq(#result.failed, 0, Util.inspect(result))
  eq(TestGit.run(dir, { "rev-parse", "refs/tags/mirror" }), first)
  eq(TestGit.run(dir, { "rev-parse", "refs/heads/mirror" }), latest)
  eq(TestGit.run(dir, { "rev-parse", "refs/remotes/origin/main" }), latest)
  eq(TestGit.run(dir, { "rev-parse", "refs/heads/stable" }), first)
  eq(TestGit.run(dir, { "rev-parse", "refs/tags/nightly" }), latest)
  eq(TestGit.run(dir, { "rev-parse", "refs/heads/second" }), latest)
  eq(TestGit.run(dir, { "rev-parse", "refs/remotes/upstream/main" }), latest)
end)

T.test("shorthand tag and branch sources can share a path prefix", function()
  local repo, dir, p = fixture("short_sources")
  local release = repo.head()
  TestGit.run(repo.work, { "tag", "release" })
  local upcoming = repo.commit("build.sh", "echo next\n")
  TestGit.run(repo.work, { "branch", "release/next" })
  local latest = repo.commit("build.sh", "echo main\n")
  TestGit.run(dir, { "config", "remote.origin.fetch", "+release:refs/remotes/origin/stable" })
  TestGit.run(dir, { "config", "--add", "remote.origin.fetch", "+release/next:refs/remotes/origin/next" })
  local result = clutch.update({ plugins = p.name })
  eq(#result.failed, 0, Util.inspect(result))
  eq(TestGit.run(dir, { "rev-parse", "refs/remotes/origin/stable" }), release)
  eq(TestGit.run(dir, { "rev-parse", "refs/remotes/origin/next" }), upcoming)
  eq(TestGit.run(dir, { "rev-parse", "refs/tags/release" }), release)
  eq(TestGit.run(dir, { "rev-parse", "HEAD" }), latest)
  eq(assert(Lock.get(p)).commit, latest)
  eq(TestGit.run(dir, { "for-each-ref", "--format=%(refname)", Git.CHECK_ROOT }), "")

  -- The separate fetch for excluded exact sources needs the same isolation.
  -- Plain Git 2.54 fetch --prune origin drops both destinations and keeps the tag.
  TestGit.run(dir, { "config", "--add", "remote.origin.fetch", "^release*" })
  local excluded = clutch.update({ plugins = p.name })
  eq(#excluded.failed, 0, Util.inspect(excluded))
  for _, name in ipairs({ "stable", "next" }) do
    eq(Git.read_objects(dir, { "show-ref", "--verify", "--quiet", "refs/remotes/origin/" .. name }).ok, false)
  end
  eq(TestGit.run(dir, { "rev-parse", "refs/tags/release" }), release)
  eq(TestGit.run(dir, { "for-each-ref", "--format=%(refname)", Git.CHECK_ROOT }), "")
end)

T.test("different sources at the same commit cannot share a tracking destination", function()
  local repo, dir, p = fixture("same_object")
  local first = repo.head()
  local dest = "refs/remotes/origin/r"
  TestGit.run(repo.work, { "tag", "remotes/upstream/release" })
  TestGit.run(repo.work, { "update-ref", "refs/remotes/upstream/release", first })
  repo.commit("build.sh", "echo changed\n")
  for _, from in ipairs({ "remotes/upstream/release", "refs/tags/remotes/upstream/release" }) do
    TestGit.run(dir, { "config", "--add", "remote.origin.fetch", "+" .. from .. ":" .. dest })
  end
  local result = clutch.update({ plugins = p.name })
  eq(#result.failed, 1, Util.inspect(result))
  T.assert_true(result.failed[1].error:find(dest, 1, true), result.failed[1].error)
  T.assert_true(result.failed[1].error:find("refs/tags/remotes/upstream/release", 1, true))
  eq(result.failed[1].error:find(Git.CHECK_ROOT, 1, true), nil)
  eq(TestGit.run(dir, { "rev-parse", "HEAD" }), first)
  eq(Git.read_objects(dir, { "show-ref", "--verify", "--quiet", dest }).ok, false)
  eq(TestGit.run(dir, { "for-each-ref", "--format=%(refname)", Git.CHECK_ROOT }), "")
end)

T.test("Git recognizes a custom source and its shorthand despite a same-named tag", function()
  local repo, dir, p = fixture("custom_alias")
  local first = repo.head()
  local name, dest = "remotes/upstream/release", "refs/remotes/origin/r"
  TestGit.run(repo.work, { "tag", name })
  local latest = repo.commit("build.sh", "echo changed\n")
  TestGit.run(repo.work, { "update-ref", "refs/" .. name, latest })
  for _, from in ipairs({ name, "refs/" .. name }) do
    TestGit.run(dir, { "config", "--add", "remote.origin.fetch", "+" .. from .. ":" .. dest })
  end
  local result = clutch.update({ plugins = p.name })
  eq(#result.failed, 0, Util.inspect(result))
  eq(TestGit.run(dir, { "rev-parse", dest }), latest)
  eq(TestGit.run(dir, { "rev-parse", "refs/tags/" .. name }), first)
  eq(TestGit.run(dir, { "rev-parse", "HEAD" }), latest)
  eq(TestGit.run(dir, { "for-each-ref", "--format=%(refname)", Git.CHECK_ROOT }), "")
end)

T.test("unqualified wildcard destinations fail before fetching or changing files", function()
  local repo, dir, p = fixture("wild_destination")
  local first = repo.head()
  TestGit.run(dir, { "config", "--add", "remote.origin.fetch", "+refs/heads/*:mirror/*" })
  repo.commit("build.sh", "echo changed\n")
  local result = clutch.update({ plugins = p.name })
  eq(#result.failed, 1, Util.inspect(result))
  T.assert_true(result.failed[1].error:find("fully qualified wildcard destination", 1, true))
  eq(TestGit.run(dir, { "rev-parse", "HEAD" }), first)
  eq(TestGit.run(dir, { "rev-parse", "refs/remotes/origin/main" }), first)
end)

local function exact_exclusion(name, from)
  local repo, dir, p = fixture(name)
  TestGit.run(dir, { "config", "remote.origin.fetch", "+" .. from .. ":refs/remotes/origin/main" })
  TestGit.run(dir, { "config", "--add", "remote.origin.fetch", "^refs/heads/main" })
  local latest = repo.commit("build.sh", "echo changed\n")
  local result = clutch.update({ plugins = p.name })
  eq(#result.failed, 0, Util.inspect(result))
  eq(TestGit.run(dir, { "rev-parse", "HEAD" }), latest)
  eq(Git.read_objects(dir, { "show-ref", "--verify", "--quiet", "refs/remotes/origin/main" }).ok, false)
end

T.test("an excluded exact source retains Git pruning while Update advances", function()
  exact_exclusion("exact_exclusion", "refs/heads/main")
end)

T.test("an excluded shorthand source retains Git pruning while Update advances", function()
  exact_exclusion("short_exclusion", "main")
end)

T.test("an excluded namespace shorthand retains Git pruning while Update advances", function()
  exact_exclusion("namespace_exclusion", "heads/main")
end)

T.test("an excluded exact custom source is staged without fetching its excluded siblings", function()
  local repo, dir, p = fixture("custom_excluded")
  local first = repo.head()
  TestGit.run(repo.work, { "update-ref", "refs/pull/1/head", first })
  TestGit.run(dir, { "update-ref", "refs/remotes/origin/pr", first })
  TestGit.run(dir, { "config", "--add", "remote.origin.fetch", "+refs/pull/1/head:refs/remotes/origin/pr" })
  TestGit.run(dir, { "config", "--add", "remote.origin.fetch", "^refs/pull/*" })
  local latest = repo.commit("build.sh", "echo changed\n")
  local sibling = repo.commit("sibling-only", "excluded pull request\n")
  TestGit.run(repo.work, { "update-ref", "refs/pull/2/head", sibling })
  TestGit.run(repo.work, { "update-ref", "refs/heads/main", latest })
  local result = clutch.update({ plugins = p.name })
  eq(#result.failed, 0, Util.inspect(result))
  eq(TestGit.run(dir, { "rev-parse", "HEAD" }), latest)
  eq(Git.read_objects(dir, { "cat-file", "-e", sibling }).ok, false)
  eq(Git.read_objects(dir, { "show-ref", "--verify", "--quiet", "refs/remotes/origin/pr" }).ok, false)
end)

T.finish()
