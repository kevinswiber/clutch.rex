-- A checkout whose submodules aren't set up is held back like an unbuilt plugin: it doesn't load,
-- its build doesn't run (also not in Sync's final build pass), and the run that finally sets up the
-- submodules builds it. Plugins without a build and the on-disk mark are in
-- tests/submodule_mark_spec.lua.
--
--   rex config check tests/submodule_hold_spec.lua
--   luajit tests/submodule_hold_spec.lua
--   lua5.4 tests/submodule_hold_spec.lua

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
local T = require("helpers.build").new("submodule_hold")

io.stderr:write("Running clutch.rex submodule hold-back tests in " .. _VERSION .. "...\n")

local sub = T.make_repo("subsrc", "subsrc")

--- Upstream adds a submodule whose URL can't be cloned.
local function add_broken_submodule(repo)
  Fs.write_file(
    Util.join(repo.work, ".gitmodules"),
    '[submodule "sub"]\n\tpath = sub\n\turl = file://' .. Util.join(T.tmp, "no-such-repo") .. "\n"
  )
  TestGit.run(repo.work, { "update-index", "--add", "--cacheinfo", "160000," .. sub.head() .. ",sub" })
  TestGit.run(repo.work, { "add", ".gitmodules" })
  TestGit.run(repo.work, { "commit", "-q", "-m", "add sub" })
  return repo.head()
end

--- Give the submodule a git directory that has its commit, so setup needs no transport.
local function make_submodule_reachable(dir)
  local modules = Util.join(dir, ".git", "modules", "sub")
  TestGit.run(T.tmp, { "clone", "-q", "--bare", sub.work, modules })
  TestGit.run(T.tmp, { "--git-dir=" .. modules, "config", "core.bare", "false" })
end

T.test("sync doesn't build a plugin whose submodules failed, and a later setup builds it", function()
  local repo = T.make_repo("sb", "sb")
  local opts = T.options(Util.join(T.tmp, "sb"))
  local spec = { { url = repo.url, name = "sb", opts = {}, build = "echo built >> built.txt" } }
  T.load(spec, opts, { "sb" })
  T.assert_eq(#clutch.install().failed, 0)
  local dir = Config.plugins.sb.dir
  local target = add_broken_submodule(repo)

  local res = clutch.sync()
  T.assert_eq(Git.head_commit(dir), target, "the checkout moved")
  T.assert_eq(#res.update.failed, 1, Util.inspect(res.update))
  T.assert_eq(#res.build.built, 0, "no build while submodules are missing: " .. Util.inspect(res.build))
  T.assert_eq(#res.build.failed, 0, "reported once, by the update: " .. Util.inspect(res.build))
  T.assert_true(Git.submodules_incomplete(Config.plugins.sb))
  local rec = T.records(opts).sb
  T.assert_true(rec.commit ~= target or rec.ok ~= true, "no success recorded at the new commit")

  -- An explicit build refuses too.
  local bres = clutch.build({ plugins = { "sb" } })
  T.assert_eq(#bres.built, 0, Util.inspect(bres))
  T.assert_eq(#bres.failed, 1, Util.inspect(bres))
  T.assert_true(bres.failed[1].error:find("submodules", 1, true), bres.failed[1].error)

  -- The config load holds it back.
  T.load(spec, opts, { "sb" })
  T.assert_true(Config.plugins.sb._.held_back ~= nil, "held back")
  T.assert_true(not _G.__sb, "not loaded")
  T.assert_true(T.status_of("sb").held_back, "status says held back")

  make_submodule_reachable(dir)
  res = clutch.update()
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(#res.built, 1, "setting up the submodules builds the plugin: " .. Util.inspect(res))
  T.assert_true(not Git.submodules_incomplete(Config.plugins.sb))
  rec = T.records(opts).sb
  T.assert_eq(rec.commit, target)
  T.assert_eq(rec.ok, true)

  T.load(spec, opts, { "sb" })
  T.assert_eq(Config.plugins.sb._.held_back, nil)
  T.assert_true(_G.__sb, "loaded once submodules are set up")
end)

T.finish()
