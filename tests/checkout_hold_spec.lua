-- Hold-back state around Git.checkout: a run that lost the operation lock never removes a mark
-- (it may be the new owner's); an ordinary checkout that stopped partway (a stale ref lock let
-- git write the files but not move the branch) holds the plugin back, reports the change, and a
-- plain update finishes once the lock is gone, with or without `submodules = false` and for a
-- detached restore; and a forced run that can't remove its record says the plugin stays held
-- back.
--
--   tests/run.sh rex tests/checkout_hold_spec.lua
--   luajit tests/checkout_hold_spec.lua
--   lua5.4 tests/checkout_hold_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Oplock = require("clutch.manage.oplock")
local Script = require("clutch.script")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("checkout_hold")
local F = require("helpers.force").new(T)

io.stderr:write("Running clutch.rex checkout hold-back tests in " .. _VERSION .. "...\n")

T.test("a run that lost the lock leaves the mark the new owner left", function()
  local repo, dir = F.installed("ml")
  repo.commit("x.txt", "x\n")
  local mark = Util.join(dir, ".git", Git.SUBMODULE_MARK)
  local lost = false
  local ok, err
  F.patched(Fs, "write_in_dir", function(write)
    return function(path, content, ...)
      local a, b = write(path, content, ...)
      if path == mark and not lost then
        -- The lock is gone; the new owner moves HEAD, its submodule clone fails, and its own
        -- mark is there when it returns.
        lost = true
        assert(write(mark, "the new owner's mark\n"))
      end
      return a, b
    end
  end, function()
    F.patched(Oplock, "ensure", function(ensure)
      return function()
        if lost then
          error(Oplock.LOST .. " (injected)", 0)
        end
        return ensure()
      end
    end, function()
      ok, err = pcall(clutch.update)
    end)
  end)
  T.assert_true(lost, "the mark was written")
  T.assert_true(not ok, "the operation failed")
  T.assert_true(tostring(err):find(Oplock.LOST, 1, true), tostring(err))
  T.assert_eq(Fs.read_file(mark), "the new owner's mark\n", "the mark is still there")
  T.assert_eq(Git.incomplete_reason(Config.plugins.ml), Git.SUBMODULES_INCOMPLETE)
end)

--- Install `name` (with `extra` spec fields), commit upstream, put an untracked file of the
--- user's in the checkout, and lock `ref_lock` (relative to .git) as a stale git process would.
local function stale_lock(name, extra, ref_lock)
  local repo = T.make_repo(name, name)
  local spec = { url = repo.url, name = name, opts = {} }
  for k, v in pairs(extra or {}) do
    spec[k] = v
  end
  local opts = T.options(Util.join(T.tmp, name))
  T.load({ spec }, opts, { name })
  T.assert_eq(#clutch.install().failed, 0)
  local dir = Config.plugins[name].dir
  local before = Git.head_commit(dir)
  local target = repo.commit("lua/" .. name .. "/new.lua", "return 'new'\n")
  Fs.write_file(Util.join(dir, "notes.txt"), "mine\n")
  local lock = Util.join(dir, ".git", ref_lock)
  Fs.write_file(lock, "")
  return repo, dir, before, target, lock, { spec }, opts
end

--- After a checkout that stopped partway: held back, HEAD where it was, the user's file intact.
local function assert_partial(dir, name, before)
  T.assert_eq(Git.head_commit(dir), before, "HEAD didn't move")
  T.assert_eq(Git.incomplete_reason(Config.plugins[name]), Git.CHECKOUT_INCOMPLETE, "held back")
  T.assert_eq(Fs.read_file(Util.join(dir, "notes.txt")), "mine\n", "the user's file is intact")
end

for _, sub in ipairs({ true, false }) do
  local label = sub and "" or " (submodules = false)"
  T.test("an update that stopped after writing files is held back, then finishes" .. label, function()
    local name = sub and "pu" or "pf"
    local extra = { submodules = sub, build = sub and "true" or nil }
    local _, dir, before, target, lock = stale_lock(name, extra, "refs/heads/main.lock")
    local res = clutch.update()
    T.assert_eq(#res.failed, 1, Util.inspect(res))
    T.assert_true(res.failed[1].error:find("stopped partway", 1, true), res.failed[1].error)
    T.assert_true(Script.format("update", res):find("Retry Update or Restore", 1, true), Script.format("update", res))
    T.assert_true(Script.changed("update", res), "reports a change: " .. Util.inspect(res))
    T.assert_eq(Fs.read_file(Util.join(dir, "lua", name, "new.lua")), "return 'new'\n", "git wrote the file")
    assert_partial(dir, name, before)
    -- Status says why it is held back, and a build is refused with that reason.
    local listed
    for _, p in ipairs(clutch.status().plugins) do
      if p.name == name then
        listed = p
      end
    end
    T.assert_eq(listed and listed.incomplete, Git.CHECKOUT_INCOMPLETE, Util.inspect(listed))
    T.assert_true(listed.checkout_incomplete, "status flags the partial checkout")
    local text = Script.format("status", clutch.status())
    T.assert_true(text:find("checkout stopped partway", 1, true), text)
    if sub then
      local built = clutch.build({ plugins = name, force = true })
      T.assert_eq(#built.failed, 1, Util.inspect(built))
      T.assert_true(built.failed[1].error:find(Git.CHECKOUT_INCOMPLETE, 1, true), built.failed[1].error)
      assert_partial(dir, name, before)
    end
    -- Still locked: the next plain update fails again and changes nothing.
    res = clutch.update()
    T.assert_eq(#res.failed, 1, Util.inspect(res))
    assert_partial(dir, name, before)
    -- Once the stale lock is gone, a plain update finishes on its own.
    assert(os.remove(lock))
    res = clutch.update()
    T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
    T.assert_eq(Git.head_commit(dir), target)
    T.assert_eq(TestGit.run(dir, { "symbolic-ref", "--short", "HEAD" }), "main", "on the branch")
    T.assert_eq(Git.incomplete_reason(Config.plugins[name]), nil, "no longer held back")
    T.assert_eq(Util.trim(TestGit.run(dir, { "status", "--porcelain" })), "?? notes.txt")
    T.assert_eq(Fs.read_file(Util.join(dir, "notes.txt")), "mine\n")
  end)
end

T.test("a retry at the old commit doesn't clear a checkout that stopped partway", function()
  local name = "po"
  local repo, dir, before, _, lock = stale_lock(name, nil, "refs/heads/main.lock")
  T.assert_eq(#clutch.update().failed, 1)
  assert_partial(dir, name, before)
  assert(os.remove(lock))
  -- Upstream goes back to the commit HEAD is at: a plain update must not call that done.
  TestGit.run(repo.work, { "reset", "-q", "--hard", before })
  local res = clutch.update()
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(res.failed[1].error:find(Git.CHECKOUT_INCOMPLETE, 1, true), res.failed[1].error)
  assert_partial(dir, name, before)
  -- Force restores tracked files but leaves the abandoned target's module to the user.
  res = clutch.update({ force = true })
  T.assert_eq(#res.failed, 1)
  T.assert_true(res.failed[1].error:find("lua/po/new.lua", 1, true), res.failed[1].error)
  assert_partial(dir, name, before)
  T.assert_eq(Fs.read_file(Util.join(dir, "lua/po/new.lua")), "return 'new'\n")
  assert(os.rename(Util.join(dir, "lua/po/new.lua"), Util.join(T.tmp, "saved-new.lua")))
  res = clutch.update()
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(Git.head_commit(dir), before)
  T.assert_eq(Git.incomplete_reason(Config.plugins[name]), nil)
  -- The forced discard keeps what was only staged as an untracked file, as it does anywhere.
  T.assert_eq(TestGit.run(dir, { "status", "--porcelain", "--untracked-files=no" }), "", "tracked files are at HEAD")
  T.assert_eq(Fs.read_file(Util.join(dir, "notes.txt")), "mine\n")
end)

T.test("a detached restore that stopped after writing files is held back, then finishes", function()
  local name = "pd"
  local repo = T.make_repo(name, name)
  local opts = T.options(Util.join(T.tmp, name))
  T.load({ { url = repo.url, name = name, opts = {} } }, opts, { name })
  T.assert_eq(#clutch.install().failed, 0)
  local dir = Config.plugins[name].dir
  local locked = Git.head_commit(dir)
  local saved = assert(Fs.read_file(opts.lockfile))
  repo.commit("lua/" .. name .. "/new.lua", "return 'new'\n")
  T.assert_eq(#clutch.update().failed, 0)
  local later = Git.head_commit(dir)
  Fs.write_file(opts.lockfile, saved)
  Fs.write_file(Util.join(dir, "notes.txt"), "mine\n")
  local lock = Util.join(dir, ".git", "HEAD.lock")
  Fs.write_file(lock, "")
  local res = clutch.restore()
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(Script.changed("restore", res), "reports a change: " .. Util.inspect(res))
  assert_partial(dir, name, later)
  assert(os.remove(lock))
  res = clutch.restore()
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(Git.head_commit(dir), locked)
  T.assert_eq(Git.incomplete_reason(Config.plugins[name]), nil)
  T.assert_true(not Fs.exists(Util.join(dir, "lua", name, "new.lua")))
  T.assert_eq(Fs.read_file(Util.join(dir, "notes.txt")), "mine\n")
end)

T.test("a refused forced update that can't remove its record says the plugin stays held back", function()
  local repo, dir, file = F.installed("rl")
  repo.commit("x.txt", "upstream\n")
  Fs.write_file(file, "return 'edit'\n")
  local mine = Util.join(dir, "x.txt")
  Fs.write_file(mine, "mine\n")
  local record = Util.join(dir, ".git", Git.DISCARD_RECORD)
  local res
  F.patched(os, "remove", function(remove)
    return function(path)
      if path == record then
        return nil, "injected failure"
      end
      return remove(path)
    end
  end, function()
    res = clutch.update({ force = true })
  end)
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  local err = res.failed[1].error
  T.assert_true(err:find("Local files are in the way", 1, true), err)
  T.assert_true(err:find("held back", 1, true), err)
  T.assert_eq(Fs.read_file(mine), "mine\n", "the user's file is intact")
  T.assert_eq(Git.incomplete_reason(Config.plugins.rl), Git.DISCARD_INCOMPLETE)
end)

T.finish()
