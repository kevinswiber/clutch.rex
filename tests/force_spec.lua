-- `force=true` restores at the same commit discard edits to tracked files but never delete or
-- overwrite untracked or staged new files. Ignored files are in tests/force_ignored_spec.lua.
--
--   rex config check tests/force_spec.lua
--   luajit tests/force_spec.lua
--   lua5.4 tests/force_spec.lua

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
local T = require("helpers.build").new("force")

io.stderr:write("Running clutch.rex force tests in " .. _VERSION .. "...\n")

--- Install a fresh plugin `name` and return its repo, dir, and main file.
local function installed(name)
  local repo = T.make_repo(name, name)
  local opts = T.options(Util.join(T.tmp, name))
  T.load({ { url = repo.url, name = name, opts = {} } }, opts, { name })
  T.assert_eq(#clutch.install().failed, 0)
  local dir = Config.plugins[name].dir
  return repo, dir, Util.join(dir, "lua", name, "init.lua")
end

T.test("a same-commit forced restore keeps a local copy left untracked by a staged deletion", function()
  local _, dir, file = installed("sd")
  local head = Git.head_commit(dir)
  TestGit.run(dir, { "rm", "-q", "--cached", "lua/sd/init.lua" })
  Fs.write_file(file, "return 'my copy'\n")
  local res = clutch.restore({ force = true })
  T.assert_eq(Fs.read_file(file), "return 'my copy'\n", "untracked copy not overwritten")
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(res.failed[1].error:find("lua/sd/init.lua", 1, true), res.failed[1].error)
  T.assert_eq(#res.restored, 0, Util.inspect(res))
  T.assert_eq(Git.head_commit(dir), head)
end)

T.test("a same-commit forced restore keeps a staged new file", function()
  local _, dir, file = installed("sa")
  Fs.write_file(Util.join(dir, "new.txt"), "new\n")
  TestGit.run(dir, { "add", "new.txt" })
  Fs.write_file(file, "return 'edit'\n")
  local res = clutch.restore({ force = true })
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(#res.restored, 1, Util.inspect(res))
  T.assert_eq(Fs.read_file(Util.join(dir, "new.txt")), "new\n", "staged new file kept")
  T.assert_true(Fs.read_file(file) ~= "return 'edit'\n", "tracked edit discarded")
end)

T.finish()
