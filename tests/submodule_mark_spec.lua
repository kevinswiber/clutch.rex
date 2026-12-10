-- A plugin without a build whose submodules aren't set up doesn't load. The mark goes on disk
-- before the checkout that can move HEAD, and a mark that can't be written stops the checkout.
-- Split from tests/submodule_hold_spec.lua to keep each file well under Rex's config-load limit.
--
--   tests/run.sh rex tests/submodule_mark_spec.lua
--   luajit tests/submodule_mark_spec.lua
--   lua5.4 tests/submodule_mark_spec.lua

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
local T = require("helpers.build").new("submodule_mark")

io.stderr:write("Running clutch.rex submodule hold-back tests in " .. _VERSION .. "...\n")

--- Upstream adds a submodule whose URL can't be cloned. Nothing fetches it, so its gitlink can name
--- any commit: the repo's own HEAD.
local function add_broken_submodule(repo)
  Fs.write_file(
    Util.join(repo.work, ".gitmodules"),
    '[submodule "sub"]\n\tpath = sub\n\turl = file://' .. Util.join(T.tmp, "no-such-repo") .. "\n"
  )
  TestGit.run(repo.work, { "update-index", "--add", "--cacheinfo", "160000," .. repo.head() .. ",sub" })
  TestGit.run(repo.work, { "add", ".gitmodules" })
  TestGit.run(repo.work, { "commit", "-q", "-m", "add sub" })
  return repo.head()
end

T.test("a plugin without a build whose submodules failed doesn't load", function()
  local repo = T.make_repo("nb", "nb")
  local opts = T.options(Util.join(T.tmp, "nb"))
  local spec = { { url = repo.url, name = "nb", opts = {} } }
  T.load(spec, opts, { "nb" })
  T.assert_eq(#clutch.install().failed, 0)
  add_broken_submodule(repo)
  T.assert_eq(#clutch.update().failed, 1)
  T.load(spec, opts, { "nb" })
  T.assert_true(not _G.__nb, "not loaded")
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

  -- A directory where the mark goes makes writing it fail: nothing moves.
  TestGit.run(dir, { "checkout", "-q", "--detach", before })
  Fs.mkdir_p(mark)
  res = clutch.update()
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_eq(#res.updated, 0, Util.inspect(res))
  T.assert_eq(Git.head_commit(dir), before, "HEAD didn't move")
  Fs.rm_rf(mark)
end)

T.finish()
