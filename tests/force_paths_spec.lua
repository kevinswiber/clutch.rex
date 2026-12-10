-- `force=true` never overwrites or deletes local files, also in the cases a path-by-path comparison
-- misses: a file whose name differs from a tracked one only by case (on a case-insensitive file
-- system), a file staged with `git add -N`, and untracked files in a directory where HEAD has a
-- file. Git itself refuses the checkout, and nothing changes, tracked edits included. A forced
-- update that succeeds discards tracked edits, keeps unrelated untracked files, and saves the edits
-- in refs/clutch/discarded.
--
--   tests/run.sh rex tests/force_paths_spec.lua
--   luajit tests/force_paths_spec.lua
--   lua5.4 tests/force_paths_spec.lua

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
local T = require("helpers.build").new("force_paths")

io.stderr:write("Running clutch.rex force path tests in " .. _VERSION .. "...\n")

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
--- when it clones there).
local function ignorecase(dir)
  local ok, out = pcall(TestGit.run, dir, { "config", "--get", "core.ignorecase" })
  return ok and Util.trim(out or "") == "true"
end

T.test("a forced restore keeps an untracked file whose name differs from a tracked one by case", function()
  local _, dir, file = installed("cs", { ["docs/Guide.txt"] = "upstream\n" })
  if not ignorecase(dir) then
    io.stderr:write("  SKIP  (case-sensitive file system)\n")
    return
  end
  local head = Git.head_commit(dir)
  TestGit.run(dir, { "rm", "-q", "docs/Guide.txt" })
  Fs.mkdir_p(Util.join(dir, "docs"))
  Fs.write_file(Util.join(dir, "docs", "guide.txt"), "mine\n")
  Fs.write_file(file, "return 'edit'\n")
  local res = clutch.restore({ force = true })
  T.assert_eq(Fs.read_file(Util.join(dir, "docs", "guide.txt")), "mine\n", "case-variant file kept")
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_eq(#res.restored, 0, Util.inspect(res))
  T.assert_eq(Fs.read_file(file), "return 'edit'\n", "nothing changed, tracked edits included")
  T.assert_eq(Git.head_commit(dir), head)
end)

T.test("a forced restore keeps an intent-to-add file where HEAD has a file", function()
  local _, dir, file = installed("ita", { ["data"] = "upstream\n" })
  local head = Git.head_commit(dir)
  os.remove(Util.join(dir, "data"))
  Fs.mkdir_p(Util.join(dir, "data"))
  Fs.write_file(Util.join(dir, "data", "new.txt"), "mine\n")
  TestGit.run(dir, { "add", "-N", "data/new.txt" })
  Fs.write_file(file, "return 'edit'\n")
  local res = clutch.restore({ force = true })
  T.assert_eq(Fs.read_file(Util.join(dir, "data", "new.txt")), "mine\n", "intent-to-add file kept")
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(res.failed[1].error:find("data", 1, true), res.failed[1].error)
  T.assert_eq(Fs.read_file(file), "return 'edit'\n", "nothing changed, tracked edits included")
  T.assert_eq(Git.head_commit(dir), head)
  -- Still staged as intent-to-add: the index is left as it was.
  local st = TestGit.run(dir, { "status", "--porcelain" })
  T.assert_true(st:find("A data/new.txt", 1, true), st)
end)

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
  T.assert_eq(Git.incomplete_reason(Config.plugins.ut), nil, "not held back: nothing changed")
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

T.test("the discard ref keeps both the staged and the unstaged version of a file", function()
  local repo, dir, file = installed("both")
  local target = repo.commit("lua/both/extra.lua", "return 1\n")
  Fs.write_file(file, "return 'staged'\n")
  TestGit.run(dir, { "add", "lua/both/init.lua" })
  Fs.write_file(file, "return 'unstaged'\n")
  local res = clutch.update({ force = true })
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(Git.head_commit(dir), target)
  T.assert_eq(TestGit.run(dir, { "show", Git.DISCARDED_REF .. ":lua/both/init.lua" }), "return 'unstaged'")
  T.assert_eq(TestGit.run(dir, { "show", Git.DISCARDED_REF .. "^2:lua/both/init.lua" }), "return 'staged'")
end)

T.finish()
