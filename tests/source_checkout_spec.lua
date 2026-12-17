-- A source change must survive a checkout refusal without changing origin or the pin.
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
local T = require("helpers.build").new("source_checkout")
local eq, check = T.assert_eq, T.assert_true

local F = require("helpers.force").new(T)

local function keeps_pin(locked)
  eq(Fs.read_file(Config.options.lockfile), locked)
  -- A later lockfile rewrite with no knowledge of the failed Update must
  -- not pair one checkout's commit with the other checkout's source.
  eq(clutch.clean().lock_error, nil)
  eq(Fs.read_file(Config.options.lockfile), locked)
end

local function setup(name)
  local old, dir, file = F.installed(name)
  local fork = T.make_repo(name .. "-fork", name)
  fork.commit("build.sh", "echo new\n")
  TestGit.run(fork.work, { "branch", "occupied" })
  local p = Config.plugins[name]
  p.url, p.branch = fork.url, "occupied"
  local sibling = Util.join(T.tmp, name .. "-sibling")
  local function occupy()
    TestGit.run(dir, { "worktree", "add", "-q", "-b", p.branch, sibling, "HEAD" })
  end
  return p, old, fork, file, sibling, occupy
end

local function unchanged(p, old, locked, sibling)
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), old.head())
  eq(Git.get_origin(p.dir), old.url)
  eq(TestGit.run(p.dir, { "rev-parse", "refs/remotes/origin/main" }), old.head())
  eq(TestGit.run(sibling, { "rev-parse", "HEAD" }), old.head())
  eq(Fs.read_file(Config.options.lockfile), locked)
  eq(TestGit.run(p.dir, { "for-each-ref", "refs/clutch/check/" }), "")
end

local function retry(p, fork, force)
  local result = clutch.update({ plugins = p.name, force = force })
  eq(#result.failed, 0, Util.inspect(result.failed))
  eq(Git.get_origin(p.dir), fork.url)
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), fork.head())
  eq(TestGit.run(p.dir, { "rev-parse", "@{upstream}" }), fork.head())
  local pin = assert(Util.json_decode(assert(Fs.read_file(Config.options.lockfile))))[p.name]
  eq(pin.url, fork.url)
  eq(pin.commit, fork.head())
  eq(Git.incomplete_reason(p), nil)
end

T.test("a busy branch stops a source switch before checkout or forced discard", function()
  local p, old, fork, file, sibling, occupy = setup("busy")
  occupy()
  local locked = assert(Fs.read_file(Config.options.lockfile))
  local preview = clutch.check({ plugins = p.name, preview = true })
  eq(preview.preview.target, fork.head())
  for _, force in ipairs({ false, true }) do
    if force then
      assert(Fs.write_file(file, "local edit\n"))
    end
    local update = clutch.update({ plugins = p.name, force = force })
    eq(#update.failed, 1)
    unchanged(p, old, locked, sibling)
    eq(Git.incomplete_reason(p), nil)
    check(update.failed[1].error:find("another worktree", 1, true), update.failed[1].error)
    if force then
      eq(Fs.read_file(file), "local edit\n")
    end
  end
  TestGit.run(sibling, { "checkout", "-q", "--detach" })
  retry(p, fork, true)
end)

T.test("a refused switch never fills a missing branch or origin from the new spec", function()
  local p, old, _, _, _, occupy = setup("detached")
  local locked = assert(Fs.read_file(Config.options.lockfile))
  TestGit.run(p.dir, { "checkout", "-q", "--detach" })
  TestGit.run(p.dir, { "remote", "remove", "origin" })
  occupy()
  eq(#clutch.update({ plugins = p.name }).failed, 1)
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), old.head())
  eq(Git.get_origin(p.dir), nil)
  keeps_pin(locked)
end)

T.test("Git can still refuse after preflight without adopting the new source", function()
  local p, old, fork, _, sibling, occupy = setup("late")
  local locked = assert(Fs.read_file(Config.options.lockfile))
  local raced = false
  F.patched(Git, "exec", function(run)
    return function(args, opts)
      if
        not raced
        and opts
        and opts.cwd == p.dir
        and Util.tbl_contains(args, "checkout")
        and Util.tbl_contains(args, "-B")
      then
        raced = true
        occupy()
      end
      return run(args, opts)
    end
  end, function()
    eq(#clutch.update({ plugins = p.name }).failed, 1)
  end)
  check(raced)
  unchanged(p, old, locked, sibling)
  -- Once dispatched, a checkout that fails always leaves its durable hold.
  eq(Git.incomplete_reason(p), Git.CHECKOUT_INCOMPLETE)
  TestGit.run(sibling, { "checkout", "-q", "--detach" })
  retry(p, fork)
end)

T.test("a failed source write after checkout leaves the old pin and a recoverable hold", function()
  local p, old, fork = setup("write")
  local locked = assert(Fs.read_file(Config.options.lockfile))
  local built = false
  p.build = function()
    built = true
  end
  F.patched(Git, "sync_origin", function()
    return function()
      return false, "could not change origin"
    end
  end, function()
    local update = clutch.update({ plugins = p.name })
    eq(#update.failed, 1)
    eq(update.updated[1].checkout_retry, "plain")
    eq(update.updated[1].submodules_failed, nil)
  end)
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), fork.head())
  eq(Git.get_origin(p.dir), old.url)
  keeps_pin(locked)
  eq(Git.incomplete_reason(p), Git.CHECKOUT_INCOMPLETE)
  eq(built, false)
  retry(p, fork)
  eq(built, true)
end)

T.test("a tracking conflict at the current commit leaves the new source's tags private", function()
  local old, dir = F.installed("conflict")
  local p = Config.plugins.conflict
  local locked = assert(Fs.read_file(Config.options.lockfile))
  -- Keep main at the installed commit, so Update needs no checkout.
  local first = TestGit.run(dir, { "rev-parse", "HEAD" })
  TestGit.run(old.work, { "checkout", "-q", "-b", "other" })
  old.commit("build.sh", "echo other\n")
  TestGit.run(old.work, { "tag", "new-tag" })
  TestGit.run(dir, { "config", "--add", "remote.origin.fetch", "+refs/heads/other:refs/remotes/origin/main" })
  local moved = Util.join(T.tmp, "moved")
  assert(Fs.rename(old.work, moved))
  p.url = "file://" .. moved
  local result = clutch.update({ plugins = p.name })
  eq(#result.failed, 1, Util.inspect(result))
  eq(TestGit.run(dir, { "rev-parse", "HEAD" }), first)
  eq(Git.get_origin(dir), old.url)
  eq(Fs.read_file(Config.options.lockfile), locked)
  eq(TestGit.run(dir, { "for-each-ref", "refs/tags/new-tag" }), "")
  eq(TestGit.run(dir, { "rev-parse", "refs/remotes/origin/main" }), first)
  eq(TestGit.run(dir, { "for-each-ref", "refs/clutch/check/" }), "")
end)

T.test("a Git URL rewrite keeps the configured source in the pin", function()
  local repo, dir = F.installed("alias")
  local p = Config.plugins.alias
  p.url = "file://" .. Util.join(T.tmp, "alias-source")
  TestGit.run(dir, { "config", "url." .. repo.url .. ".insteadOf", p.url })
  TestGit.run(dir, { "remote", "set-url", "origin", p.url })
  eq(Git.get_origin(dir), repo.url)
  eq(clutch.clean().lock_error, nil)
  local lock = assert(Util.json_decode(assert(Fs.read_file(Config.options.lockfile))))
  eq(lock.alias.url, p.url)
  eq(lock.alias.commit, repo.head())
end)

T.finish()
