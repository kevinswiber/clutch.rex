-- A forced update that dies after its checkout changed files but before it published the new
-- index is held back, an update without `force` refuses to touch it, and the next forced update
-- finishes the job with nothing left over: for an added, a modified, and a deleted file, also
-- when upstream has moved on to another commit in between, and for a checkout that stopped
-- after writing its own index. The failed run reports a change, so the background run reloads
-- and holds the plugin back; a forced restore does the same. Symlinks and paths that change
-- between file and directory are in tests/force_recovery_paths_spec.lua.
--
--   tests/run.sh rex tests/force_recovery_spec.lua
--   luajit tests/force_recovery_spec.lua
--   lua5.4 tests/force_recovery_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Script = require("clutch.script")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("force_recovery")
local F = require("helpers.force").new(T)

io.stderr:write("Running clutch.rex force recovery tests in " .. _VERSION .. "...\n")

T.test("an added file", function()
  F.crash_case("af", {
    change = function(repo)
      return repo.commit("added.txt", "upstream\n")
    end,
    written = function(dir)
      T.assert_eq(Fs.read_file(Util.join(dir, "added.txt")), "upstream\n")
    end,
  })
end)

T.test("an added file, after upstream dropped it again", function()
  local dir = F.crash_case("ad", {
    change = function(repo)
      return repo.commit("stale.txt", "upstream\n")
    end,
    written = function(dir)
      T.assert_eq(Fs.read_file(Util.join(dir, "stale.txt")), "upstream\n")
    end,
    move_on = function(repo)
      repo.commit("stale.txt", nil)
      return repo.commit("later.txt", "later\n")
    end,
  })
  T.assert_true(not Fs.exists(Util.join(dir, "stale.txt")), "the interrupted run's file is gone")
end)

T.test("a modified file, after upstream changed it again", function()
  local dir = F.crash_case("mf", {
    extra = { ["data.txt"] = "old\n" },
    change = function(repo)
      return repo.commit("data.txt", "new\n")
    end,
    written = function(dir)
      T.assert_eq(Fs.read_file(Util.join(dir, "data.txt")), "new\n")
    end,
    move_on = function(repo)
      return repo.commit("data.txt", "newer\n")
    end,
  })
  T.assert_eq(Fs.read_file(Util.join(dir, "data.txt")), "newer\n")
end)

T.test("a deleted file", function()
  local dir = F.crash_case("df", {
    extra = { ["gone.txt"] = "old\n" },
    change = function(repo)
      return repo.commit("gone.txt", nil)
    end,
    written = function(dir)
      T.assert_true(not Fs.exists(Util.join(dir, "gone.txt")))
    end,
  })
  T.assert_true(not Fs.exists(Util.join(dir, "gone.txt")))
end)

T.test("a checkout that stopped after writing its own index", function()
  F.crash_case("ki", {
    change = function(repo)
      return repo.commit("added.txt", "upstream\n")
    end,
    interrupt = function(dir)
      local res
      F.patched(Git, "exec", function(exec)
        return function(args, opts)
          if args[1] == "checkout" and opts and opts.env and opts.env.GIT_DIR then
            -- Git finishes, index included, but is killed before it exits.
            exec(args, opts)
            return { ok = false, code = 137, stdout = "", stderr = "killed" }
          end
          return exec(args, opts)
        end
      end, function()
        res = clutch.update({ force = true })
      end)
      T.assert_eq(#res.failed, 1, Util.inspect(res))
      T.assert_true(res.failed[1].error:find("held back", 1, true), res.failed[1].error)
      return res
    end,
    written = function(dir)
      T.assert_eq(Fs.read_file(Util.join(dir, "added.txt")), "upstream\n")
    end,
    -- Killed before it recorded what it wrote: the added file is the user's to move.
    left = "added.txt",
  })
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

T.finish()
