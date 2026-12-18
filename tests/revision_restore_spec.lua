-- A pin identifies a target. Only a matching grant lets Restore apply it.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir
  .. "/lua/?.lua;"
  .. root_dir
  .. "/lua/?/init.lua;"
  .. root_dir
  .. "/tests/?.lua;"
  .. package.path

local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.revision").new("rev_restore")
local eq, check = T.assert_eq, T.assert_true

local function pin(opts, p, commit, url)
  assert(Fs.write_file(
    opts.lockfile,
    assert(Util.json_encode({
      [p.name] = { url = url or p.url, commit = commit, branch = "main" },
    }))
  ))
end

T.test("Restore checks the source and commit before forced discard and can reuse an older grant", function()
  local repo, p, _, opts = T.fixture("back", "sh build.sh")
  local first = repo.commit("build.sh", "echo first > result\n")
  T.install(p)
  local second = repo.commit("build.sh", "echo second > result\n")
  T.grant(p, "update")
  eq(#clutch.update().updated, 1)
  local third = repo.commit("build.sh", "echo third > result\n")
  local file = Util.join(p.dir, "build.sh")
  local output = Util.join(p.dir, "result")
  assert(Fs.write_file(file, "echo edited > result\n"))
  pin(opts, p, first, p.url .. "_wrong")
  T.denied(clutch.restore({ force = true }))
  T.denied(clutch.revision({ plugin = p.name, action = "review", target = "restore" }))
  pin(opts, p, third)
  T.denied(clutch.restore({ force = true }))
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), second)
  eq(Fs.read_file(file), "echo edited > result\n")
  eq(Util.trim(assert(Fs.read_file(output))), "second")
  eq(Git.discard_pending(p.dir), nil)
  local review = T.decide(p, "review", nil, "restore")
  eq(review.preview.target, third)
  pin(opts, p, first)
  T.denied(clutch.revision({ plugin = p.name, action = "approve", token = review.token }))
  TestGit.run(p.dir, { "checkout", "--", "build.sh" })
  local result = clutch.restore()
  eq(#result.restored, 1, Util.inspect(result))
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), first)
  eq(Util.trim(assert(Fs.read_file(output))), "first")
end)

T.test("a missing plugin can review and restore a pin that is older than the default branch", function()
  local repo, p, _, opts = T.fixture("missing")
  local first = repo.head()
  repo.commit("later", "unapproved\n")
  pin(opts, p, first)
  T.denied(clutch.restore())
  check(not Fs.present(p.dir))
  local review = T.grant(p, "restore")
  eq(review.preview.target, first)
  eq(review.preview.current, nil)
  check(not Fs.present(p.dir))
  local restored = clutch.restore()
  eq(#restored.failed, 0, Util.inspect(restored))
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), first)
  check(not Fs.present(Util.join(p.dir, "later")))
end)

T.finish()
