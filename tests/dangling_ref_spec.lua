-- A symbolic ref with a missing target occupies its path but is absent from for-each-ref.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Git = require("clutch.manage.git")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("dangling_ref")
local F = require("helpers.force").new(T)
local eq, check = T.assert_eq, T.assert_true

local function refused(p, old, file, force, expected)
  local err = F.refused_switch(p, old, file, force)
  check(err:find(expected, 1, true), err)
end

local function fixture(name, extra)
  local old, _, file = F.installed(name, extra)
  local p = Config.plugins[name]
  local fork = T.make_repo(name .. "_fork", name)
  local latest = fork.commit("build.sh", "echo changed\n")
  TestGit.run(fork.work, { "tag", "incoming" })
  p.url, p.branch = fork.url, "main"
  return p, fork, old, file, latest
end

local function dangling(dir, ref, target)
  eq(TestGit.run(dir, { "for-each-ref", "--format=%(refname)", ref }), "")
  eq(TestGit.run(dir, { "symbolic-ref", "-q", "--no-recurse", ref }), target)
end

local function renamed(force)
  local ref, target = "refs/remotes/origin/HEAD", "refs/remotes/origin/main"
  local p, fork, old, file, latest = fixture(force and "forced" or "renamed", { [ref] = "tracked by the plugin\n" })
  TestGit.run(p.dir, { "symbolic-ref", ref, target })
  TestGit.run(old.work, { "branch", "-m", "main", "release" })
  TestGit.run(p.dir, { "fetch", "--prune", "origin" })
  dangling(p.dir, ref, target)
  TestGit.run(fork.work, { "branch", "HEAD/topic" })
  local preview = clutch.check({ plugins = p.name, preview = true })
  eq(preview.preview.target, latest)
  refused(p, old, file, force, "origin/HEAD/topic")
  dangling(p.dir, ref, target)
  if not force then
    TestGit.run(p.dir, { "symbolic-ref", "--delete", ref })
    local result = clutch.update({ plugins = p.name })
    eq(#result.failed, 0, Util.inspect(result.failed))
    eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), latest)
    eq(Git.get_origin(p.dir), fork.url)
    eq(TestGit.run(p.dir, { "rev-parse", "refs/tags/incoming" }), latest)
    eq(TestGit.run(p.dir, { "rev-parse", ref .. "/topic" }), latest)
  end
end

T.test("a dangling origin HEAD after pruning blocks a child before a source switch", function()
  renamed(false)
end)

T.test("a dangling origin HEAD after pruning stops before a forced discard", function()
  renamed(true)
end)

T.test("a dangling tracking descendant blocks its incoming parent", function()
  local p, fork, old, file = fixture("nested")
  local ref, target = "refs/remotes/origin/topic/old/alias", "refs/remotes/origin/gone"
  TestGit.run(p.dir, { "symbolic-ref", ref, target })
  TestGit.run(fork.work, { "branch", "topic" })
  dangling(p.dir, ref, target)
  refused(p, old, file, false, "origin/topic/old/alias")
  dangling(p.dir, ref, target)
end)

T.test("an exact tracking destination cannot write through a dangling symbolic ref", function()
  local p, fork, old, file = fixture("exact")
  local ref, target = "refs/remotes/origin/topic", "refs/remotes/origin/gone"
  TestGit.run(p.dir, { "symbolic-ref", ref, target })
  TestGit.run(fork.work, { "branch", "topic" })
  refused(p, old, file, false, "origin/topic")
  dangling(p.dir, ref, target)
end)

T.test("a dangling tag below an incoming tag stops before checkout", function()
  local p, _, old, file = fixture("tagged")
  local ref, target = "refs/tags/incoming/beta", "refs/tags/gone"
  TestGit.run(p.dir, { "symbolic-ref", ref, target })
  refused(p, old, file, false, "incoming/beta")
  dangling(p.dir, ref, target)
end)

T.test("an unrelated dangling ref survives a successful source switch", function()
  local p, fork, _, _, latest = fixture("unrelated")
  local ref, target = "refs/remotes/origin/stale", "refs/remotes/origin/gone"
  TestGit.run(p.dir, { "symbolic-ref", ref, target })
  local result = clutch.update({ plugins = p.name })
  eq(#result.failed, 0, Util.inspect(result.failed))
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), latest)
  eq(Git.get_origin(p.dir), fork.url)
  dangling(p.dir, ref, target)
end)

T.test("a failed, truncated or misdirected raw ref listing stops before forced discard", function()
  local p, _, old, file = fixture("listing")
  for _, result in ipairs({
    { ok = false },
    { ok = true, truncated = true, stdout = "" },
    { ok = true, stdout = "remotes/origin/main\n" },
  }) do
    F.patched(Git, "exec", function(exec)
      return function(args, opts)
        if args[1] == "replace" then
          eq(table.concat(args, " "), "replace --list --format=short")
          eq(opts.env.GIT_REPLACE_REF_BASE, "refs/")
          eq(opts.env.GIT_NO_REPLACE_OBJECTS, "1")
          eq(opts.env.GIT_ALLOW_PROTOCOL, "")
          return result
        end
        return exec(args, opts)
      end
    end, function()
      refused(p, old, file, true, "Could not check for dangling Git refs")
    end)
  end
  -- The private namespace alone is not evidence of a complete listing.
  F.patched(Git, "exec", function(exec)
    return function(args, opts)
      local res, err = exec(args, opts)
      if args[1] == "replace" then
        res.stdout = res.stdout:gsub("remotes/origin/main[\r\n]+", "")
      end
      return res, err
    end
  end, function()
    refused(p, old, file, true, "tracking ref listings disagree")
  end)
end)

T.finish()
