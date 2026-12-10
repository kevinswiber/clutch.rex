-- Plugin-root state that operations must not lose or misread: check leaving origin alone, and an
-- install interrupted before its build ran. Split from tests/state_spec.lua to keep each file well
-- under Rex's config-load limit.
--
--   tests/run.sh rex tests/state_check_spec.lua
--   luajit tests/state_check_spec.lua
--   lua5.4 tests/state_check_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Util = require("clutch.core.util")
local TestGit = require("helpers.git")
local clutch = require("clutch")
local T = require("helpers.build").new("state_check")

io.stderr:write("Running clutch.rex plugin state tests in " .. _VERSION .. "...\n")

T.test("check resolves against the spec URL without changing origin", function()
  local repo = T.make_repo("chk", "chk")
  local base = Util.join(T.tmp, "check")
  local opts = T.options(base)
  T.load({ { url = repo.url, name = "chk", opts = {} } }, opts, { "chk" })
  T.assert_eq(#clutch.install().failed, 0)
  local dir = Config.plugins.chk.dir

  local fork = Util.join(T.tmp, "fork_chk")
  TestGit.run(T.tmp, { "clone", "-q", repo.url, fork })
  Fs.write_file(Util.join(fork, "f.txt"), "fork\n")
  TestGit.run(fork, { "add", "-A" })
  TestGit.run(fork, { "commit", "-q", "-m", "fork" })
  local fork_head = TestGit.run(fork, { "rev-parse", "HEAD" })

  T.load({ { url = "file://" .. fork, name = "chk", opts = {} } }, opts, { "chk" })
  local res = clutch.check()
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(#res.updates, 1, Util.inspect(res))
  T.assert_eq(res.updates[1].target, fork_head:sub(1, 7))
  T.assert_eq(res.updates[1].behind, 1)
  T.assert_eq(Git.get_origin(dir), repo.url, "origin unchanged")
  T.assert_true(not Git.rev_parse(dir, "refs/remotes/origin/main") or Git.rev_parse(dir, "refs/remotes/origin/main") ~= fork_head,
    "origin's refs untouched")
end)

T.test("an install interrupted before its build ran is not adopted as built", function()
  local repo = T.make_repo("intr", "intr")
  local base = Util.join(T.tmp, "intr")
  local opts = T.options(base)
  local spec = { { url = repo.url, name = "intr", opts = {}, build = "true" } }
  T.load(spec, opts, { "intr" })
  local dir = Config.plugins.intr.dir
  -- Simulate the process dying right after the checkout moved into place.
  local saved = Git.info
  Git.info = function(d)
    if d == dir then
      error("interrupted", 0)
    end
    return saved(d)
  end
  local ok = pcall(clutch.install)
  Git.info = saved
  T.assert_true(not ok, "install was interrupted")
  T.assert_true(Fs.is_dir(dir), "checkout was promoted")

  T.load(spec, opts, { "intr" })
  T.assert_eq(_G.__intr, nil, "held back")
  T.assert_true(Config.plugins.intr._.needs_build ~= nil, "needs a build")
  clutch.status() -- an operation's adopt must not mark it built either
  clutch.clean()
  T.load(spec, opts, { "intr" })
  T.assert_eq(_G.__intr, nil, "still held back after another operation")
  T.assert_eq(#clutch.build().built, 1)
  T.load(spec, opts, { "intr" })
  T.assert_true(_G.__intr, "loads once built")
end)

T.finish()
