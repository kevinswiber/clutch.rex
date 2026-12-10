-- The forced discard as a transaction: a checkout git refuses leaves no record, so a later run
-- never takes a user's file (or symlink) for one an interrupted run wrote; the staged and
-- working-tree versions must both be saved before anything changes; an index with unresolved
-- conflicts is refused; and an error (a lost operation lock) releases the index lock only
-- while it is this run's, and never touches another run's private directory.
--
--   tests/run.sh rex tests/force_txn_spec.lua
--   luajit tests/force_txn_spec.lua
--   lua5.4 tests/force_txn_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Oplock = require("clutch.manage.oplock")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("force_txn")
local F = require("helpers.force").new(T)

io.stderr:write("Running clutch.rex force transaction tests in " .. _VERSION .. "...\n")

--- Everything a failed forced run must leave as it was.
local function snapshot(dir, file)
  local ok, ref = pcall(TestGit.run, dir, { "rev-parse", "--verify", "-q", Git.DISCARDED_REF })
  return {
    head = Git.head_commit(dir),
    file = Fs.read_file(file),
    -- What the index holds; git may rewrite the file itself just to refresh stat data.
    index = TestGit.run(dir, { "ls-files", "--stage" }),
    ref = ok and ref or nil,
  }
end

local function assert_unchanged(dir, file, before, what)
  local now = snapshot(dir, file)
  T.assert_eq(now.head, before.head, what .. ": HEAD")
  T.assert_eq(now.file, before.file, what .. ": tracked edit kept")
  T.assert_eq(now.index, before.index, what .. ": index unchanged")
  T.assert_eq(Git.incomplete_reason(Config.plugins[Util.basename(dir)]), nil, what .. ": not held back")
  T.assert_true(not Fs.exists(Util.join(dir, ".git", Git.DISCARD_RECORD)), what .. ": no record")
  F.assert_cleaned_up(dir)
end

for _, kind in ipairs({ "file", "symlink" }) do
  T.test("a refused forced update leaves an untracked " .. kind .. " that matches upstream alone, later too", function()
    local name = kind == "file" and "rf" or "rl"
    local repo, dir, file = F.installed(name)
    local before = Git.head_commit(dir)
    local incoming = Util.join(dir, "incoming.txt")
    if kind == "file" then
      repo.commit("incoming.txt", "same bytes\n")
      Fs.write_file(incoming, "same bytes\n")
    else
      F.commit_link(repo, "incoming.txt", "lua/" .. name .. "/init.lua")
      require("clutch.core.process").exec({ "/bin/ln", "-s", "lua/" .. name .. "/init.lua", incoming })
    end
    Fs.write_file(file, "return 'edit'\n")
    local res = clutch.update({ force = true })
    T.assert_eq(#res.failed, 1, Util.inspect(res))
    T.assert_true(res.failed[1].error:find("nothing changed", 1, true), res.failed[1].error)
    T.assert_eq(Git.head_commit(dir), before)
    T.assert_eq(Git.incomplete_reason(Config.plugins[name]), nil, "not held back: git wrote nothing")
    T.assert_true(not Fs.exists(Util.join(dir, ".git", Git.DISCARD_RECORD)), "no record")
    -- Upstream drops the path; the next forced update has nothing in its way.
    local target = repo.commit("incoming.txt", nil)
    res = clutch.update({ force = true })
    T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
    T.assert_eq(Git.head_commit(dir), target)
    if kind == "file" then
      T.assert_eq(Fs.read_file(incoming), "same bytes\n", "the user's file is still there")
    else
      T.assert_eq(F.readlink(incoming), "lua/" .. name .. "/init.lua", "the user's symlink is still there")
    end
  end)
end

T.test("a refused forced update puts an earlier run's record back as it was", function()
  local repo, dir, file = F.installed("rr")
  local before = Git.head_commit(dir)
  repo.commit("stale.txt", "upstream\n")
  Fs.write_file(file, "return 'edit'\n")
  F.interrupted_update(dir)
  local record = Fs.read_file(Util.join(dir, ".git", Git.DISCARD_RECORD))
  -- Upstream moves on and adds a file the user already has.
  repo.commit("mine.txt", "upstream's\n")
  Fs.write_file(Util.join(dir, "mine.txt"), "the user's\n")
  local res = clutch.update({ force = true })
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(res.failed[1].error:find("nothing changed", 1, true), res.failed[1].error)
  T.assert_eq(Fs.read_file(Util.join(dir, ".git", Git.DISCARD_RECORD)), record, "record as it was")
  T.assert_eq(Git.head_commit(dir), before)
  T.assert_eq(Fs.read_file(Util.join(dir, "mine.txt")), "the user's\n")
  F.assert_cleaned_up(dir)
  os.remove(Util.join(dir, "mine.txt"))
  res = clutch.update({ force = true })
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(Util.trim(TestGit.run(dir, { "status", "--porcelain", "--untracked-files=all" })), "")
end)

--- A plugin whose main file is staged one way and edited another, behind upstream.
local function staged_and_edited(name)
  local repo, dir, file = F.installed(name)
  repo.commit("added.txt", "upstream\n")
  Fs.write_file(file, "return 'staged'\n")
  TestGit.run(dir, { "add", "lua/" .. name .. "/init.lua" })
  Fs.write_file(file, "return 'unstaged'\n")
  return dir, file
end

--- Fail the git command run in the private git dir for which `match(args)` is true.
local function failing(match, body)
  F.patched(Git, "exec", function(exec)
    return function(args, opts)
      if opts and opts.env and opts.env.GIT_DIR and match(args) then
        return { ok = false, code = 128, stdout = "", stderr = "fatal: injected failure" }
      end
      return exec(args, opts)
    end
  end, body)
end

T.test("a forced update that can't save what was staged changes nothing", function()
  local dir, file = staged_and_edited("sc")
  local before = snapshot(dir, file)
  failing(function(args)
    return args[1] == "commit-tree" and Util.tbl_contains(args, "clutch.rex: staged changes discarded by force")
  end, function()
    local res = clutch.update({ force = true })
    T.assert_eq(#res.failed, 1, Util.inspect(res))
    T.assert_true(res.failed[1].error:find("injected failure", 1, true), res.failed[1].error)
  end)
  assert_unchanged(dir, file, before, "commit-tree failed")
  T.assert_eq(snapshot(dir, file).ref, before.ref, "no snapshot without the staged version")
end)

T.test("a forced update whose first write-tree fails changes nothing", function()
  local dir, file = staged_and_edited("sw")
  local before = snapshot(dir, file)
  local first = true
  failing(function(args)
    if args[1] == "write-tree" and first then
      first = false
      return true
    end
    return false
  end, function()
    local res = clutch.update({ force = true })
    T.assert_eq(#res.failed, 1, Util.inspect(res))
    T.assert_true(res.failed[1].error:find("injected failure", 1, true), res.failed[1].error)
  end)
  assert_unchanged(dir, file, before, "write-tree failed")
  T.assert_eq(snapshot(dir, file).ref, before.ref, "no snapshot")
end)

T.test("a forced restore refuses an index with unresolved conflicts", function()
  local _, dir, file = F.installed("um")
  local rel = "lua/um/init.lua"
  -- A merge of two local commits that both change the main file stops at a conflict.
  TestGit.run(dir, { "checkout", "-q", "-b", "side" })
  Fs.write_file(file, "return 'side'\n")
  TestGit.run(dir, { "commit", "-q", "-am", "side" })
  TestGit.run(dir, { "checkout", "-q", "-" })
  Fs.write_file(file, "return 'main'\n")
  TestGit.run(dir, { "commit", "-q", "-am", "main" })
  T.assert_true(not pcall(TestGit.run, dir, { "merge", "-q", "side" }), "the merge stops at a conflict")
  T.assert_true(TestGit.run(dir, { "ls-files", "--unmerged", "--", rel }) ~= "", "the index has conflicts")
  local before = snapshot(dir, file)
  local res = clutch.restore({ force = true })
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(res.failed[1].error:find("unresolved conflicts", 1, true), res.failed[1].error)
  assert_unchanged(dir, file, before, "unmerged index")
  T.assert_true(TestGit.run(dir, { "ls-files", "--unmerged", "--", rel }) ~= "", "still in the merge")
end)

--- Lose the operation lock when the private git dir runs `cmd`, optionally doing `also()`
--- first, and run a forced update, which must raise.
local function lose_lock_at(cmd, also)
  local lost = false
  F.patched(Git, "exec", function(exec)
    return function(args, opts)
      if args[1] == cmd and opts and opts.env and opts.env.GIT_DIR then
        lost = true
        if also then
          also()
        end
      end
      return exec(args, opts)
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
      local ok, err = pcall(clutch.update, { force = true })
      T.assert_true(not ok, "the error is raised")
      T.assert_true(tostring(err):find("injected", 1, true), tostring(err))
    end)
  end)
end

T.test("a forced update that loses the operation lock while it holds the index lock releases it", function()
  local dir, file = staged_and_edited("lw")
  local before = snapshot(dir, file)
  lose_lock_at("write-tree")
  assert_unchanged(dir, file, before, "lost the lock")
end)

T.test("a forced update that loses the operation lock leaves an index lock that isn't its own", function()
  local dir, file = staged_and_edited("lo")
  local lock = Util.join(dir, ".git", "index.lock")
  lose_lock_at("write-tree", function()
    -- Someone removed our lock as stale, and another git command took it.
    os.remove(lock)
    Fs.write_file(lock, "someone else's\n")
  end)
  T.assert_eq(Fs.read_file(lock), "someone else's\n", "the other lock is left alone")
  os.remove(lock)
  F.assert_cleaned_up(dir)
  T.assert_eq(Fs.read_file(file), "return 'unstaged'\n")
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
