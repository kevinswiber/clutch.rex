-- Forced runs stopped partway, in ways not covered elsewhere: killed during the private checkout,
-- the real checkout failing after the discard, a forced restore whose publish fails, and a run
-- that can't take the index lock while killed runs left their private directories.
-- (Moved out of tests/force_spec.lua, force_recovery_spec.lua, and force_txn_spec.lua to keep
-- each file quick.)
--
--   tests/run.sh rex tests/force_stop_spec.lua
--   luajit tests/force_stop_spec.lua
--   lua5.4 tests/force_stop_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Script = require("clutch.script")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("force_stop")
local F = require("helpers.force").new(T)

io.stderr:write("Running clutch.rex force stop tests in " .. _VERSION .. "...\n")

--- A plugin with an edit to its main file, two commits behind upstream.
local function edited_behind(name)
  local repo, dir, file = F.installed(name)
  local before = Git.head_commit(dir)
  repo.commit("lua/" .. name .. "/other.lua", "return 'other'\n")
  local target = repo.commit("lua/" .. name .. "/new.lua", "return 'new'\n")
  Fs.write_file(file, "return 'edit'\n")
  return dir, file, before, target
end

--- A plugin whose main file is staged one way and edited another, behind upstream.
local function staged_and_edited(name)
  local repo, dir, file = F.installed(name)
  repo.commit("added.txt", "upstream\n")
  Fs.write_file(file, "return 'staged'\n")
  TestGit.run(dir, { "add", "lua/" .. name .. "/init.lua" })
  Fs.write_file(file, "return 'unstaged'\n")
  return dir, file
end

T.test("a forced update stopped during its checkout is held back and finished by the next one", function()
  local dir, _, before, target = edited_behind("ic")
  F.patched(Git, "exec", function(exec)
    return function(args, opts)
      local env = opts and opts.env
      if args[1] == "checkout" and env and env.GIT_DIR then
        -- The files change, but the run stops before git writes the index.
        local saved = assert(Fs.read_file(env.GIT_INDEX_FILE))
        exec(args, opts)
        Fs.write_file(env.GIT_INDEX_FILE, saved)
        return { ok = false, code = 137, stdout = "", stderr = "killed" }
      end
      return exec(args, opts)
    end
  end, function()
    local res = clutch.update({ force = true })
    T.assert_eq(#res.failed, 1, Util.inspect(res))
  end)
  T.assert_eq(Fs.read_file(Util.join(dir, "lua", "ic", "new.lua")), "return 'new'\n", "files were at the target")
  F.assert_recovers(dir, before, target, "ic")
end)

T.test("a forced update whose own checkout fails after the discard is held back and finished", function()
  local dir, _, before, target = edited_behind("ir")
  F.patched(Git, "exec", function(exec)
    return function(args, opts)
      if args[1] == "checkout" and not (opts and opts.env and opts.env.GIT_DIR) then
        return { ok = false, code = 128, stdout = "", stderr = "fatal: Unable to create index.lock" }
      end
      return exec(args, opts)
    end
  end, function()
    local res = clutch.update({ force = true })
    T.assert_eq(#res.failed, 1, Util.inspect(res))
    T.assert_eq(#res.updated, 1, "HEAD moved, so it is reported: " .. Util.inspect(res))
  end)
  -- The discard detached HEAD at the target before the checkout that failed; the next forced
  -- run puts the branch there.
  T.assert_true(not pcall(TestGit.run, dir, { "symbolic-ref", "-q", "HEAD" }), "HEAD detached")
  F.assert_recovers(dir, before, target, "ir", target)
end)

T.test("a forced restore that fails partway reports a change", function()
  local repo, dir, file = F.installed("rp")
  local locked = Git.head_commit(dir)
  repo.commit("later.txt", "later\n")
  -- The lockfile keeps the first commit, so a restore goes back to it.
  T.assert_eq(#clutch.update({ lockfile = false }).failed, 0)
  Fs.write_file(file, "return 'edit'\n")
  local res
  F.patched(os, "rename", function(rename)
    return function(from, to)
      if F.private_index(dir, from) then
        return nil, "injected failure"
      end
      return rename(from, to)
    end
  end, function()
    res = clutch.restore({ force = true })
  end)
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(Script.changed("restore", res), "reports a change: " .. Util.inspect(res))
  T.assert_true(res.restored[1].discard_incomplete, Util.inspect(res.restored))
  T.assert_true(not Fs.exists(Util.join(dir, "later.txt")), "the files were at the locked commit")
  res = clutch.restore()
  T.assert_eq(#res.failed, 1, "a restore without force doesn't finish it: " .. Util.inspect(res))
  T.assert_true(res.failed[1].error:find("force=true", 1, true), res.failed[1].error)
  res = clutch.restore({ force = true })
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(Git.head_commit(dir), locked)
  T.assert_true(not Fs.exists(Util.join(dir, ".git", Git.DISCARD_RECORD)), "record removed")
  F.assert_cleaned_up(dir)
end)

T.test("a forced update that can't take the index lock leaves another run's private dir alone", function()
  local dir, file = staged_and_edited("pd")
  local lock = Util.join(dir, ".git", "index.lock")
  Fs.write_file(lock, "someone else's\n")
  local others = {}
  for _, name in ipairs({ Git.DISCARD_DIR, Git.DISCARD_DIR .. "-other" }) do
    others[#others + 1] = Util.join(dir, ".git", name, "index")
    Fs.write_file(others[#others], "another run's\n")
  end
  local res = clutch.update({ force = true })
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(res.failed[1].error:find("index.lock", 1, true), res.failed[1].error)
  for _, path in ipairs(others) do
    T.assert_eq(Fs.read_file(path), "another run's\n", path)
  end
  T.assert_eq(Fs.read_file(lock), "someone else's\n")
  -- Once the lock is free, a run sweeps directories that killed runs left.
  os.remove(lock)
  res = clutch.update({ force = true })
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  F.assert_cleaned_up(dir)
  T.assert_true(Fs.read_file(file) ~= "return 'unstaged'\n")
end)

T.finish()
