-- Like tests/force_recovery_spec.lua, for paths whose kind changes: a forced update that dies
-- after its checkout wrote the files but before it published the new index is finished by the
-- next forced update when the checkout added a symlink (also after upstream pointed it
-- elsewhere), and when a second interrupted run changed a file the first one added. Paths that
-- change between file and directory are in tests/force_recovery_dirs_spec.lua.
--
--   tests/run.sh rex tests/force_recovery_paths_spec.lua
--   luajit tests/force_recovery_paths_spec.lua
--   lua5.4 tests/force_recovery_paths_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Util = require("clutch.core.util")
local T = require("helpers.build").new("force_recovery_paths")
local F = require("helpers.force").new(T)

io.stderr:write("Running clutch.rex force recovery path tests in " .. _VERSION .. "...\n")

-- With core.symlinks=false, Git materializes a plain file containing the
-- target. Recovery requires a matching kind too, so first verify the refusal
-- and move that file aside as instructed before checking the retry.
local function written_link(dir, name)
  local path = Util.join(dir, "link.lua")
  T.assert_eq(F.readlink(path), "lua/" .. name .. "/init.lua")
  if not Fs.is_symlink(path) then
    T.assert_eq(require("helpers.git").run(dir, { "config", "--bool", "core.symlinks" }), "false")
    F.assert_left(dir, name, "link.lua")
  end
end

T.test("an added symlink", function()
  local dir = F.crash_case("al", {
    change = function(repo)
      return F.commit_link(repo, "link.lua", "lua/al/init.lua")
    end,
    written = function(dir)
      written_link(dir, "al")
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
      written_link(dir, "am")
    end,
    move_on = function(repo)
      return F.commit_link(repo, "link.lua", "README")
    end,
  })
  T.assert_eq(F.readlink(Util.join(dir, "link.lua")), "README")
end)

T.test("recovery after two interrupted runs takes back a file the second one changed", function()
  local name = "c2"
  local repo, dir, file = F.installed(name)
  local before = Git.head_commit(dir)
  repo.commit("f.txt", "one\n")
  Fs.write_file(file, "return 'edit'\n")
  F.interrupted_update(dir)
  T.assert_eq(Fs.read_file(Util.join(dir, "f.txt")), "one\n")
  -- Upstream changes the file the first run added, and the second run is interrupted too.
  local target = repo.commit("f.txt", "two\n")
  F.interrupted_update(dir)
  T.assert_eq(Fs.read_file(Util.join(dir, "f.txt")), "two\n")
  F.assert_recovers(dir, before, target, name)
  T.assert_eq(Fs.read_file(Util.join(dir, "f.txt")), "two\n")
end)

T.finish()
