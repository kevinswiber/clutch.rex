-- Keep approvals independent of build records, cleanup, reloads and auto-install.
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
local Builds = require("clutch.manage.builds")
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Job = require("clutch.manage.job")
local Manage = require("clutch.manage")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.revision").new("rev_policy")
local eq, check = T.assert_eq, T.assert_true

local F = require("helpers.force").new(T)

T.test("opting in never queues an install at setup or changes the manager itself", function()
  local _, _, reload, opts = T.fixture("deferred")
  opts.install.missing = true
  local called = 0
  F.patched(Job, "install_missing", function()
    return function()
      called = called + 1
      return { started = true }
    end
  end, function()
    local p = reload()
    check(p._.held_back)
  end)
  eq(called, 0)
  local ok, why = require("clutch.manage.me").manageable({})
  eq(ok, false)
  check(why and why:find("revision approval"))
end)

T.test("a failed decision write gives no permission and an unreadable build file cannot block revoke", function()
  local _, p, reload = T.fixture("storage", "echo built > result")
  local pending = T.decide(p, "review", nil, "install")
  local path = Approval.path(p)
  local original = assert(Fs.read_file(path))
  F.patched(Fs, "write_file", function(write)
    return function(file, bytes, options)
      if file == path then
        check(options and options.guard)
        return false, "simulated full disk"
      end
      return write(file, bytes, options)
    end
  end, function()
    T.denied(clutch.revision({ plugin = p.name, action = "approve", token = pending.token }))
  end)
  eq(Fs.read_file(path), original)
  T.denied(clutch.install())
  T.decide(p, "approve", pending.token)
  eq(#clutch.install().installed, 1)
  p = reload()
  local bad = "not JSON"
  assert(Fs.write_file(Builds.path(), bad))
  local saved = T.decide(p, "revoke")
  eq(saved.saved, true)
  eq(Fs.read_file(Builds.path()), bad)
  eq(Approval.check(p, pending.preview.target), false)
  eq(Manage.changes()[1].list, "approval")
end)

T.test("a held metadata supplier leaves its checkout, dependency and unclaimed pins alone", function()
  local repo, p, reload, opts = T.fixture("supplier")
  local first = repo.head()
  local child = T.make_repo("child", "child")
  repo.commit("clutch.lua", 'return { dependencies = { "owner/child" } }\n')
  TestGit.run(T.tmp, { "clone", "-q", repo.url, p.dir })
  local extra = Util.join(opts.root, "child")
  TestGit.run(T.tmp, { "clone", "-q", child.url, extra })
  local pins = { supplier = { commit = first, url = repo.url }, child = { commit = child.head(), url = child.url } }
  assert(Fs.write_file(opts.lockfile, assert(Util.json_encode(pins))))
  p = reload()
  check(Config.spec.incomplete_metadata)
  eq(Config.plugins.child, nil)
  check(clutch.clean().deferred)
  check(Fs.present(extra))
  clutch.install()
  local lock = assert(Util.json_decode(assert(Fs.read_file(opts.lockfile))))
  eq(lock.supplier.commit, first)
  eq(lock.child.commit, pins.child.commit)
  T.grant(p, "current")
  p = reload()
  check(Config.plugins.child)
  check(Config.plugins.child._.held_back)
  check(p._.held_back)
end)

T.finish()
