-- Plugin-root state that operations must not lose or misread: lockfile entries of plugins whose
-- install failed, symlinked checkouts, check leaving origin alone, and an install interrupted
-- before its build ran.
--
--   tests/run.sh rex tests/state_spec.lua
--   luajit tests/state_spec.lua
--   lua5.4 tests/state_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local TestGit = require("helpers.git")
local clutch = require("clutch")
local T = require("helpers.build").new("state")
local marks = _G --[[@as table<string, any>]] -- markers set by plugin code that tests load

io.stderr:write("Running clutch.rex plugin state tests in " .. _VERSION .. "...\n")

local function lockfile(opts)
  return Util.json_decode(Fs.read_file(opts.lockfile) or "{}") or {}
end

T.test("a failed install keeps the plugin's lockfile entry, so the retry installs the locked commit", function()
  local repo = T.make_repo("pinned", "pinned")
  local base = Util.join(T.tmp, "lock")
  local opts = T.options(base)
  local spec = { { url = repo.url, name = "pinned", opts = {} } }
  T.load(spec, opts, { "pinned" })
  T.assert_eq(#clutch.install().failed, 0)
  local locked = repo.head()
  T.assert_eq(lockfile(opts).pinned.commit, locked)

  repo.commit("x.txt", "x\n")
  Fs.rm_rf(Config.plugins.pinned.dir)
  local away = repo.work .. ".away"
  T.assert_true(os.rename(repo.work, away))
  T.load(spec, opts, { "pinned" })
  local res = clutch.install()
  T.assert_true(os.rename(away, repo.work))
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_eq(lockfile(opts).pinned and lockfile(opts).pinned.commit, locked, "entry kept after the failed clone")

  T.load(spec, opts, { "pinned" })
  T.assert_eq(#clutch.install().failed, 0)
  T.assert_eq(Git.head_commit(Config.plugins.pinned.dir), locked, "retry installs the locked commit")
end)

T.test("a symlinked plugin is a local checkout: update, restore, check, and the lockfile leave it alone", function()
  local repo = T.make_repo("linked", "linked")
  local base = Util.join(T.tmp, "link")
  local opts = T.options(base)
  local ext = Util.join(T.tmp, "external-linked")
  TestGit.run(T.tmp, { "clone", "-q", repo.url, ext })
  local ext_head = Git.head_commit(ext)
  Fs.mkdir_p(opts.root)
  local res = Process.exec({ "ln", "-s", ext, Util.join(opts.root, "linked") }, { timeout = 5 })
  T.assert_true(res and res.ok, "symlink")
  repo.commit("x.txt", "x\n")

  local fork = "file://" .. Util.join(T.tmp, "elsewhere")
  T.load({ { url = fork, name = "linked", opts = {} } }, opts, { "linked" })
  local p = Config.plugins.linked
  T.assert_eq(p._.installed, true)
  T.assert_eq(p._.is_local, true, "treated as local")
  T.assert_true(marks.__linked, "still loads")

  local upd = clutch.update()
  T.assert_eq(#upd.updated + #upd.failed, 0, Util.inspect(upd))
  T.assert_eq(Git.head_commit(ext), ext_head, "update didn't move the external checkout")
  T.assert_eq(Git.get_origin(ext), repo.url, "origin untouched")
  local chk = clutch.check()
  T.assert_eq(#chk.updates + #chk.failed, 0, Util.inspect(chk))
  T.assert_eq(lockfile(opts).linked, nil, "not in the lockfile")
  local rst = clutch.restore()
  T.assert_eq(#rst.restored + #rst.failed, 0, Util.inspect(rst))
  local cln = clutch.clean()
  T.assert_eq(#cln.removed, 0, "not cleaned")
  T.assert_eq(Git.head_commit(ext), ext_head)
  T.assert_true(Fs.is_dir(Util.join(ext, ".git")), "external checkout intact")
end)

T.test("a dangling symlink in the plugin root is broken, not installed, and left alone", function()
  local base = Util.join(T.tmp, "dangling")
  local opts = T.options(base)
  Fs.mkdir_p(opts.root)
  local missing = Util.join(T.tmp, "dangling-target-missing")
  local link = Util.join(opts.root, "gone")
  local res = Process.exec({ "ln", "-s", missing, link }, { timeout = 5 })
  T.assert_true(res and res.ok, "symlink")
  T.load({ { url = "file://" .. Util.join(T.tmp, "nowhere"), name = "gone", opts = {} } }, opts, {})
  local p = Config.plugins.gone
  T.assert_eq(p._.installed, false, "a dangling symlink is not an installed plugin")
  T.assert_true(p._.broken ~= nil, "it is reported as broken")
  T.assert_eq(p._.is_local, true, "still the user's link: operations leave it alone")

  local inst = clutch.install()
  T.assert_eq(#inst.installed, 0, Util.inspect(inst))
  local st
  for _, item in ipairs(clutch.status().plugins) do
    if item.name == "gone" then
      st = item
    end
  end
  T.assert_true(st and st.installed == false and st.broken ~= nil, Util.inspect(st))
  T.assert_true(Fs.is_symlink(link), "link left in place")
  T.assert_true(not Fs.exists(missing), "target not created")
end)

T.test("check resolves against the spec URL without changing origin", function()
  local repo = T.make_repo("chk", "chk")
  local base = Util.join(T.tmp, "check")
  local opts = T.options(base)
  T.load({ { url = repo.url, name = "chk", opts = {} } }, opts, { "chk" })
  T.assert_eq(#clutch.install().failed, 0)
  local dir = Config.plugins.chk.dir

  local fork = Util.join(T.tmp, "fork_chk")
  TestGit.run(T.tmp, { "clone", "-q", repo.url, fork })
  Fs.write_file(Util.join(fork, "f.txt"), "fork\n")
  TestGit.run(fork, { "add", "-A" })
  TestGit.run(fork, { "commit", "-q", "-m", "fork" })
  local fork_head = TestGit.run(fork, { "rev-parse", "HEAD" })

  T.load({ { url = "file://" .. fork, name = "chk", opts = {} } }, opts, { "chk" })
  local res = clutch.check()
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(#res.updates, 1, Util.inspect(res))
  T.assert_eq(res.updates[1].target, fork_head:sub(1, 7))
  T.assert_eq(res.updates[1].behind, 1)
  T.assert_eq(Git.get_origin(dir), repo.url, "origin unchanged")
  T.assert_true(
    not Git.rev_parse(dir, "refs/remotes/origin/main") or Git.rev_parse(dir, "refs/remotes/origin/main") ~= fork_head,
    "origin's refs untouched"
  )
end)

T.test("an install interrupted before its build ran is not adopted as built", function()
  local repo = T.make_repo("intr", "intr")
  local base = Util.join(T.tmp, "intr")
  local opts = T.options(base)
  local spec = { { url = repo.url, name = "intr", opts = {}, build = "true" } }
  T.load(spec, opts, { "intr" })
  local dir = Config.plugins.intr.dir
  -- Simulate the process dying right after the checkout moved into place.
  local saved = Git.info
  Git.info = function(d)
    if d == dir then
      error("interrupted", 0)
    end
    return saved(d)
  end
  local ok = pcall(clutch.install)
  Git.info = saved
  T.assert_true(not ok, "install was interrupted")
  T.assert_true(Fs.is_dir(dir), "checkout was promoted")

  T.load(spec, opts, { "intr" })
  T.assert_eq(marks.__intr, nil, "held back")
  T.assert_true(Config.plugins.intr._.needs_build ~= nil, "needs a build")
  clutch.status() -- an operation's adopt must not mark it built either
  clutch.clean()
  T.load(spec, opts, { "intr" })
  T.assert_eq(marks.__intr, nil, "still held back after another operation")
  T.assert_eq(#clutch.build().built, 1)
  T.load(spec, opts, { "intr" })
  T.assert_true(marks.__intr, "loads once built")
end)

T.finish()
