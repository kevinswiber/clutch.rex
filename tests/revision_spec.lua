-- A revision review can read Git objects. It must not install, build or load them.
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
local T = require("helpers.revision").new("revision")
local eq, check = T.assert_eq, T.assert_true

local fixture, decide = T.fixture, T.decide

T.test("a missing checkout needs review and a separate decision before install", function()
  local repo, p, reload, opts = fixture("first", "echo built > built.txt")
  local tip = repo.commit("clutch.lua", "return { opts = { reviewed = true } }\n")
  local refused = clutch.install()
  eq(#refused.installed, 0, Util.inspect(refused))
  eq(#refused.failed, 1)
  check(not Fs.present(p.dir))
  local review = decide(p, "review", nil, "install")
  eq(review.preview.target, tip)
  eq(review.preview.changes[1].path, "clutch.lua")
  check(review.preview.changes[1].diff)
  check(not Fs.present(p.dir))
  eq(rawget(_G, "__first"), nil)
  check(not Util.inspect(review):find("echo built", 1, true))
  decide(p, "approve", review.token)
  check(not Fs.present(p.dir))
  local install = clutch.install()
  eq(#install.installed, 1, Util.inspect(install))
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), tip)
  eq(Util.trim(assert(Fs.read_file(Util.join(p.dir, "built.txt")))), "built")
  eq(T.records(opts)[p.name].commit, tip)
  p = reload()
  eq(rawget(_G, "__first"), true, p._.held_back)
  eq(Git.incomplete_reason(p), nil)
end)

T.test("an unreviewed, skipped or stale update leaves the approved plugin active", function()
  local repo, p, reload, opts = fixture("active", "sh build.sh")
  local old = repo.commit("build.sh", "echo old > built.txt\n")
  T.install(p)
  local file = Util.join(p.dir, "built.txt")
  local pin = assert(Fs.read_file(opts.lockfile))
  local metadata = "return { opts = { message = 'unreviewed' } }\n"
  repo.commit("clutch.lua", metadata)
  local new = repo.commit("build.sh", "echo new > built.txt\n")
  local fn = type(setfenv) == "function" and type(loadstring) == "function" and "loadstring" or "load"
  local compiled = false
  local F = require("helpers.force").new(T)
  F.patched(_G, fn, function(compile)
    return function(text, ...)
      if text == metadata then
        compiled = true
      end
      return compile(text, ...)
    end
  end, function()
    local review = decide(p, "review", nil, "update")
    eq(review.preview.current, old)
    eq(review.preview.target, new)
    eq(review.preview.changes[1].path, "clutch.lua")
    check(review.preview.changes[1].diff)
    eq(review.preview.changes[2].path, "build.sh")
    p = reload()
    eq(rawget(_G, "__active"), true)
    T.denied(clutch.update())
    decide(p, "skip", review.token)
    T.denied(clutch.revision({ plugin = p.name, action = "approve", token = review.token }))
    T.denied(clutch.sync().update)
    local stale = decide(p, "review", nil, "update")
    repo.commit("other.txt", "drift\n")
    T.denied(clutch.revision({ plugin = p.name, action = "approve", token = stale.token }))
    eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), old)
    eq(Fs.read_file(opts.lockfile), pin)
    eq(Util.trim(assert(Fs.read_file(file))), "old")
    eq(compiled, false)
  end)
  local approved = T.grant(p, "update")
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), old)
  repo.commit("other.txt", "drift after approval\n")
  T.denied(clutch.update())
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), old)
  p.commit = approved.preview.target
  local result = clutch.update()
  eq(#result.updated, 1, Util.inspect(result))
  eq(Util.trim(assert(Fs.read_file(file))), "new")
  eq(T.records(opts).active.commit, approved.preview.target)
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), approved.preview.target)
  p = reload()
  eq(require("clutch.core.spec").resolve_opts(p).message, "unreviewed")
end)

T.test("an unchanged check rechecks HEAD and the grant after fetching", function()
  local repo, p = fixture("recheck")
  local old = repo.head()
  local tip = repo.commit("changed.txt", "new\n")
  T.install(p)
  local F = require("helpers.force").new(T)
  local function interrupt(change)
    F.patched(Git, "check_cleanup", function(cleanup)
      return function(...)
        local ok = cleanup(...)
        change()
        return ok
      end
    end, function()
      local err = T.denied(clutch.revision({ plugin = p.name, action = "review", target = "update" }))
      check(err:find("checkout or approval changed", 1, true), err)
    end)
  end
  interrupt(function()
    TestGit.run(p.dir, { "update-ref", "HEAD", old, tip })
  end)
  TestGit.run(p.dir, { "update-ref", "HEAD", tip, old })
  check(decide(p, "review", nil, "update").preview.up_to_date)
  interrupt(function()
    assert(os.remove(Approval.path(p)))
  end)
end)

T.test("the same commit still needs a full review for Restore or a different source, policy or checkout", function()
  local _, p = fixture("same")
  T.install(p)
  local same = decide(p, "review", nil, "update")
  check(same.preview.up_to_date)
  eq(same.preview.build_status, nil)
  eq(same.token, nil)
  local function full_review(target)
    local result = decide(p, "review", nil, target)
    eq(result.preview.target, same.preview.current)
    check(result.preview.from_empty and result.preview.changes[1] and result.token)
  end
  full_review("restore")
  local submodules = p.submodules
  p.submodules = submodules == false
  full_review("update")
  p.submodules = submodules
  check(decide(p, "review", nil, "update").preview.up_to_date)
  local mark = Util.join(p.dir, ".git", Git.SUBMODULE_MARK)
  assert(Fs.write_file(mark, "unfinished"))
  full_review("update")
  assert(os.remove(mark))
  check(decide(p, "review", nil, "update").preview.up_to_date)
  TestGit.run(p.dir, { "remote", "set-url", "origin", "file:///no-longer-the-source" })
  full_review("update")
end)

T.test("an approval cannot cross a host or silently accept a replacement review", function()
  local _, p, _, opts = fixture("tokens", "echo private-arg")
  local one = decide(p, "review", nil, "install")
  local two = decide(p, "review", nil, "install")
  check(one.token ~= two.token)
  local path = Approval.path(p)
  local disk = assert(Fs.read_file(path))
  check(not disk:find("private-arg", 1, true))
  T.denied(clutch.revision({ plugin = p.name, action = "approve", token = one.token }))
  local elsewhere = Util.join(opts.state_dir, "host2")
  T.Config.options.state_dir = elsewhere
  assert(Fs.write_file(Approval.path(p), disk))
  T.denied(clutch.revision({ plugin = p.name, action = "approve", token = two.token }))
  T.Config.options.state_dir = opts.state_dir
  assert(Fs.write_file(path, disk:sub(1, -3)))
  T.denied(clutch.revision({ plugin = p.name, action = "approve", token = two.token }))
  T.denied(clutch.install())
  decide(p, "revoke")
  check(decide(p, "review", nil, "install").token)
end)

T.finish()
