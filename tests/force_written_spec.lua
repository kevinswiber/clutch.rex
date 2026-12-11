-- When a forced run stops after its checkout wrote files: a run killed during its checkout is
-- recovered automatically for files it wrote unconverted, and leaves converted ones to the user;
-- a record from ea57b19 (raw hashes on its `new` lines) still parses; and a run that lost the
-- operation lock while another process removed the plugin creates nothing there.
--
--   tests/run.sh rex tests/force_written_spec.lua
--   luajit tests/force_written_spec.lua
--   lua5.4 tests/force_written_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Oplock = require("clutch.manage.oplock")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("force_written")
local F = require("helpers.force").new(T)
local E = require("helpers.evidence").new(T, F)

io.stderr:write("Running clutch.rex force written-file tests in " .. _VERSION .. "...\n")

T.test("a checkout killed partway is finished automatically for a file it wrote unconverted", function()
  local name = "kp"
  local repo, dir, path, before = E.interrupted(name, { content = "plain\n" }, E.killed_in_checkout)
  T.assert_eq(Fs.read_file(path), "plain\n")
  local target = repo.commit("b.txt", nil)
  F.assert_recovers(dir, before, target, name)
  T.assert_true(not Fs.exists(path), "removed with the path upstream dropped")
end)

T.test("a checkout killed partway leaves a file it converted to the user", function()
  local name = "kc"
  local repo, dir, path, before = E.interrupted(name, E.cases.eol, E.killed_in_checkout)
  local target = repo.commit("b.txt", nil)
  F.assert_left(dir, name, "b.txt")
  T.assert_true(not Fs.exists(path))
  F.assert_recovers(dir, before, target, name)
end)

T.test("a record with raw hashes on its new lines (ea57b19) still parses", function()
  local name = "kr"
  local repo, dir, path, before = E.interrupted(name, { content = "plain\n" }, F.interrupted_update)
  local record = Util.join(dir, ".git", Git.DISCARD_RECORD)
  local data = assert(Fs.read_file(record))
  local old = data:gsub("(new %d+ %x+ %x+)\n", "%1 " .. ("ab"):rep(20) .. "\n")
  T.assert_true(old ~= data, "raw hashes added")
  Fs.write_file(record, old)
  T.assert_eq(#Git.discard_pending(dir), 1, "its target is read")
  local target = repo.commit("b.txt", nil)
  F.assert_recovers(dir, before, target, name)
  T.assert_true(not Fs.exists(path), "taken back by its blob and removed")
end)

T.test("a run that lost the lock after its checkout recreates nothing in a removed plugin", function()
  local name = "kx"
  local repo, dir = F.installed(name)
  repo.commit("b.txt", "plain\n")
  Fs.write_file(Util.join(dir, "lua", name, "init.lua"), "return 'edit'\n")
  local lost = false
  local ok, err
  F.patched(Git, "exec", function(exec)
    return function(args, opts)
      local res, eerr = exec(args, opts)
      if args[1] == "checkout" and opts and opts.env and opts.env.GIT_DIR then
        -- The operation lock is gone, and the new owner cleans the plugin away.
        lost = true
        assert(Fs.rm_rf(dir))
      end
      return res, eerr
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
  T.assert_true(lost, "the checkout ran")
  T.assert_true(not ok, "the operation failed")
  T.assert_true(tostring(err):find(Oplock.LOST, 1, true), tostring(err))
  T.assert_true(not Fs.exists(dir) and not Fs.is_symlink(dir), "nothing at " .. dir)
  T.assert_eq(Config.plugins[name].dir, dir)
end)

T.finish()
