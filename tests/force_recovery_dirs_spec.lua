-- Like tests/force_recovery_spec.lua, for paths that change between file and directory: a
-- forced update that dies after its checkout wrote the files but before it published the new
-- index is finished by the next forced update, also after upstream changed the path again.
-- Git's checks differ with `core.ignorecase` (on by default on macOS, off on Linux): with it
-- off, git refuses a checkout from the old HEAD when the index already has a file where HEAD
-- has a directory (which a forced update without a crash hit too), so each case runs with both.
--
--   tests/run.sh rex tests/force_recovery_dirs_spec.lua
--   luajit tests/force_recovery_dirs_spec.lua
--   lua5.4 tests/force_recovery_dirs_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("force_recovery_dirs")
local F = require("helpers.force").new(T)

io.stderr:write("Running clutch.rex force recovery directory tests in " .. _VERSION .. "...\n")

for _, ic in ipairs({ false, true }) do
  local sfx = ic and "i" or "s"

  T.test(
    "a forced update with no crash turns a directory into a file (core.ignorecase=" .. tostring(ic) .. ")",
    function()
      local repo, dir, file = F.installed("ok" .. sfx, { ["thing/inside.txt"] = "in a dir\n" })
      TestGit.run(dir, { "config", "core.ignorecase", tostring(ic) })
      Fs.rm_rf(Util.join(repo.work, "thing"))
      local target = repo.commit("thing", "a file\n")
      Fs.write_file(file, "return 'edit'\n")
      local res = clutch.update({ force = true })
      T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
      T.assert_eq(Git.head_commit(dir), target)
      T.assert_eq(TestGit.run(dir, { "symbolic-ref", "--short", "HEAD" }), "main", "on the branch")
      T.assert_eq(Fs.read_file(Util.join(dir, "thing")), "a file\n")
      T.assert_eq(Util.trim(TestGit.run(dir, { "status", "--porcelain", "--untracked-files=all" })), "")
      F.assert_cleaned_up(dir)
    end
  )

  T.test("a file that becomes a directory (core.ignorecase=" .. tostring(ic) .. ")", function()
    local dir = F.crash_case("fd" .. sfx, {
      ignorecase = ic,
      extra = { ["thing"] = "a file\n" },
      change = function(repo)
        os.remove(Util.join(repo.work, "thing"))
        return repo.commit("thing/inside.txt", "in a dir\n")
      end,
      written = function(dir)
        T.assert_eq(Fs.read_file(Util.join(dir, "thing", "inside.txt")), "in a dir\n")
      end,
    })
    T.assert_eq(Fs.read_file(Util.join(dir, "thing", "inside.txt")), "in a dir\n")
  end)

  T.test(
    "a directory that becomes a file, after upstream changed it again (core.ignorecase=" .. tostring(ic) .. ")",
    function()
      local dir = F.crash_case("dm" .. sfx, {
        ignorecase = ic,
        extra = { ["thing/inside.txt"] = "in a dir\n" },
        change = function(repo)
          Fs.rm_rf(Util.join(repo.work, "thing"))
          return repo.commit("thing", "a file\n")
        end,
        written = function(dir)
          T.assert_eq(Fs.read_file(Util.join(dir, "thing")), "a file\n")
        end,
        move_on = function(repo)
          return repo.commit("thing", "a newer file\n")
        end,
      })
      T.assert_eq(Fs.read_file(Util.join(dir, "thing")), "a newer file\n")
    end
  )
end

T.finish()
