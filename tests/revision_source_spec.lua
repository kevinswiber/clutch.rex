-- Verify candidate reads and checkout separately during a source change.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir
  .. "/lua/?.lua;"
  .. root_dir
  .. "/lua/?/init.lua;"
  .. root_dir
  .. "/tests/?.lua;"
  .. package.path

local Approval = require("clutch.manage.approval")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.revision").new("rev_source")
local eq, check = T.assert_eq, T.assert_true

local F = require("helpers.force").new(T)

T.test("a partial clone reviews missing blobs only from the configured source, before applying the change", function()
  local repo, _, reload, opts, spec = T.fixture("move")
  TestGit.run(repo.work, { "config", "uploadpack.allowFilter", "true" })
  TestGit.run(repo.work, { "config", "uploadpack.allowAnySHA1InWant", "true" })
  opts.git.filter = true
  local first = repo.commit("build.sh", "echo first\n")
  local p = reload()
  T.install(p)
  local pin = assert(Fs.read_file(opts.lockfile))
  local latest = repo.commit("build.sh", "echo latest\n")
  local oid = TestGit.run(repo.work, { "rev-parse", "HEAD:build.sh" })
  TestGit.run(p.dir, { "fetch", "--filter=blob:none", "origin" })
  local moved = Util.join(T.tmp, "moved")
  assert(Fs.rename(repo.work, moved))
  spec[1].url = "file://" .. moved
  p = reload()
  eq(rawget(_G, "__move"), nil, "the source is part of approval")
  check(not Git.read_objects(p.dir, { "cat-file", "-e", oid }).ok)
  local asked = false
  F.patched(Git, "fetch_objects", function()
    return function(candidate, missing)
      eq(candidate.url, spec[1].url)
      eq(missing[1], oid)
      asked = true
      return false, "simulated unavailable blob"
    end
  end, function()
    local err = T.denied(clutch.revision({ plugin = p.name, action = "review", target = "update" }))
    check(err:find("unavailable", 1, true), err)
  end)
  check(asked)
  check(not assert(Fs.read_file(Approval.path(p))):find("review ", 1, true))
  eq(TestGit.run(p.dir, { "for-each-ref", "refs/clutch/check/" }), "")
  local result = T.decide(p, "review", nil, "update")
  check(result.preview.from_empty)
  check(Util.inspect(result.preview.changes):find("echo latest", 1, true))
  T.denied(clutch.update({ force = true }))
  eq(Git.get_origin(p.dir), repo.url)
  eq(Fs.read_file(opts.lockfile), pin)
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), first)
  T.decide(p, "approve", result.token)
  local update = clutch.update()
  eq(#update.failed, 0, Util.inspect(update))
  eq(Git.get_origin(p.dir), spec[1].url)
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), latest)
end)

T.test("a candidate cannot trigger a filter or restore a deleted review", function()
  local repo, p = T.fixture("smudge")
  T.install(p)
  local original = repo.head()
  TestGit.run(p.dir, { "config", "filter.mark.smudge", "echo ran > .git/smudged && cat" })
  TestGit.run(p.dir, { "config", "filter.mark.required", "true" })
  TestGit.run(p.dir, { "config", "filter.mark.clean", "cat" })
  repo.commit(".gitattributes", "asset.bin filter=mark\n")
  repo.commit("asset.bin", "contents\n")
  local review = T.decide(p, "review", nil, "update")
  local path = Approval.path(p)
  local seen = Util.join(p.dir, ".git", "smudged")
  F.patched(Git, "resolve_target", function(resolve)
    return function(...)
      local target, err = resolve(...)
      assert(os.remove(path))
      return target, err
    end
  end, function()
    T.denied(clutch.revision({ plugin = p.name, action = "approve", token = review.token }))
  end)
  check(not Fs.present(path))
  T.denied(clutch.update())
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), original)
  check(not Fs.present(seen))
  T.grant(p, "update")
  check(not Fs.present(seen))
  local update = clutch.update()
  eq(#update.failed, 0, Util.inspect(update))
  check(Fs.present(seen))
end)

T.finish()
