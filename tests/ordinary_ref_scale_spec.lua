-- Ref names can denote the same loose path even when lowercasing them gives different bytes.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Git = require("clutch.manage.git")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("ordinary_ref_scale")
local F = require("helpers.force").new(T)
local eq = T.assert_eq

local function fixture(name)
  local repo, dir = F.installed(name)
  return repo, dir, Config.plugins[name]
end

local function tags(dir, prefix, count)
  local commits = {}
  for i = 1, count do
    commits[#commits + 1] = { files = {}, message = "fixture tag " .. i, tag = prefix .. i }
  end
  return TestGit.import(Util.join(dir, ".git"), commits)
end

T.test("hundreds of excluded and explicitly mapped tags use bounded pattern refspecs", function()
  local repo, dir, p = fixture("many_tags")
  tags(repo.work, "nightly-", 300)
  tags(repo.work, "v", 300)
  local latest = repo.head()
  TestGit.run(repo.work, { "tag", "release" })
  TestGit.run(dir, { "config", "--add", "remote.origin.fetch", "^refs/tags/nightly-*" })
  TestGit.run(dir, { "config", "--add", "remote.origin.fetch", "+refs/tags/v*:refs/tags/v*" })
  local result = clutch.update({ plugins = p.name })
  eq(#result.failed, 0, Util.inspect(result))
  eq(TestGit.run(dir, { "rev-parse", "refs/tags/release" }), latest)
  eq(TestGit.run(dir, { "rev-parse", "refs/tags/v300" }), latest)
  eq(Git.read_objects(dir, { "show-ref", "--verify", "--quiet", "refs/tags/nightly-1" }).ok, false)
end)

T.test("hundreds of existing excluded refs survive pruning without expanded argv", function()
  local repo, dir, p = fixture("many_local_tags")
  local first = repo.head()
  tags(dir, "local-", 300)
  TestGit.run(dir, { "update-ref", "refs/heads/main", first })
  TestGit.run(dir, { "config", "--add", "remote.origin.fetch", "+refs/tags/*:refs/tags/*" })
  TestGit.run(dir, { "config", "--add", "remote.origin.fetch", "^refs/tags/local-*" })
  local latest = repo.commit("build.sh", "echo changed\n")
  TestGit.run(repo.work, { "tag", "release" })
  local saved = TestGit.run(dir, { "rev-parse", "refs/tags/local-300" })
  local result = clutch.update({ plugins = p.name })
  eq(#result.failed, 0, Util.inspect(result))
  eq(TestGit.run(dir, { "rev-parse", "refs/tags/local-300" }), saved)
  eq(TestGit.run(dir, { "rev-parse", "refs/tags/release" }), latest)
end)

T.finish()
