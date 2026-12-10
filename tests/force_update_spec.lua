-- `force=true` updates blocked by a local file (staged with `git add -N`, or untracked) change
-- nothing, tracked edits included. A forced update that succeeds is in
-- tests/force_update_discard_spec.lua. Split from force_paths_spec.lua to keep each file well under
-- Rex's config-load limit.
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

T.finish()
