-- A checkout whose submodules aren't set up is held back like an unbuilt plugin: it doesn't load,
-- with or without a build, its build doesn't run (also not in Sync's final build pass), and the run
-- that finally sets up the submodules builds it. The mark goes on disk before the checkout that can
-- move HEAD, and a mark that can't be written stops the checkout.
--
--   tests/run.sh rex tests/submodule_hold_spec.lua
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
local marks = _G --[[@as table<string, any>]] -- markers set by plugin code that tests load

io.stderr:write("Running clutch.rex submodule hold-back tests in " .. _VERSION .. "...\n")

local sub = T.make_repo("subsrc", "subsrc")

--- Upstream adds a submodule whose URL can't be cloned. Its gitlink names `commit`, by default
--- `sub`'s HEAD. When nothing fetches it, it can name any commit, such as the repo's own HEAD.
local function add_broken_submodule(repo, commit)
  Fs.write_file(
    Util.join(repo.work, ".gitmodules"),
    '[submodule "sub"]\n\tpath = sub\n\turl = file://' .. Util.join(T.tmp, "no-such-repo") .. "\n"
  )
  TestGit.run(repo.work, { "update-index", "--add", "--cacheinfo", "160000," .. (commit or sub.head()) .. ",sub" })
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
  T.assert_true(not marks.__sb, "not loaded")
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
  T.assert_true(marks.__sb, "loaded once submodules are set up")
end)

T.test("a plugin without a build whose submodules failed doesn't load", function()
  local repo = T.make_repo("nb", "nb")
  local opts = T.options(Util.join(T.tmp, "nb"))
  local spec = { { url = repo.url, name = "nb", opts = {} } }
  T.load(spec, opts, { "nb" })
  T.assert_eq(#clutch.install().failed, 0)
  add_broken_submodule(repo, repo.head())
  T.assert_eq(#clutch.update().failed, 1)
  T.load(spec, opts, { "nb" })
  T.assert_true(not marks.__nb, "not loaded")
  -- Not even through require().
  local ok = pcall(require, "nb")
  T.assert_true(not ok, "require() doesn't load a held-back plugin")
end)

T.test("the mark is on disk before the checkout moves HEAD, and an unwritable mark stops it", function()
  local repo = T.make_repo("mk", "mk")
  local opts = T.options(Util.join(T.tmp, "mk"))
  local spec = { { url = repo.url, name = "mk", opts = {} } }
  T.load(spec, opts, { "mk" })
  T.assert_eq(#clutch.install().failed, 0)
  local plugin = Config.plugins.mk
  local dir = plugin.dir
  local before = Git.head_commit(dir)
  local target = repo.commit("lua/mk/extra.lua", "return 1\n")

  local mark = Util.join(dir, ".git", Git.SUBMODULE_MARK)
  local seen
  local exec = Git.exec
  Git.exec = function(args, o)
    if args[1] == "checkout" and o and o.cwd == dir then
      seen = Fs.fast_file_exists(mark)
    end
    return exec(args, o)
  end
  local ok, res = pcall(clutch.update)
  Git.exec = exec
  T.assert_true(ok, tostring(res))
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(seen, true, "mark written before the checkout")
  T.assert_true(not Fs.fast_file_exists(mark), "mark removed once done")
  T.assert_eq(Git.head_commit(dir), target)

  -- A mark that can't be written stops the checkout: nothing moves.
  TestGit.run(dir, { "checkout", "-q", "--detach", before })
  local write_file = Fs.write_file
  Fs.write_file = function(path, content)
    if path == mark then
      return false, "injected failure"
    end
    return write_file(path, content)
  end
  ok, res = pcall(clutch.update)
  Fs.write_file = write_file
  T.assert_true(ok, tostring(res))
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(res.failed[1].error:find("injected failure", 1, true), res.failed[1].error)
  T.assert_eq(#res.updated, 0, Util.inspect(res))
  T.assert_eq(Git.head_commit(dir), before, "HEAD didn't move")
  T.assert_true(not Fs.exists(mark), "no mark")
end)

T.test("a lazy plugin marked after the config load doesn't load on require()", function()
  local repo = T.make_repo("lz", "lz")
  local opts = T.options(Util.join(T.tmp, "lz"))
  local spec = { { url = repo.url, name = "lz", lazy = true, opts = {} } }
  T.load(spec, opts, { "lz" })
  T.assert_eq(#clutch.install().failed, 0)
  T.load(spec, opts, { "lz" })
  T.assert_eq(Config.plugins.lz._.held_back, nil)
  -- A run starts changing the checkout after the config loaded.
  Fs.write_file(Util.join(Config.plugins.lz.dir, ".git", Git.SUBMODULE_MARK), "x\n")
  local ok = pcall(require, "lz")
  T.assert_true(not ok, "require() checks the mark on disk")
  T.assert_true(not marks.__lz, "not loaded")
  T.assert_eq(Config.plugins.lz._.held_back, Git.SUBMODULES_INCOMPLETE)
end)

T.test("a loaded plugin reads no new module once its checkout is marked", function()
  local repo = T.make_repo("ea", "ea")
  repo.commit("lua/ea/later.lua", "_G.__ea_later = true\nreturn {}\n")
  local opts = T.options(Util.join(T.tmp, "ea"))
  local spec = { { url = repo.url, name = "ea", opts = {} } }
  T.load(spec, opts, { "ea" })
  T.assert_eq(#clutch.install().failed, 0)
  package.loaded["ea.later"] = nil
  T.load(spec, opts, { "ea" })
  T.assert_true(marks.__ea, "loaded eagerly")
  Fs.write_file(Util.join(Config.plugins.ea.dir, ".git", Git.SUBMODULE_MARK), "x\n")
  T.assert_eq(Git.incomplete_reason(Config.plugins.ea), Git.SUBMODULES_INCOMPLETE)
  local ok, err = pcall(require, "ea.later")
  T.assert_true(not ok, "require() of a new module checks the mark on disk")
  T.assert_true(tostring(err):find(Git.SUBMODULES_INCOMPLETE, 1, true), tostring(err))
  T.assert_eq(marks.__ea_later, nil, "the module didn't run")
  T.assert_eq(Config.plugins.ea._.held_back, Git.SUBMODULES_INCOMPLETE)
  -- A module read before the mark is still cached.
  T.assert_true(require("ea") ~= nil)
end)

T.test("a mark written while a plugin loads stops the rest of its reads", function()
  local repo = T.make_repo("ml", "ml")
  local mark_code = "local f = assert(io.open(_G.__ml_mark, 'w')); f:write('x\\n'); f:close()\n"
  repo.commit("plugin/a.lua", mark_code .. "_G.__ml_a = true\n")
  repo.commit("plugin/b.lua", "_G.__ml_b = true\n")
  local opts = T.options(Util.join(T.tmp, "ml"))
  local spec = { { url = repo.url, name = "ml", opts = {} } }
  T.load(spec, opts, { "ml" })
  T.assert_eq(#clutch.install().failed, 0)
  Fs.rm_rf(Util.join(Config.plugins.ml.dir, ".git", Git.SUBMODULE_MARK))
  _G.__ml_mark = Util.join(Config.plugins.ml.dir, ".git", Git.SUBMODULE_MARK)
  _G.__ml_a, _G.__ml_b = nil, nil
  T.load(spec, opts, { "ml" })
  T.assert_true(_G.__ml_a, "plugin/a.lua ran and wrote the mark")
  T.assert_eq(_G.__ml_b, nil, "plugin/b.lua isn't read after the mark")
  T.assert_eq(marks.__ml, nil, "the main module isn't read after the mark")
  T.assert_eq(Config.plugins.ml._.held_back, Git.SUBMODULES_INCOMPLETE)
  T.assert_true(Config.plugins.ml._.error ~= nil, "reported")
  os.remove(_G.__ml_mark)
end)

--- A plugin with a build, installed and built, whose checkout is marked at the same commit.
local function marked_with_build(name)
  local repo = T.make_repo(name, name)
  local opts = T.options(Util.join(T.tmp, name))
  local spec = { { url = repo.url, name = name, opts = {}, build = "echo built >> built.txt" } }
  T.load(spec, opts, { name })
  T.assert_eq(#clutch.install().failed, 0)
  T.assert_eq(T.records(opts)[name].ok, true)
  local mark = Util.join(Config.plugins[name].dir, ".git", Git.SUBMODULE_MARK)
  Fs.write_file(mark, "x\n")
  return spec, opts, mark
end

T.test("finishing the submodules records the rebuild before removing the mark", function()
  local spec, opts, mark = marked_with_build("pw")
  local Builds = require("clutch.manage.builds")
  local pending = Builds.pending
  Builds.pending = function()
    return false, "injected failure"
  end
  local ok, res = pcall(clutch.restore)
  Builds.pending = pending
  T.assert_true(ok, tostring(res))
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(Fs.fast_file_exists(mark), "mark kept: the rebuild isn't recorded")
  T.load(spec, opts, { "pw" })
  T.assert_true(Config.plugins.pw._.held_back ~= nil, "still held back")
  T.assert_true(not marks.__pw, "not loaded")
end)

T.test("a mark that can't be removed fails the run", function()
  local _, _, mark = marked_with_build("rm")
  local remove = os.remove
  ---@diagnostic disable-next-line: duplicate-set-field -- wraps os.remove on purpose
  os.remove = function(path)
    if path == mark then
      return nil, "injected failure"
    end
    return remove(path)
  end
  local ok, res = pcall(clutch.restore)
  os.remove = remove
  T.assert_true(ok, tostring(res))
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(res.failed[1].error:find("injected failure", 1, true), res.failed[1].error)
  T.assert_true(Fs.fast_file_exists(mark))
end)

T.finish()
