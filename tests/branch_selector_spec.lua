-- Check the same branch before and after Update refreshes the checkout's tracking refs.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Script = require("clutch.script")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("branch_selector")
local eq, check = T.assert_eq, T.assert_true

local function install(name, repo)
  local opts = T.options(Util.join(T.tmp, name))
  T.load({ { name = name, url = repo.url } }, opts, {})
  local result = clutch.install()
  eq(#result.failed, 0, Util.inspect(result.failed))
  return Config.plugins[name]
end

local function preview(p)
  return clutch.check({ plugins = p.name, preview = true })
end

local function no_refs(p)
  eq(TestGit.run(p.dir, { "for-each-ref", "--format=%(refname)", "refs/clutch/check/" }), "")
end

local function mapped_branch(name, branch)
  local repo = T.make_repo(name, name)
  if branch then
    TestGit.run(repo.work, { "checkout", "-q", "-b", branch })
  end
  local p = install(name, repo)
  p.branch = branch
  local selected = branch or "main"
  local other = repo.commit("build.sh", "echo other\n")
  TestGit.run(repo.work, { "branch", "other" })
  local chosen = repo.commit("build.sh", "echo chosen\n")
  local mapping = "+refs/heads/other:refs/remotes/origin/" .. selected
  TestGit.run(p.dir, { "config", "remote.origin.fetch", mapping })

  local built
  p.build = function()
    built = Fs.read_file(Util.join(p.dir, "build.sh"))
  end
  local result = preview(p)
  eq(#result.failed, 0, Util.inspect(result.failed))
  eq(result.preview.target, chosen)
  check(Script.format("check", result):find("+ echo chosen", 1, true))
  eq(built, nil)
  local updated = clutch.update({ plugins = name })
  eq(#updated.failed, 0, Util.inspect(updated.failed))
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), chosen)
  eq(built, "echo chosen\n")
  local lock = assert(Fs.read_file(Config.options.lockfile))
  eq(assert(Util.json_decode(lock))[name].commit, chosen)
  eq(TestGit.run(p.dir, { "config", "remote.origin.fetch" }), mapping)
  eq(TestGit.run(p.dir, { "config", "branch." .. selected .. ".merge" }), "refs/heads/" .. selected)
  eq(TestGit.run(p.dir, { "rev-parse", "refs/remotes/origin/" .. selected }), other)
  no_refs(p)

  -- The mapped tracking ref survives deletion of the real branch.
  TestGit.run(repo.work, { "checkout", "-q", "other" })
  TestGit.run(repo.work, { "branch", "-D", selected })
  built = nil
  eq(#preview(p).failed, 1)
  eq(#clutch.update({ plugins = name }).failed, 1)
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), chosen)
  eq(built, nil)
  eq(Fs.read_file(Config.options.lockfile), lock)
  no_refs(p)
end

T.test("a custom fetch mapping cannot redirect a named branch, its build or pin", function()
  mapped_branch("mapped", "release")
end)

T.test("a custom fetch mapping cannot redirect the inferred default branch", function()
  mapped_branch("inferred")
end)

T.test("an extra pull request mapping preserves branch pruning and tracking", function()
  local repo = T.make_repo("extra", "extra")
  local first = repo.head()
  TestGit.run(repo.work, { "branch", "topic" })
  TestGit.run(repo.work, { "update-ref", "refs/pull/1/head", first })
  local p = install("extra", repo)
  TestGit.run(p.dir, { "config", "--add", "remote.origin.fetch", "+refs/pull/*/head:refs/remotes/origin/pr/*" })
  TestGit.run(p.dir, { "fetch", "-q", "origin" })
  eq(TestGit.run(p.dir, { "rev-parse", "refs/remotes/origin/topic" }), first)
  eq(TestGit.run(p.dir, { "rev-parse", "refs/remotes/origin/pr/1" }), first)

  TestGit.run(repo.work, { "branch", "-D", "topic" })
  TestGit.run(repo.work, { "checkout", "-q", "-b", "topic/next" })
  local chosen = repo.commit("build.sh", "echo next\n")
  p.branch = "topic/next"
  eq(preview(p).preview.target, chosen)
  local updated = clutch.update({ plugins = p.name })
  eq(#updated.failed, 0, Util.inspect(updated.failed))
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), chosen)
  eq(TestGit.run(p.dir, { "rev-parse", "refs/remotes/origin/pr/1" }), first)
  eq(TestGit.run(p.dir, { "rev-parse", "--symbolic-full-name", "@{upstream}" }), "refs/remotes/origin/topic/next")
  no_refs(p)
end)

T.test("a tracking exclusion cannot hide a branch from Update or create an upstream for it", function()
  local repo = T.make_repo("excluded", "excluded")
  local p = install("excluded", repo)
  TestGit.run(p.dir, { "config", "--add", "remote.origin.fetch", "^refs/heads/skip/*" })
  TestGit.run(repo.work, { "checkout", "-q", "-b", "skip/release" })
  local chosen = repo.commit("build.sh", "echo chosen\n")
  p.branch = "skip/release"
  eq(preview(p).preview.target, chosen)
  local updated = clutch.update({ plugins = p.name })
  eq(#updated.failed, 0, Util.inspect(updated.failed))
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), chosen)
  eq(TestGit.run(p.dir, { "for-each-ref", "refs/remotes/origin/skip/" }), "")
  eq(TestGit.run(p.dir, { "for-each-ref", "--format=%(upstream)", "refs/heads/skip/release" }), "")
  no_refs(p)
end)

T.test("importing a tag named origin/main cannot change the inferred branch", function()
  local repo = T.make_repo("shadow", "shadow")
  local p = install("shadow", repo)
  -- Make Git shorten origin/HEAD to remotes/origin/main during Update.
  -- That name also happens to be a real, different branch on the remote.
  repo.commit("build.sh", "echo other\n")
  TestGit.run(repo.work, { "branch", "remotes/origin/main" })
  TestGit.run(repo.work, { "tag", "origin/main" })
  local chosen = repo.commit("build.sh", "echo chosen\n")
  -- Exercise tracking repair with the single-branch clone mapping.
  TestGit.run(p.dir, { "config", "remote.origin.fetch", "+refs/heads/main:refs/remotes/origin/main" })
  TestGit.run(p.dir, { "config", "--unset", "branch.main.merge" })
  eq(preview(p).preview.target, chosen)
  local updated = clutch.update({ plugins = p.name })
  eq(#updated.failed, 0, Util.inspect(updated.failed))
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), chosen)
  eq(TestGit.run(p.dir, { "symbolic-ref", "HEAD" }), "refs/heads/main")
  eq(TestGit.run(p.dir, { "config", "branch.main.merge" }), "refs/heads/main")
  eq(preview(p).preview.target, chosen)
  no_refs(p)
end)

T.test("a fetch cannot change the fallback branch of a detached checkout", function()
  local repo = T.make_repo("detached", "detached")
  TestGit.run(repo.work, { "branch", "-m", "master" })
  local p = install("detached", repo)
  TestGit.run(p.dir, { "checkout", "-q", "--detach" })
  TestGit.run(p.dir, { "remote", "set-head", "origin", "-d" })
  local chosen = repo.commit("build.sh", "echo master\n")
  TestGit.run(repo.work, { "checkout", "-q", "-b", "main" })
  repo.commit("build.sh", "echo new main\n")
  -- With neither symbolic ref available, master is the only local
  -- candidate until Update's fetch creates origin/main.
  eq(preview(p).preview.target, chosen)
  local updated = clutch.update({ plugins = p.name })
  eq(#updated.failed, 0, Util.inspect(updated.failed))
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), chosen)
  eq(TestGit.run(p.dir, { "symbolic-ref", "HEAD" }), "refs/heads/master")
  no_refs(p)
end)

T.finish()
