-- Like tests/force_recovery_spec.lua, for paths whose kind changes: a forced update that dies
-- after its checkout wrote the files but before it published the new index is finished by the
-- next forced update when the checkout added a symlink (also after upstream pointed it
-- elsewhere), turned a file into a directory, or a directory into a file.
--
--   tests/run.sh rex tests/force_recovery_paths_spec.lua
--   luajit tests/force_recovery_paths_spec.lua
--   lua5.4 tests/force_recovery_paths_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Util = require("clutch.core.util")
local T = require("helpers.build").new("force_recovery_paths")
local F = require("helpers.force").new(T)

io.stderr:write("Running clutch.rex force recovery path tests in " .. _VERSION .. "...\n")

T.test("an added symlink", function()
  local dir = F.crash_case("al", {
    change = function(repo)
      return F.commit_link(repo, "link.lua", "lua/al/init.lua")
    end,
    written = function(dir)
      T.assert_eq(F.readlink(Util.join(dir, "link.lua")), "lua/al/init.lua")
    end,
  })
  T.assert_eq(F.readlink(Util.join(dir, "link.lua")), "lua/al/init.lua")
end)

T.test("an added symlink, after upstream pointed it elsewhere", function()
  local dir = F.crash_case("am", {
    change = function(repo)
      return F.commit_link(repo, "link.lua", "lua/am/init.lua")
    end,
    written = function(dir)
      T.assert_eq(F.readlink(Util.join(dir, "link.lua")), "lua/am/init.lua")
    end,
    move_on = function(repo)
      return F.commit_link(repo, "link.lua", "README")
    end,
  })
  T.assert_eq(F.readlink(Util.join(dir, "link.lua")), "README")
end)

T.test("a file that becomes a directory", function()
  local dir = F.crash_case("fd", {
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

T.test("a directory that becomes a file, after upstream changed it again", function()
  local dir = F.crash_case("dd", {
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
end)

T.finish()
