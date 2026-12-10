-- `force=true` restores at the same commit discard edits to tracked files but never delete or
-- overwrite untracked or staged new files, and updates never overwrite an ignored file the target
-- starts tracking, with or without `force=true` (a blocked forced update changes nothing at all).
-- The cases a path-by-path comparison misses are in tests/force_paths_spec.lua.
--
--   tests/run.sh rex tests/force_spec.lua
--   luajit tests/force_spec.lua
--   lua5.4 tests/force_spec.lua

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
local T = require("helpers.build").new("force")

io.stderr:write("Running clutch.rex force tests in " .. _VERSION .. "...\n")

--- Install a fresh plugin `name` and return its repo, dir, and main file.
local function installed(name)
  local repo = T.make_repo(name, name)
  local opts = T.options(Util.join(T.tmp, name))
  T.load({ { url = repo.url, name = name, opts = {} } }, opts, { name })
  T.assert_eq(#clutch.install().failed, 0)
  local dir = Config.plugins[name].dir
  return repo, dir, Util.join(dir, "lua", name, "init.lua")
end

T.test("a same-commit forced restore keeps a local copy left untracked by a staged deletion", function()
  local _, dir, file = installed("sd")
  local head = Git.head_commit(dir)
  TestGit.run(dir, { "rm", "-q", "--cached", "lua/sd/init.lua" })
  Fs.write_file(file, "return 'my copy'\n")
  local res = clutch.restore({ force = true })
  T.assert_eq(Fs.read_file(file), "return 'my copy'\n", "untracked copy not overwritten")
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(res.failed[1].error:find("lua/sd/init.lua", 1, true), res.failed[1].error)
  T.assert_eq(#res.restored, 0, Util.inspect(res))
  T.assert_eq(Git.head_commit(dir), head)
end)

T.test("a same-commit forced restore keeps a staged new file", function()
  local _, dir, file = installed("sa")
  Fs.write_file(Util.join(dir, "new.txt"), "new\n")
  TestGit.run(dir, { "add", "new.txt" })
  Fs.write_file(file, "return 'edit'\n")
  local res = clutch.restore({ force = true })
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(#res.restored, 1, Util.inspect(res))
  T.assert_eq(Fs.read_file(Util.join(dir, "new.txt")), "new\n", "staged new file kept")
  T.assert_true(Fs.read_file(file) ~= "return 'edit'\n", "tracked edit discarded")
end)

T.test("an update never overwrites an ignored file the target starts tracking", function()
  local repo, dir, file = installed("ig")
  repo.commit(".gitignore", "*.log\n")
  T.assert_eq(#clutch.update().failed, 0)
  local before = Git.head_commit(dir)
  -- Upstream starts tracking a path the user's copy ignores.
  Fs.write_file(Util.join(repo.work, "x.log"), "upstream\n")
  TestGit.run(repo.work, { "add", "-f", "x.log" })
  TestGit.run(repo.work, { "commit", "-q", "-m", "track x.log" })
  Fs.write_file(Util.join(dir, "x.log"), "mine\n")

  local res = clutch.update()
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_eq(Fs.read_file(Util.join(dir, "x.log")), "mine\n", "ignored file not overwritten")
  T.assert_eq(Git.head_commit(dir), before)

  Fs.write_file(file, "return 'edit'\n")
  res = clutch.update({ force = true })
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(res.failed[1].error:find("x.log", 1, true), res.failed[1].error)
  T.assert_eq(Fs.read_file(Util.join(dir, "x.log")), "mine\n", "ignored file not overwritten with force")
  T.assert_eq(Fs.read_file(file), "return 'edit'\n", "a blocked forced update keeps tracked edits")
  T.assert_eq(Git.head_commit(dir), before)

  os.remove(Util.join(dir, "x.log"))
  res = clutch.update({ force = true })
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(Fs.read_file(Util.join(dir, "x.log")), "upstream\n")
end)

--- Run `body` with `tbl[key]` replaced by `fn(original)`, restoring it whatever happens.
local function patched(tbl, key, fn, body)
  local original = tbl[key]
  tbl[key] = fn(original)
  local ok, err = pcall(body)
  tbl[key] = original
  if not ok then
    error(err, 0)
  end
end

--- A plugin with a local edit to its main file and an upstream commit that changes another file
--- and adds a new one.
local function edited_behind(name)
  local repo, dir, file = installed(name)
  local before = Git.head_commit(dir)
  repo.commit("lua/" .. name .. "/other.lua", "return 'other'\n")
  local target = repo.commit("lua/" .. name .. "/new.lua", "return 'new'\n")
  Fs.write_file(file, "return 'edit'\n")
  return dir, file, before, target
end

--- After an interrupted forced update: held back, then a second forced update finishes the job.
local function assert_recovers(dir, before, target, name)
  local plugin = Config.plugins[name]
  T.assert_eq(Git.head_commit(dir), before, "HEAD didn't move")
  T.assert_eq(Git.incomplete_reason(plugin), Git.DISCARD_INCOMPLETE, "held back")
  local res = clutch.update()
  T.assert_eq(#res.failed, 1, "an update without force doesn't finish it: " .. Util.inspect(res))
  T.assert_eq(Git.incomplete_reason(plugin), Git.DISCARD_INCOMPLETE, "still held back")
  res = clutch.update({ force = true })
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(Git.head_commit(dir), target)
  T.assert_eq(Util.trim(TestGit.run(dir, { "status", "--porcelain", "--untracked-files=all" })), "")
  T.assert_eq(Git.incomplete_reason(plugin), nil, "no longer held back")
  T.assert_true(not Fs.exists(Util.join(dir, ".git", Git.DISCARD_RECORD)), "record removed")
  -- The edit is still in the discard ref's history.
  local kept = false
  for sha in TestGit.run(dir, { "log", "-g", "--format=%H", Git.DISCARDED_REF }):gmatch("%x+") do
    local ok, content = pcall(TestGit.run, dir, { "show", sha .. ":lua/" .. name .. "/init.lua" })
    kept = kept or (ok and content == "return 'edit'")
  end
  T.assert_true(kept, "edit kept in " .. Git.DISCARDED_REF)
end

T.test("a forced update changes nothing while the repo's index is locked", function()
  local dir, file, before, target = edited_behind("il")
  local lock = Util.join(dir, ".git", "index.lock")
  Fs.write_file(lock, "someone else's\n")
  local res = clutch.update({ force = true })
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(res.failed[1].error:find("index.lock", 1, true), res.failed[1].error)
  T.assert_eq(Fs.read_file(lock), "someone else's\n", "the lock is left alone")
  T.assert_eq(Fs.read_file(file), "return 'edit'\n", "tracked edit kept")
  T.assert_true(not Fs.exists(Util.join(dir, "lua", "il", "new.lua")), "no target file written")
  T.assert_eq(Git.head_commit(dir), before)
  T.assert_eq(Git.incomplete_reason(Config.plugins.il), nil, "not held back: nothing changed")
  os.remove(lock)
  T.assert_eq(Util.trim(TestGit.run(dir, { "status", "--porcelain" })), "M lua/il/init.lua", "index unchanged")
  res = clutch.update({ force = true })
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(Git.head_commit(dir), target)
end)

T.test("a forced update that can't publish its index is held back and finished by the next one", function()
  local dir, _, before, target = edited_behind("ip")
  local private_index = Util.join(dir, ".git", Git.DISCARD_DIR, "index")
  patched(os, "rename", function(rename)
    return function(from, to)
      if from == private_index then
        return nil, "injected failure"
      end
      return rename(from, to)
    end
  end, function()
    local res = clutch.update({ force = true })
    T.assert_eq(#res.failed, 1, Util.inspect(res))
    T.assert_true(res.failed[1].error:find("injected failure", 1, true), res.failed[1].error)
  end)
  T.assert_eq(Fs.read_file(Util.join(dir, "lua", "ip", "new.lua")), "return 'new'\n", "files were at the target")
  T.assert_true(not Fs.exists(Util.join(dir, ".git", "index.lock")), "index lock released")
  assert_recovers(dir, before, target, "ip")
end)

T.test("a forced update that loses the operation lock before publishing its index stops there", function()
  local Oplock = require("clutch.manage.oplock")
  local dir, _, before, target = edited_behind("io")
  local private_index = Util.join(dir, ".git", Git.DISCARD_DIR, "index")
  local lost, published = false, false
  patched(Git, "exec", function(exec)
    return function(args, opts)
      local res = exec(args, opts)
      local env = opts and opts.env
      if args[1] == "checkout" and env and env.GIT_DIR then
        lost = true -- the private checkout wrote the files; the lock is gone before the publish
      end
      return res
    end
  end, function()
    patched(Oplock, "ensure", function(ensure)
      return function()
        if lost then
          error(Oplock.LOST .. " (injected)", 0)
        end
        return ensure()
      end
    end, function()
      patched(os, "rename", function(rename)
        return function(from, to)
          published = published or from == private_index
          return rename(from, to)
        end
      end, function()
        local ok, res = pcall(clutch.update, { force = true })
        T.assert_true(not ok or #res.failed == 1, "the update fails: " .. Util.inspect(res))
      end)
    end)
  end)
  T.assert_true(not published, "the index was not published without the lock")
  T.assert_eq(Fs.read_file(Util.join(dir, "lua", "io", "new.lua")), "return 'new'\n", "files were at the target")
  T.assert_true(not Fs.exists(Util.join(dir, ".git", "index.lock")), "index lock released")
  assert_recovers(dir, before, target, "io")
end)

T.test("a forced update stopped during its checkout is held back and finished by the next one", function()
  local dir, _, before, target = edited_behind("ic")
  patched(Git, "exec", function(exec)
    return function(args, opts)
      local env = opts and opts.env
      if args[1] == "checkout" and env and env.GIT_DIR then
        -- The files change, but the run stops before git writes the index.
        local saved = Fs.read_file(env.GIT_INDEX_FILE)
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
  assert_recovers(dir, before, target, "ic")
end)

T.test("a forced update whose own checkout fails after the discard is held back and finished", function()
  local dir, _, before, target = edited_behind("ir")
  patched(Git, "exec", function(exec)
    return function(args, opts)
      if args[1] == "checkout" and not (opts and opts.env and opts.env.GIT_DIR) then
        return { ok = false, code = 128, stdout = "", stderr = "fatal: Unable to create index.lock" }
      end
      return exec(args, opts)
    end
  end, function()
    local res = clutch.update({ force = true })
    T.assert_eq(#res.failed, 1, Util.inspect(res))
  end)
  assert_recovers(dir, before, target, "ir")
end)

T.finish()
