-- A successful build belongs to exactly the reviewed command and commit.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir
  .. "/lua/?.lua;"
  .. root_dir
  .. "/lua/?/init.lua;"
  .. root_dir
  .. "/tests/?.lua;"
  .. package.path

local Builds = require("clutch.manage.builds")
local Fs = require("clutch.core.fs")
local Manage = require("clutch.manage")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.revision").new("rev_build")
local eq, check = T.assert_eq, T.assert_true

T.test("an existing install gets no implicit grant or adopted success", function()
  local _, _, reload, opts, spec = T.fixture("migrate", "echo original >> count")
  opts.security.require_revision_approval = false
  local p = reload()
  eq(#clutch.install().installed, 1)
  local path = Util.join(p.dir, "count")
  eq(Util.trim(assert(Fs.read_file(path))), "original")
  opts.security.require_revision_approval = true
  p = reload()
  eq(rawget(_G, "__migrate"), nil)
  check(p._.held_back)
  check(T.status_of(p.name).revision_hold)
  check(T.status_of(p.name).needs_approval)
  T.denied(clutch.build({ plugins = p.name, force = true }))
  eq(Manage.build_plugin(p), false)
  eq(Util.trim(assert(Fs.read_file(path))), "original")
  local review = T.grant(p, "current")
  check(review.preview.changes[1])
  p = reload()
  eq(rawget(_G, "__migrate"), nil, "the pre-approval build cannot activate the plugin")
  check(T.status_of(p.name).needs_build)
  eq(#clutch.build().built, 1, "global Build finds the pending approved revision")
  p = reload()
  eq(rawget(_G, "__migrate"), true)
  local record = T.records(opts)[p.name]
  eq(record.build, nil)
  check(record.approval)
  spec[1].build = "echo changed >> count"
  p = reload()
  T.denied(clutch.build({ plugins = p.name }))
  eq(rawget(_G, "__migrate"), nil)
  eq((assert(Fs.read_file(path)):gsub("\r", "")), "original\noriginal\n")
  local pending = T.decide(p, "review", nil, "current")
  spec[1].build = "echo other >> count"
  p = reload()
  T.denied(clutch.revision({ plugin = p.name, action = "approve", token = pending.token }))
  T.grant(p, "current")
  eq(#clutch.build().built, 1)
  check(T.records(opts)[p.name].approval ~= record.approval)
  -- Both commands have a grant at the same commit. A stale Build button
  -- still cannot run the other command, even when that one is pending.
  spec[1].build = "echo original >> count"
  p = reload()
  local current = T.status_of(p.name)
  eq(current.revision_grant, record.approval)
  check(current.has_build and current.needs_build)
  local build =
    { plugin = p.name, action = "build", site = clutch.status().review_site, grant = T.records(opts)[p.name].approval }
  T.denied(clutch.revision(build))
  eq((assert(Fs.read_file(path)):gsub("\r", "")), "original\noriginal\nother\n")
  build.grant = current.revision_grant
  eq(#clutch.revision(build).built, 1)
  eq(#clutch.revision(build).up_to_date, 1, "no repeated build after another job succeeded")
  eq((assert(Fs.read_file(path)):gsub("\r", "")), "original\noriginal\nother\noriginal\n")
  build.site = "reconfigured"
  T.denied(clutch.revision(build))
  opts.security.require_revision_approval = false
  reload()
  T.denied(clutch.revision(build))
end)

T.test("quiet build failures identify the step without saving the approved command", function()
  local repo, p, reload, opts = T.fixture("quiet", "exit 7 # private-argument")
  TestGit.run(T.tmp, { "clone", "-q", repo.url, p.dir })
  p = reload()
  T.grant(p, "current")
  local res = clutch.revision({ plugin = p.name, action = "build", grant = T.status_of(p.name).revision_grant })
  local err = T.denied(res)
  check(err:find("step 1") and err:find("exit status 7"), err)
  check(not require("clutch.script").format("revision", res):find("private-argument", 1, true))
  check(not Util.inspect(T.records(opts)[p.name]):find("private-argument", 1, true))
end)

T.test("argv, shell text and opaque callbacks cannot share permission", function()
  local _, p, reload, _, spec = T.fixture("typed", { "git", "--version" })
  T.install(p)
  local description = Builds.fingerprint(p.build)
  spec[1].build = description
  p = reload()
  eq(Builds.fingerprint(p.build), description)
  eq(rawget(_G, "__typed"), nil)
  check(T.denied(clutch.build({ force = true })):find("approval"))
  local called = false
  local function callback()
    called = true
  end
  for _, value in ipairs({ callback, { "echo noop", callback } }) do
    spec[1].build = value
    p = reload()
    check(T.denied(clutch.revision({ plugin = p.name, action = "review", target = "current" })):find("callbacks"))
    T.denied(clutch.build({ plugins = p.name }))
    eq(called, false)
  end
end)

T.test("turning approval off recognizes the same typed build without retaining its text", function()
  local _, p, reload, opts, spec = T.fixture("rollback", { "git", "--version" })
  T.install(p)
  opts.security.require_revision_approval = false
  p = reload()
  eq(rawget(_G, "__rollback"), true)
  eq(Builds.needs_build(p), nil)
  local record = T.records(opts)[p.name]
  eq(record.build, nil)
  check(record.build_id)
  spec[1].build = Builds.fingerprint(p.build)
  p = reload()
  eq(rawget(_G, "__rollback"), nil)
  eq(Builds.needs_build(p), Builds.STEP_CHANGED)
end)

T.test("a tracked build script hidden from Git status cannot run or activate", function()
  local repo, p, reload = T.fixture("hidden", "sh build.sh")
  repo.commit("build.sh", "echo original > ran\n")
  T.install(p)
  for _, flag in ipairs({ "assume-unchanged", "skip-worktree" }) do
    TestGit.run(p.dir, { "update-index", "--" .. flag, "build.sh" })
    assert(Fs.write_file(Util.join(p.dir, "build.sh"), "echo changed > ran\n"))
    eq(TestGit.run(p.dir, { "status", "--porcelain", "-uno" }), "")
    local why = T.denied(clutch.build({ plugins = p.name, force = true }))
    check(why:find(flag, 1, true), why)
    eq(Util.trim(assert(Fs.read_file(Util.join(p.dir, "ran")))), "original")
    p = reload()
    check(p._.held_back)
    eq(rawget(_G, "__hidden"), nil)
    TestGit.run(p.dir, { "update-index", "--no-" .. flag, "build.sh" })
    TestGit.run(p.dir, { "checkout", "--", "build.sh" })
    p = reload()
    eq(rawget(_G, "__hidden"), true)
  end
end)

T.finish()
