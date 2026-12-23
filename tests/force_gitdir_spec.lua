-- What `.git` a checkout has, and what the end of a checkout leaves: a `gitdir:` file checkout
-- updates normally (no discard record or submodule mark lives there); a managed checkout whose
-- `.git` can't be searched is held back; and a checkout stopped before it set up the branch's
-- tracking keeps the forced discard's record, and an equal-commit retry sets the tracking up.
--
--   tests/run.sh rex tests/force_gitdir_spec.lua
--   luajit tests/force_gitdir_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Loader = require("clutch.core.loader")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("force_gitdir")
local F = require("helpers.force").new(T)
local marks = _G --[[@as table<string, any>]] -- markers set by plugin code that tests load

io.stderr:write("Running clutch.rex git dir and tracking tests in " .. _VERSION .. "...\n")

T.test("an update moves a checkout whose .git is a gitdir file", function()
  local repo, dir = F.installed("gf")
  local plugin = Config.plugins.gf
  -- Move the git directory out, as `clone --separate-git-dir` does.
  local sep = Util.join(T.tmp, "gf.git")
  assert(os.rename(Util.join(dir, ".git"), sep))
  Fs.write_file(Util.join(dir, ".git"), "gitdir: " .. sep .. "\n")
  T.assert_eq(Git.git_kind(dir), "gitfile")
  T.assert_eq(Git.incomplete_reason(plugin), nil, "not held back")
  plugin._.held_back = nil
  T.assert_true(not Loader.held_back_now(plugin), "the loader doesn't hold it back")
  local target = repo.commit("x.txt", "x\n")
  local res = clutch.update()
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(Git.head_commit(dir) or TestGit.run(dir, { "rev-parse", "HEAD" }), target)
  T.assert_eq(TestGit.run(dir, { "rev-parse", "HEAD" }), target)
  T.assert_true(not Fs.exists(Util.join(sep, Git.SUBMODULE_MARK)), "no mark left in the git dir")
end)

T.test("a forced update creates nothing under .git in a way that would bring back a removed .git", function()
  local repo, dir, file = F.installed("gp")
  -- A name that Git's files may spell in two ways, so that the update tries it in a directory.
  TestGit.run(repo.work, { "tag", "τέλος" })
  local target = repo.commit("x.txt", "x\n")
  assert(Fs.write_file(file, "local edit\n"))
  local made = 0
  F.patched(Fs, "mkdir", function(mkdir)
    return function(path, opts)
      if path:find("/.git/", 1, true) then
        made = made + 1
        T.assert_eq(opts and opts.parents, false, path)
      end
      return mkdir(path, opts)
    end
  end, function()
    local res = clutch.update({ force = true })
    T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  end)
  T.assert_eq(Git.head_commit(dir), target)
  T.assert_true(made >= 2, made .. " directories") -- a third where refs are files
end)

T.test("a checkout whose .git can be searched but not listed loads and updates", function()
  local repo, dir = F.installed("gs")
  local spec, opts = { { url = repo.url, name = "gs", opts = {} } }, Config.options
  local target = repo.commit("x.txt", "x\n")
  local git = Util.join(dir, ".git")
  local restore = require("helpers.host").restrict(git, "300", "755")
  local ok, err = pcall(function()
    T.assert_eq(Git.git_kind(dir), "dir")
    T.assert_eq(Git.incomplete_reason(Config.plugins.gs), nil, "not held back")
    T.load(spec, opts, { "gs" })
    T.assert_eq(Config.plugins.gs._.held_back, nil, "the config load doesn't hold it back")
    T.assert_true(marks.__gs, "loaded")
    local res = clutch.update()
    T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
    T.assert_eq(Git.head_commit(dir), target, "updated")
  end)
  restore()
  if not ok then
    error(err, 0)
  end
end)

T.test("a managed checkout whose .git can't be searched is held back", function()
  local repo, dir, file = F.installed("gx")
  local plugin = Config.plugins.gx
  repo.commit("x.txt", "x\n")
  Fs.write_file(file, "return 'edit'\n")
  F.interrupted_update(dir)
  local git = Util.join(dir, ".git")
  local restore = require("helpers.host").restrict(git, "a-x", "a+x")
  local ok, err = pcall(function()
    local reason, detail = Git.incomplete_reason(plugin)
    T.assert_eq(reason, Git.GIT_UNREADABLE)
    -- Reading the directory itself on Windows can return a system-specific
    -- error instead of the error from opening HEAD.
    if require("clutch.core.platform").windows then
      T.assert_true(detail and detail:find(git, 1, true), tostring(detail))
    else
      T.assert_true(detail and detail:lower():find("permission denied", 1, true), tostring(detail))
    end
    plugin._.held_back = nil
    T.assert_true(Loader.held_back_now(plugin), "the loader holds it back")
    local res = clutch.update()
    T.assert_eq(#res.failed, 1, Util.inspect(res))
  end)
  restore()
  if not ok then
    error(err, 0)
  end
  T.assert_eq(Git.incomplete_reason(plugin), Git.DISCARD_INCOMPLETE)
end)

--- Install `name` on main, then point it at a new upstream branch `release`.
local function on_release(name)
  local repo, dir, file = F.installed(name)
  TestGit.run(repo.work, { "checkout", "-q", "-b", "release" })
  local target = repo.commit("r.txt", "r\n")
  TestGit.run(repo.work, { "checkout", "-q", "main" })
  local opts = T.options(Util.join(T.tmp, name))
  T.load({ { url = repo.url, name = name, opts = {}, branch = "release" } }, opts, { name })
  return dir, file, target
end

--- Run `body` with `git branch --set-upstream-to` failing.
local function no_tracking(body)
  F.patched(Git, "exec", function(exec)
    return function(args, opts)
      if args[1] == "branch" and tostring(args[3]):find("^%-%-set%-upstream%-to") then
        return { ok = false, code = 128, stdout = "", stderr = "fatal: injected failure" }
      end
      return exec(args, opts)
    end
  end, body)
end

local function upstream(dir)
  local ok, out = pcall(TestGit.run, dir, { "rev-parse", "--abbrev-ref", "release@{upstream}" })
  return ok and out or nil
end

T.test("a forced update stopped before setting up tracking keeps its record, and a retry sets it up", function()
  local dir, file, target = on_release("tf")
  Fs.write_file(file, "return 'edit'\n")
  no_tracking(function()
    local res = clutch.update({ force = true })
    T.assert_eq(#res.failed, 1, Util.inspect(res))
  end)
  T.assert_eq(Git.head_commit(dir), target)
  T.assert_eq(upstream(dir), nil, "no tracking yet")
  T.assert_eq(Git.incomplete_reason(Config.plugins.tf), Git.DISCARD_INCOMPLETE, "still held back")
  local res = clutch.update({ force = true })
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(Git.head_commit(dir), target)
  T.assert_eq(upstream(dir), "origin/release", "tracking set up")
  T.assert_eq(Git.incomplete_reason(Config.plugins.tf), nil)
end)

T.test("an update stopped before setting up tracking sets it up on an equal-commit retry", function()
  local dir, _, target = on_release("tn")
  no_tracking(function()
    local res = clutch.update()
    T.assert_eq(#res.failed, 1, Util.inspect(res))
  end)
  T.assert_eq(Git.head_commit(dir), target)
  T.assert_eq(upstream(dir), nil, "no tracking yet")
  local res = clutch.update()
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(upstream(dir), "origin/release", "tracking set up")
end)

T.test("an up-to-date update keeps an upstream the user chose", function()
  local dir, _, target = on_release("tk")
  T.assert_eq(#clutch.update().failed, 0)
  T.assert_eq(Git.head_commit(dir), target)
  T.assert_eq(upstream(dir), "origin/release")
  TestGit.run(dir, { "branch", "-q", "mine", target })
  TestGit.run(dir, { "branch", "--quiet", "--set-upstream-to=mine", "release" })
  local res = clutch.update()
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(#res.up_to_date, 1, Util.inspect(res))
  T.assert_eq(upstream(dir), "mine", "tracking kept")
end)

T.finish()
