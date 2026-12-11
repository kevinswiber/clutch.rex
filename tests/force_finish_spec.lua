-- How a checkout ends, forced or not: the branch is put at the commit resolved (and checked)
-- before anything changed, even when a fetch moves the remote branch in between; a discard
-- record or submodule mark that is there but unreadable still holds the plugin back; and the
-- index lock is removed only while it holds this run's claim, also when the publish fails.
--
--   tests/run.sh rex tests/force_finish_spec.lua
--   luajit tests/force_finish_spec.lua
--   lua5.4 tests/force_finish_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Loader = require("clutch.core.loader")
local Process = require("clutch.core.process")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("force_finish")
local F = require("helpers.force").new(T)

io.stderr:write("Running clutch.rex force finish tests in " .. _VERSION .. "...\n")

for _, force in ipairs({ true, false }) do
  local what = force and "a forced update" or "an update"
  T.test(what .. " puts the branch at the commit it resolved, though a fetch moves it on", function()
    local name = force and "rf" or "rn"
    local repo, dir, file = F.installed(name)
    local target = repo.commit("a.txt", "a\n")
    TestGit.run(dir, { "fetch", "-q", "origin" })
    if force then
      Fs.write_file(file, "return 'edit'\n")
    end
    local later
    -- A fetch lands right before the step that puts the branch in place.
    F.patched(Git, "exec", function(exec)
      return function(args, opts)
        local real = not (opts and opts.env and opts.env.GIT_DIR)
        if real and not later and args[1] == "checkout" then
          later = repo.commit("b.txt", "b\n")
          TestGit.run(dir, { "fetch", "-q", "origin" })
        end
        return exec(args, opts)
      end
    end, function()
      local res = clutch.update({ force = force })
      T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
    end)
    T.assert_true(later ~= nil, "the fetch happened")
    T.assert_eq(TestGit.run(dir, { "rev-parse", "origin/main" }), later, "origin/main moved")
    T.assert_eq(Git.head_commit(dir), target, "HEAD at the commit resolved first")
    T.assert_eq(TestGit.run(dir, { "symbolic-ref", "--short", "HEAD" }), "main", "on the branch")
    T.assert_eq(TestGit.run(dir, { "rev-parse", "--abbrev-ref", "main@{upstream}" }), "origin/main", "tracking")
    T.assert_true(not Fs.exists(Util.join(dir, "b.txt")), "the later commit's file isn't there")
    T.assert_eq(Util.trim(TestGit.run(dir, { "status", "--porcelain", "--untracked-files=all" })), "")
    T.assert_eq(Git.incomplete_reason(Config.plugins[name]), nil)
    -- The next update goes on to the later commit.
    local res = clutch.update()
    T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
    T.assert_eq(Git.head_commit(dir), later)
  end)
end

--- Run `body` with `path` unreadable (mode 000), restoring its mode afterwards.
local function unreadable(path, body)
  assert(Process.exec({ "/bin/chmod", "000", path }).ok)
  local ok, err = pcall(body)
  assert(Process.exec({ "/bin/chmod", "644", path }).ok)
  if not ok then
    error(err, 0)
  end
end

T.test("an unreadable discard record still holds the plugin back", function()
  local name = "ur"
  local repo, dir, file = F.installed(name)
  local plugin = Config.plugins[name]
  local before = Git.head_commit(dir)
  repo.commit("stale.txt", "upstream\n")
  Fs.write_file(file, "return 'edit'\n")
  F.interrupted_update(dir)
  T.assert_eq(Fs.read_file(Util.join(dir, "stale.txt")), "upstream\n", "the interrupted run wrote it")
  local record = Util.join(dir, ".git", Git.DISCARD_RECORD)
  local target = repo.commit("newer.txt", "newer\n")
  unreadable(record, function()
    local reason, detail = Git.incomplete_reason(plugin)
    T.assert_eq(reason, Git.DISCARD_INCOMPLETE, "held back")
    T.assert_true(detail and detail:lower():find("permission denied", 1, true), tostring(detail))
    plugin._.held_back = nil
    T.assert_true(Loader.held_back_now(plugin), "the loader holds it back")
    T.assert_true(plugin._.held_back:lower():find("permission denied", 1, true), plugin._.held_back)
    plugin._.held_back = nil
    -- Without force: refused, nothing changes.
    local res = clutch.update()
    T.assert_eq(#res.failed, 1, Util.inspect(res))
    T.assert_eq(#res.updated, 0, Util.inspect(res))
    local err = res.failed[1].error
    T.assert_true(err:find("Held back", 1, true) and err:lower():find("permission denied", 1, true), err)
    -- With force: the record can't be added to, so nothing changes either.
    res = clutch.update({ force = true })
    T.assert_eq(#res.failed, 1, Util.inspect(res))
    err = res.failed[1].error
    T.assert_true(err:find("nothing changed", 1, true) and err:lower():find("permission denied", 1, true), err)
    T.assert_eq(Git.head_commit(dir), before, "HEAD didn't move")
    T.assert_true(Fs.present(record), "record kept")
    T.assert_eq(Fs.read_file(Util.join(dir, "stale.txt")), "upstream\n")
    F.assert_cleaned_up(dir)
  end)
  -- Readable again: a forced update finishes the job.
  F.assert_recovers(dir, before, target, name)
end)

T.test("an unreadable submodule mark still holds the plugin back", function()
  local name = "um"
  local _, dir = F.installed(name)
  local plugin = Config.plugins[name]
  local mark = Util.join(dir, ".git", Git.SUBMODULE_MARK)
  Fs.write_file(mark, "HEAD may have moved; submodules not set up yet\n")
  unreadable(mark, function()
    local reason, detail = Git.incomplete_reason(plugin)
    T.assert_eq(reason, Git.SUBMODULES_INCOMPLETE)
    T.assert_true(detail and detail:lower():find("permission denied", 1, true), tostring(detail))
  end)
  os.remove(mark)
  T.assert_eq(Git.incomplete_reason(plugin), nil, "gone once removed")
end)

T.test("a failed publish leaves an index lock that is no longer this run's", function()
  local name = "pl"
  local repo, dir, file = F.installed(name)
  local before = Git.head_commit(dir)
  local target = repo.commit("lua/" .. name .. "/new.lua", "return 'new'\n")
  Fs.write_file(file, "return 'edit'\n")
  local gitdir = Util.join(dir, ".git")
  local lock, index = Util.join(gitdir, "index.lock"), Util.join(gitdir, "index")
  local res
  F.patched(os, "rename", function(rename)
    return function(from, to)
      if F.private_index(dir, from) then
        -- Someone removes our lock as stale, and another git command takes it; then the
        -- publish fails.
        os.remove(lock)
        Fs.write_file(lock, "someone else's\n")
        if to == lock then
          return rename(from, to)
        end
        return nil, "injected failure"
      end
      if from == lock and to == index then
        return nil, "injected failure"
      end
      return rename(from, to)
    end
  end, function()
    res = clutch.update({ force = true })
  end)
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_eq(Fs.read_file(lock), "someone else's\n", "the other lock is left alone")
  os.remove(lock)
  F.assert_recovers(dir, before, target, name)
end)

T.test("a forced update that loses the operation lock after files changed says so in its error", function()
  local Oplock = require("clutch.manage.oplock")
  local name = "pe"
  local repo, dir, file = F.installed(name)
  local before = Git.head_commit(dir)
  local target = repo.commit("lua/" .. name .. "/new.lua", "return 'new'\n")
  Fs.write_file(file, "return 'edit'\n")
  local lost = false
  local ok, err
  F.patched(Git, "exec", function(exec)
    return function(args, opts)
      local res = exec(args, opts)
      if args[1] == "checkout" and opts and opts.env and opts.env.GIT_DIR then
        lost = true
      end
      return res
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
      ok, err = pcall(clutch.update, { force = true })
    end)
  end)
  T.assert_true(not ok, "raised")
  T.assert_true(tostring(err):find(Oplock.LOST, 1, true), tostring(err))
  T.assert_true(tostring(err):find("force=true", 1, true), tostring(err))
  -- What the checkout became; the "attempted" and "state" entries (review 10) come with it.
  local changed = {}
  for _, c in ipairs(Git.partially_changed(err) or {}) do
    if c.list ~= "attempted" and c.list ~= "state" then
      changed[#changed + 1] = c
    end
  end
  T.assert_true(#changed == 1, "carries the change: " .. tostring(err))
  T.assert_eq(changed[1].dir, dir)
  T.assert_eq(changed[1].name, name)
  T.assert_true(tostring(err):find(dir, 1, true), tostring(err))
  T.assert_eq(Fs.read_file(Util.join(dir, "lua", name, "new.lua")), "return 'new'\n", "files changed")
  F.assert_recovers(dir, before, target, name)
end)

T.finish()
