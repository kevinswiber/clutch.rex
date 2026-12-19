-- A mapped ref and its child can both pass git fetch --dry-run.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Git = require("clutch.manage.git")
local Fs = require("clutch.core.fs")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("tracking_conflict")
local F = require("helpers.force").new(T)
local eq, check = T.assert_eq, T.assert_true

local function fixture(name)
  local old, dir, file = F.installed(name)
  local p = Config.plugins[name]
  local fork = T.make_repo(name .. "_fork", name)
  local first = fork.head()
  local latest = fork.commit("build.sh", "echo new\n")
  TestGit.run(fork.work, { "tag", "incoming" })
  TestGit.run(fork.work, { "update-ref", "refs/pull/1/head", first })
  TestGit.run(dir, { "config", "--add", "remote.origin.fetch", "+refs/pull/*/head:refs/remotes/origin/pr/*" })
  p.url = fork.url
  return p, fork, old, file, latest
end

local function refused(p, old, file, force, expected)
  local err = F.refused_switch(p, old, file, force)
  if expected then
    check(err:find(expected, 1, true), err)
  else
    check(err:lower():find("origin/pr ", 1, true) and err:find("origin/pr/1", 1, true), err)
  end
end

local function conflict(force)
  local p, fork, old, file, latest = fixture(force and "forced" or "plain")
  TestGit.run(fork.work, { "branch", "pr" })
  local preview = clutch.check({ plugins = p.name, preview = true })
  eq(preview.preview.target, latest)
  refused(p, old, file, force)
  if not force then
    TestGit.run(fork.work, { "branch", "-D", "pr" })
    local retry = clutch.update({ plugins = p.name })
    eq(#retry.failed, 0, Util.inspect(retry.failed))
    eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), latest)
    eq(Git.get_origin(p.dir), fork.url)
    eq(TestGit.run(p.dir, { "rev-parse", "refs/tags/incoming" }), latest)
    eq(TestGit.run(p.dir, { "for-each-ref", "refs/clutch/check/" }), "")
  end
end

T.test("conflicting mapped destinations stop a source switch before checkout or publishing tags", function()
  conflict(false)
end)

T.test("conflicting mapped destinations leave tracked edits alone on a forced source switch", function()
  conflict(true)
end)

T.test("shorthand sources still check for conflicting public paths before forced discard", function()
  local p, fork, old, file = fixture("short_conflict")
  TestGit.run(fork.work, { "tag", "release" })
  TestGit.run(fork.work, { "branch", "release/next" })
  local key = "remote.origin.fetch"
  TestGit.run(p.dir, { "config", "--replace-all", key, "+release:refs/remotes/origin/stable" })
  TestGit.run(p.dir, { "config", "--add", key, "+release/next:refs/remotes/origin/stable/next" })
  refused(p, old, file, true, "origin/stable/next")
end)

T.test("a tracking ref due for pruning can give way to a mapped child", function()
  local p, fork, old, _, latest = fixture("pruned")
  TestGit.run(p.dir, { "update-ref", "refs/remotes/origin/pr", old.head() })
  local result = clutch.update({ plugins = p.name })
  eq(#result.failed, 0, Util.inspect(result.failed))
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), latest)
  eq(Git.get_origin(p.dir), fork.url)
  local pull = TestGit.run(fork.work, { "rev-parse", "refs/pull/1/head" })
  eq(TestGit.run(p.dir, { "rev-parse", "refs/remotes/origin/pr/1" }), pull)
  eq(TestGit.run(p.dir, { "for-each-ref", "refs/clutch/check/" }), "")
end)

T.test("an unmapped tracking ref survives pruning and blocks a mapped child", function()
  local p, _, old, file = fixture("kept")
  TestGit.run(p.dir, { "config", "--unset-all", "remote.origin.fetch", "refs/heads/" })
  TestGit.run(p.dir, { "update-ref", "refs/remotes/origin/pr", old.head() })
  refused(p, old, file)
end)

T.test("an excluded parent and a symbolic parent each block a mapped child", function()
  local p, _, old, file = fixture("protected")
  TestGit.run(p.dir, { "update-ref", "refs/remotes/origin/pr", old.head() })
  TestGit.run(p.dir, { "config", "--add", "remote.origin.fetch", "^refs/heads/pr" })
  refused(p, old, file)
  TestGit.run(p.dir, { "config", "--unset-all", "remote.origin.fetch", "heads/pr$" })
  TestGit.run(p.dir, { "symbolic-ref", "refs/remotes/origin/pr", "refs/remotes/origin/main" })
  refused(p, old, file)
end)

T.test("a pruned child and an excluded incoming child leave room for the parent", function()
  local p, fork, old, _, latest = fixture("freed")
  TestGit.run(fork.work, { "branch", "pr" })
  TestGit.run(p.dir, { "update-ref", "refs/remotes/origin/pr/2", old.head() })
  TestGit.run(p.dir, { "config", "--add", "remote.origin.fetch", "^refs/pull/1/head" })
  local result = clutch.update({ plugins = p.name })
  eq(#result.failed, 0, Util.inspect(result.failed))
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), latest)
  eq(Git.get_origin(p.dir), fork.url)
  eq(TestGit.run(p.dir, { "rev-parse", "refs/remotes/origin/pr" }), latest)
  eq(TestGit.run(p.dir, { "for-each-ref", "refs/remotes/origin/pr/" }), "")
end)

T.test("case variants that conflict on disk stop a source switch even at the same commit", function()
  local p, fork, old, file = fixture("folded")
  TestGit.run(p.dir, { "config", "core.ignorecase", "true" })
  TestGit.run(fork.work, { "fetch", "--no-tags", old.url, "HEAD:refs/heads/matching" })
  TestGit.run(fork.work, { "branch", "PR" })
  p.branch = "matching"
  eq(TestGit.run(fork.work, { "rev-parse", "matching" }), TestGit.run(p.dir, { "rev-parse", "HEAD" }))
  if TestGit.run(p.dir, { "rev-parse", "--show-ref-format" }) == "reftable" then
    local result = clutch.update({ plugins = p.name })
    eq(#result.failed, 0, Util.inspect(result.failed))
    eq(TestGit.run(p.dir, { "rev-parse", "refs/remotes/origin/PR" }), fork.head())
    eq(
      TestGit.run(p.dir, { "rev-parse", "refs/remotes/origin/pr/1" }),
      TestGit.run(fork.work, { "rev-parse", "refs/pull/1/head" })
    )
  else
    -- core.ignorecase already establishes ASCII equivalence for file refs.
    -- Replacing just one folded key with its marker makes it order-dependent
    -- on case-sensitive volumes.
    F.patched(Fs, "read_all", function(read)
      return function(path, ...)
        if path:find("/.clutch-paths-", 1, true) then
          return nil, "unexpected ASCII spelling probe", false
        end
        return read(path, ...)
      end
    end, function()
      refused(p, old, file)
    end)
  end
end)

T.test("an incomplete tracking ref list stops before forced discard", function()
  local p, _, old, file = fixture("partial")
  F.patched(Git, "read_objects", function(read)
    return function(dir, args, ...)
      if args[1] == "for-each-ref" and Util.tbl_contains(args, "refs/remotes/") then
        return { ok = true, stdout = "", truncated = true }
      end
      return read(dir, args, ...)
    end
  end, function()
    refused(p, old, file, true, "Could not list tracking refs")
  end)
end)

T.finish()
