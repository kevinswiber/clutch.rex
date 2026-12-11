-- A forced discard snapshots from a copy of the index, so it needs the whole index first: one
-- that is there but can't be read in full, or a copy that doesn't match it, stops the run with
-- nothing changed (no index file at all is an empty index).
--
--   tests/run.sh rex tests/force_index_spec.lua
--   luajit tests/force_index_spec.lua
--   lua5.4 tests/force_index_spec.lua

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
local T = require("helpers.build").new("force_index")
local F = require("helpers.force").new(T)

io.stderr:write("Running clutch.rex force index tests in " .. _VERSION .. "...\n")

--- Everything a failed forced run must leave as it was.
local function snapshot(dir, rel)
  local ok, ref = pcall(TestGit.run, dir, { "rev-parse", "--verify", "-q", Git.DISCARDED_REF })
  return {
    head = Git.head_commit(dir),
    file = Fs.read_file(Util.join(dir, rel)),
    index = TestGit.run(dir, { "ls-files", "--stage" }),
    ref = ok and ref or nil,
  }
end

-- How reading the real index fails: at open, during the read, or short of its size.
local failures = {
  open = function(path)
    return nil, path .. ": Input/output error", 5
  end,
  read = function()
    return {
      read = function()
        return nil, "Input/output error", 5
      end,
      seek = function()
        return 0
      end,
      close = function()
        return true
      end,
    }
  end,
  short = function(path, open)
    local f = open(path, "rb")
    local data = f:read("*a")
    local size = f:seek("end")
    f:close()
    return {
      read = function()
        return data:sub(1, math.floor(#data / 2))
      end,
      seek = function()
        return size
      end,
      close = function()
        return true
      end,
    }
  end,
}

for _, how in ipairs({ "open", "read", "short" }) do
  T.test("a forced update that can't read the whole index changes nothing (" .. how .. ")", function()
    local name = "ix" .. how
    -- The only extra file is staged one way and edited another, and upstream deletes it.
    local repo, dir = F.installed(name, { ["doomed.txt"] = "upstream\n" })
    Fs.write_file(Util.join(dir, "doomed.txt"), "staged\n")
    TestGit.run(dir, { "add", "doomed.txt" })
    Fs.write_file(Util.join(dir, "doomed.txt"), "working\n")
    repo.commit("doomed.txt", nil)
    local before = snapshot(dir, "doomed.txt")
    local index = Util.join(dir, ".git", "index")
    local res
    F.patched(io, "open", function(open)
      return function(path, mode)
        if path == index and (mode == nil or mode:sub(1, 1) == "r") then
          return failures[how](path, open)
        end
        return open(path, mode)
      end
    end, function()
      res = clutch.update({ force = true })
    end)
    T.assert_eq(#res.failed, 1, Util.inspect(res))
    T.assert_eq(#res.updated, 0, Util.inspect(res))
    T.assert_true(res.failed[1].error:find("can't read the index (nothing changed)", 1, true), res.failed[1].error)
    local now = snapshot(dir, "doomed.txt")
    T.assert_eq(now.head, before.head, "HEAD")
    T.assert_eq(now.file, "working\n", "the working copy")
    T.assert_eq(now.index, before.index, "the staged version")
    T.assert_eq(now.ref, before.ref, "no snapshot")
    T.assert_eq(Git.incomplete_reason(Config.plugins[name]), nil, "not held back")
    F.assert_cleaned_up(dir)
  end)
end

T.test("a forced update checks its copy of the index", function()
  local repo, dir = F.installed("ic", { ["doomed.txt"] = "upstream\n" })
  Fs.write_file(Util.join(dir, "doomed.txt"), "working\n")
  repo.commit("doomed.txt", nil)
  local before = snapshot(dir, "doomed.txt")
  local res
  F.patched(Fs, "write_file", function(write_file)
    return function(path, content)
      if F.private_index(dir, path) then
        return write_file(path, content:sub(1, 12))
      end
      return write_file(path, content)
    end
  end, function()
    res = clutch.update({ force = true })
  end)
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(res.failed[1].error:find("copy of the index", 1, true), res.failed[1].error)
  local now = snapshot(dir, "doomed.txt")
  T.assert_eq(now.file, "working\n")
  T.assert_eq(now.index, before.index)
  T.assert_eq(now.ref, before.ref)
  F.assert_cleaned_up(dir)
end)

T.finish()
