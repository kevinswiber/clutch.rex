-- `force=true` updates: a forced update blocked by a local file (staged with `git add -N`, or
-- untracked) changes nothing, tracked edits included; one that succeeds discards tracked edits,
-- keeps unrelated untracked files, and saves the edits in refs/clutch/discarded. Split from
-- force_paths_spec.lua to keep each file well under Rex's config-load limit.
--
--   rex config check tests/force_update_spec.lua
--   luajit tests/force_update_spec.lua
--   lua5.4 tests/force_update_spec.lua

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
local T = require("helpers.build").new("force_update")

io.stderr:write("Running clutch.rex forced update tests in " .. _VERSION .. "...\n")

--- Install a plugin `name` whose repo also tracks `extra` (path -> content).
local function installed(name, extra)
  local repo = T.make_repo(name, name)
  for rel, content in pairs(extra or {}) do
    repo.commit(rel, content)
  end
  local opts = T.options(Util.join(T.tmp, name))
  T.load({ { url = repo.url, name = name, opts = {} } }, opts, { name })
  T.assert_eq(#clutch.install().failed, 0)
  local dir = Config.plugins[name].dir
  return repo, dir, Util.join(dir, "lua", name, "init.lua")
end

--- Whether `dir` is a checkout on a case-insensitive file system (git sets core.ignorecase

T.test("a forced update blocked by an intent-to-add file changes nothing", function()
  local repo, dir, file = installed("itu")
  local before = Git.head_commit(dir)
  repo.commit("added.txt", "upstream\n")
  Fs.write_file(Util.join(dir, "added.txt"), "mine\n")
  TestGit.run(dir, { "add", "-N", "added.txt" })
  Fs.write_file(file, "return 'edit'\n")
  local res = clutch.update({ force = true })
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_eq(Fs.read_file(Util.join(dir, "added.txt")), "mine\n")
  T.assert_eq(Fs.read_file(file), "return 'edit'\n", "tracked edit kept")
  T.assert_eq(Git.head_commit(dir), before)
end)

T.test("a forced update blocked by an untracked file keeps tracked edits", function()
  local repo, dir, file = installed("ut")
  local before = Git.head_commit(dir)
  repo.commit("added.txt", "upstream\n")
  Fs.write_file(Util.join(dir, "added.txt"), "my copy\n")
  Fs.write_file(file, "return 'edit'\n")
  local res = clutch.update({ force = true })
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_eq(Fs.read_file(Util.join(dir, "added.txt")), "my copy\n")
  T.assert_eq(Fs.read_file(file), "return 'edit'\n", "tracked edit kept")
  T.assert_eq(Git.head_commit(dir), before)
end)

T.test("a forced update discards tracked edits, keeps unrelated untracked files, and saves the edits", function()
  local repo, dir, file = installed("ok")
  local target = repo.commit("lua/ok/extra.lua", "return 1\n")
  Fs.write_file(file, "return 'edit'\n")
  Fs.write_file(Util.join(dir, "notes.txt"), "mine\n")
  Fs.write_file(Util.join(dir, "fresh.txt"), "staged\n")
  TestGit.run(dir, { "add", "fresh.txt" })
  local res = clutch.update({ force = true })
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(Git.head_commit(dir), target)
  T.assert_true(Fs.read_file(file) ~= "return 'edit'\n", "tracked edit discarded")
  T.assert_eq(Fs.read_file(Util.join(dir, "notes.txt")), "mine\n")
  T.assert_eq(Fs.read_file(Util.join(dir, "fresh.txt")), "staged\n", "staged new file kept, now untracked")
  T.assert_eq(Util.trim(TestGit.run(dir, { "status", "--porcelain", "--untracked-files=no" })), "")
  -- The discarded edits are kept in a ref.
  local saved = TestGit.run(dir, { "show", Git.DISCARDED_REF .. ":lua/ok/init.lua" })
  T.assert_eq(saved, "return 'edit'")
  T.assert_true(not Fs.exists(Util.join(dir, ".git", "clutch-discard")), "private git dir removed")
end)

T.finish()
