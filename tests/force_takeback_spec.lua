-- After an interrupted forced run, the next one takes a file back only when its raw bytes are
-- the recorded blob. A file the checkout converted (`ident`, eol, a smudge filter) never is, so
-- it always needs the user to move it, edited or not; the plugin stays held back and the error
-- names it. A file whose bytes are the blob is taken back, and the snapshot holds those bytes.
-- (A file an earlier run added and a later one changed: tests/force_recovery_paths_spec.lua.)
--
--   tests/run.sh rex tests/force_takeback_spec.lua
--   luajit tests/force_takeback_spec.lua
--   lua5.4 tests/force_takeback_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("force_takeback")
local F = require("helpers.force").new(T)
local E = require("helpers.evidence").new(T, F)

io.stderr:write("Running clutch.rex force take-back tests in " .. _VERSION .. "...\n")

for _, kind in ipairs({ "ident", "eol", "smudge" }) do
  T.test("a file the checkout converted (" .. kind .. ") needs the user, even unedited", function()
    local name = "ct" .. kind
    local repo, dir, path, before = E.interrupted(name, E.cases[kind], F.interrupted_update)
    -- Upstream drops the path, so nothing else would stop the next run from removing it.
    local target = repo.commit("b.txt", nil)
    F.assert_left(dir, name, "b.txt")
    T.assert_true(not Fs.exists(path), "moved out by the user")
    F.assert_recovers(dir, before, target, name)
  end)
end

T.test("a converted file edited back to the blob's bytes is taken back, bytes kept", function()
  local name = "cb"
  local repo, dir, path, before = E.interrupted(name, E.cases.eol, F.interrupted_update)
  Fs.write_file(path, "one\ntwo\n")
  local target = repo.commit("b.txt", nil)
  local res = clutch.update({ force = true })
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(Git.head_commit(dir), target)
  T.assert_true(not Fs.exists(path), "removed with the path upstream dropped")
  T.assert_eq(E.blob_at(dir, Git.DISCARDED_REF, "b.txt"), "one\ntwo\n", "the snapshot has those exact bytes")
  T.assert_eq(Git.incomplete_reason(Config.plugins[name]), nil)
  T.assert_true(before ~= target)
end)

T.finish()
