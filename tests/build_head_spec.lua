-- head_commit reads HEAD, loose refs, packed refs, and detached HEADs without git.
-- clutch-test: config-load

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Util = require("clutch.core.util")
local TestGit = require("helpers.git")
local T = require("helpers.build").new("build_head")

T.test("head_commit reads HEAD, loose refs, packed refs, and detached HEADs without git", function()
  local repo = T.make_repo("heads", "heads")
  local sha = repo.head()
  T.assert_eq(Git.head_commit(repo.work), sha, "loose ref")
  TestGit.run(repo.work, { "pack-refs", "--all" })
  T.assert_true(not Fs.fast_file_exists(Util.join(repo.work, ".git", "refs", "heads", "main")), "ref was packed")
  T.assert_eq(Git.head_commit(repo.work), sha, "packed ref")
  local second = repo.commit("x.txt", "x\n")
  TestGit.run(repo.work, { "checkout", "-q", "--detach", sha })
  T.assert_eq(Git.head_commit(repo.work), sha, "detached HEAD")
  TestGit.run(repo.work, { "checkout", "-q", "main" })
  T.assert_eq(Git.head_commit(repo.work), second)
  T.assert_eq(Git.head_commit(Util.join(T.tmp, "nowhere")), nil)
end)

T.finish()
