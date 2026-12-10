-- Updates never overwrite an ignored file the target starts tracking, with or without `force=true`,
-- and a blocked forced update changes nothing at all. Split from tests/force_spec.lua to keep each
-- file well under Rex's config-load limit.
--
--   tests/run.sh rex tests/force_ignored_spec.lua
--   luajit tests/force_ignored_spec.lua
--   lua5.4 tests/force_ignored_spec.lua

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
local T = require("helpers.build").new("force_ignored")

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

T.test("an update never overwrites an ignored file the target starts tracking", function()
  local repo, dir, file = installed("ig")
  repo.commit(".gitignore", "*.log\n")
  T.assert_eq(#clutch.update().failed, 0)
  local before = Git.head_commit(dir)
  -- Upstream starts tracking a path the user's copy ignores.
  Fs.write_file(Util.join(repo.work, "x.log"), "upstream\n")
  TestGit.run(repo.work, { "add", "-f", "x.log" })
  TestGit.run(repo.work, { "commit", "-q", "-m", "track x.log" })
  Fs.write_file(Util.join(dir, "x.log"), "mine\n")

  local res = clutch.update()
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_eq(Fs.read_file(Util.join(dir, "x.log")), "mine\n", "ignored file not overwritten")
  T.assert_eq(Git.head_commit(dir), before)

  Fs.write_file(file, "return 'edit'\n")
  res = clutch.update({ force = true })
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(res.failed[1].error:find("x.log", 1, true), res.failed[1].error)
  T.assert_eq(Fs.read_file(Util.join(dir, "x.log")), "mine\n", "ignored file not overwritten with force")
  T.assert_eq(Fs.read_file(file), "return 'edit'\n", "a blocked forced update keeps tracked edits")
  T.assert_eq(Git.head_commit(dir), before)

  os.remove(Util.join(dir, "x.log"))
  res = clutch.update({ force = true })
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(Fs.read_file(Util.join(dir, "x.log")), "upstream\n")
end)

T.finish()
