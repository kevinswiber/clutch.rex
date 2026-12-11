-- The evidence recovery takes a file back on: the raw hash of the bytes the interrupted run's
-- checkout wrote, hashed from the file after the checkout and recorded before the index is
-- published. A file that now renders the same under changed conversion settings (a smudge
-- filter, line endings) is not enough; an interrupted publication, after the hashes were
-- recorded, is still finished automatically. (tests/force_written_spec.lua: runs without hashes.)
--
--   tests/run.sh rex tests/force_evidence_spec.lua
--   luajit tests/force_evidence_spec.lua
--   lua5.4 tests/force_evidence_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("force_evidence")
local F = require("helpers.force").new(T)
local E = require("helpers.evidence").new(T, F)

io.stderr:write("Running clutch.rex force evidence tests in " .. _VERSION .. "...\n")

for _, kind in ipairs({ "smudge", "eol" }) do
  local case = E.cases[kind]

  T.test("recovery leaves an edit that renders as the recorded file after a " .. kind .. " change", function()
    local name = "ev" .. kind
    local repo, dir, path, before = E.interrupted(name, case, F.interrupted_update)
    Fs.write_file(path, case.edit)
    E.configure(dir, case.after)
    local target = repo.commit("b.txt", nil)
    local res = clutch.update({ force = true })
    T.assert_eq(#res.failed, 1, Util.inspect(res))
    local err = res.failed[1].error
    T.assert_true(err:find("b.txt", 1, true) and err:find("nothing changed", 1, true), err)
    T.assert_eq(Fs.read_file(path), case.edit, "the edit is still there")
    T.assert_eq(Git.incomplete_reason(Config.plugins[name]), Git.DISCARD_INCOMPLETE, "held back")
    T.assert_eq(Git.head_commit(dir), before)
    F.assert_cleaned_up(dir)
    os.remove(path)
    res = clutch.update({ force = true })
    T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
    T.assert_eq(Git.head_commit(dir), target)
  end)
end

for _, kind in ipairs({ "smudge", "eol" }) do
  T.test("an interrupted publication with " .. kind .. " conversion is finished automatically", function()
    local name = "ep" .. kind
    local repo, dir, path, before = E.interrupted(name, E.cases[kind], F.interrupted_update)
    local target = repo.commit("b.txt", nil)
    F.assert_recovers(dir, before, target, name)
    T.assert_true(not Fs.exists(path), "removed with the path upstream dropped")
  end)
end

T.finish()
