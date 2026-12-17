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
  T.denied(clutch.build({ plugins = p.name, force = true }))
  eq(Manage.build_plugin(p), false)
  eq(Util.trim(assert(Fs.read_file(path))), "original")
  local review = T.grant(p, "current")
  check(review.preview.changes[1])
  p = reload()
  eq(rawget(_G, "__migrate"), nil, "the pre-approval build cannot activate the plugin")
  check(T.status_of(p.name).needs_build)
  eq(#clutch.build({ plugins = p.name }).built, 1)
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
  eq((assert(Fs.read_file(path)):gsub("\r", "")), "original\noriginal\nother\n")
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
