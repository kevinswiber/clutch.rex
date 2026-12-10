-- An update or restore whose checkout moved but whose submodule setup failed is reported as a
-- change (so the run reloads) and as a failure, and the next update or restore finishes the
-- submodules even though HEAD is already at the target. Holding such a checkout back is in
-- tests/submodule_hold_spec.lua.
--
--   tests/run.sh rex tests/submodule_spec.lua
--   luajit tests/submodule_spec.lua
--   lua5.4 tests/submodule_spec.lua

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
local T = require("helpers.build").new("submodule")

io.stderr:write("Running clutch.rex submodule tests in " .. _VERSION .. "...\n")

T.test("a failed submodule setup after the checkout moved is a change, and a retry finishes it", function()
  local sub = T.make_repo("subsrc", "subsrc")
  local repo = T.make_repo("sm", "sm")
  local opts = T.options(Util.join(T.tmp, "sm"))
  T.load({ { url = repo.url, name = "sm", opts = {} } }, opts, { "sm" })
  T.assert_eq(#clutch.install().failed, 0)
  local dir = Config.plugins.sm.dir

  -- Upstream adds a submodule whose URL can't be cloned (whatever the local git allows).
  Fs.write_file(
    Util.join(repo.work, ".gitmodules"),
    '[submodule "sub"]\n\tpath = sub\n\turl = file://' .. Util.join(T.tmp, "no-such-repo") .. "\n"
  )
  TestGit.run(repo.work, { "update-index", "--add", "--cacheinfo", "160000," .. sub.head() .. ",sub" })
  TestGit.run(repo.work, { "add", ".gitmodules" })
  TestGit.run(repo.work, { "commit", "-q", "-m", "add sub" })
  local target = repo.head()

  local res = clutch.update()
  T.assert_eq(Git.head_commit(dir), target, "the checkout moved")
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_eq(#res.updated, 1, Util.inspect(res))
  T.assert_true(Script.changed("update", res), "reload")
  T.assert_true(Script.failed("update", res))

  -- Retrying without a way to fetch the submodule still fails rather than reporting up to date.
  res = clutch.update()
  T.assert_eq(#res.up_to_date, 0, Util.inspect(res))
  T.assert_eq(#res.failed, 1, Util.inspect(res))

  -- Give the submodule a git directory that has its commit, so setup needs no transport.
  local modules = Util.join(dir, ".git", "modules", "sub")
  TestGit.run(T.tmp, { "clone", "-q", "--bare", sub.work, modules })
  TestGit.run(T.tmp, { "--git-dir=" .. modules, "config", "core.bare", "false" })
  res = clutch.update()
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(#res.updated, 1, Util.inspect(res))
  T.assert_true(Fs.fast_file_exists(Util.join(dir, "sub", "lua", "subsrc", "init.lua")), "submodule checked out")

  res = clutch.update()
  T.assert_eq(#res.up_to_date, 1, Util.inspect(res))
end)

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
