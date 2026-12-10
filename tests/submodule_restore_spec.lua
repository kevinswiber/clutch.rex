-- A restore whose checkout moved but whose submodule setup failed is reported as a change (so
-- the run reloads) and as a failure, and the next restore retries the submodules.
--
--   tests/run.sh rex tests/submodule_restore_spec.lua
--   luajit tests/submodule_restore_spec.lua
--   lua5.4 tests/submodule_restore_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Script = require("clutch.script")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("submodule_restore")

io.stderr:write("Running clutch.rex submodule restore tests in " .. _VERSION .. "...\n")

T.test("a restore whose submodule setup fails after the checkout moved is a change", function()
  local repo = T.make_repo("rs", "rs")
  local opts = T.options(Util.join(T.tmp, "rs"))
  T.load({ { url = repo.url, name = "rs", opts = {} } }, opts, { "rs" })
  T.assert_eq(#clutch.install({ lockfile = false }).failed, 0)
  local dir = Config.plugins.rs.dir
  Fs.write_file(
    Util.join(repo.work, ".gitmodules"),
    '[submodule "sub"]\n\tpath = sub\n\turl = file://' .. Util.join(T.tmp, "no-such-repo") .. "\n"
  )
  TestGit.run(repo.work, { "update-index", "--add", "--cacheinfo", "160000," .. repo.head() .. ",sub" })
  TestGit.run(repo.work, { "add", ".gitmodules" })
  TestGit.run(repo.work, { "commit", "-q", "-m", "add sub" })
  local locked = repo.head()
  Fs.write_file(opts.lockfile, ('{ "rs": { "branch": "main", "commit": "%s" } }\n'):format(locked))

  local res = clutch.restore()
  T.assert_eq(Git.head_commit(dir), locked, "the checkout moved")
  T.assert_eq(#res.restored, 1, Util.inspect(res))
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(Script.changed("restore", res), "reload")
  T.assert_true(Git.submodules_incomplete(Config.plugins.rs), "marked for the next run")
  res = clutch.restore()
  T.assert_eq(#res.unchanged, 0, Util.inspect(res))
  T.assert_eq(#res.failed, 1, Util.inspect(res))
end)

T.finish()
