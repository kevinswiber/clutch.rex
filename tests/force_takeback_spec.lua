-- After an interrupted forced run, the next one takes back only files holding exactly the bytes
-- that run's checkout wrote, with `ident`, eol, and other conversions applied. A file that
-- differs is left for the user, the plugin stays held back, and the error names it.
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
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("force_takeback")
local F = require("helpers.force").new(T)

io.stderr:write("Running clutch.rex force take-back tests in " .. _VERSION .. "...\n")

-- Files a checkout converts on the way out: what the interrupted run wrote, and an edit whose
-- bytes differ but which git's clean conversion maps back to the same blob.
local conversions = {
  ident = {
    attributes = "*.txt ident\n",
    content = "Version $Id$\n",
    written = function(s)
      return s:find("^Version %$Id: %x+ %$\n$") ~= nil
    end,
    edit = "Version $Id: edited by hand $\n",
  },
  eol = {
    attributes = "*.txt text eol=crlf\n",
    content = "one\ntwo\n",
    written = function(s)
      return s == "one\r\ntwo\r\n"
    end,
    edit = "one\ntwo\n",
  },
}

for _, kind in ipairs({ "ident", "eol" }) do
  local conv = conversions[kind]

  --- Install, add `conv.txt` upstream, and interrupt a forced update to it.
  local function interrupted(name)
    local repo, dir, file = F.installed(name, { [".gitattributes"] = conv.attributes })
    local before = Git.head_commit(dir)
    repo.commit("conv.txt", conv.content)
    Fs.write_file(file, "return 'edit'\n")
    F.interrupted_update(dir)
    local path = Util.join(dir, "conv.txt")
    T.assert_true(conv.written(Fs.read_file(path)), "the checkout converted it: " .. tostring(Fs.read_file(path)))
    return repo, dir, path, before
  end

  T.test("recovery leaves a file it wrote with " .. kind .. " conversion once it was edited", function()
    local name = "ce" .. kind
    local repo, dir, path, before = interrupted(name)
    Fs.write_file(path, conv.edit)
    -- Upstream drops the path, so nothing else would stop the next run from removing it.
    local target = repo.commit("conv.txt", nil)
    local record = Fs.read_file(Util.join(dir, ".git", Git.DISCARD_RECORD))
    local res = clutch.update({ force = true })
    T.assert_eq(#res.failed, 1, Util.inspect(res))
    local err = res.failed[1].error
    T.assert_true(err:find("conv.txt", 1, true) and err:find("nothing changed", 1, true), err)
    T.assert_eq(Fs.read_file(path), conv.edit, "the edited file is still there")
    T.assert_eq(Fs.read_file(Util.join(dir, ".git", Git.DISCARD_RECORD)), record, "record kept")
    T.assert_eq(Git.incomplete_reason(Config.plugins[name]), Git.DISCARD_INCOMPLETE, "still held back")
    T.assert_eq(Git.head_commit(dir), before)
    F.assert_cleaned_up(dir)
    -- Once the user moves it away, the next forced run finishes.
    os.remove(path)
    res = clutch.update({ force = true })
    T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
    T.assert_eq(Git.head_commit(dir), target)
    T.assert_eq(Util.trim(TestGit.run(dir, { "status", "--porcelain", "--untracked-files=all" })), "")
  end)

  T.test("recovery takes back a file it wrote with " .. kind .. " conversion", function()
    local name = "ct" .. kind
    local repo, dir, path, before = interrupted(name)
    local target = repo.commit("conv.txt", nil)
    F.assert_recovers(dir, before, target, name)
    T.assert_true(not Fs.exists(path), "removed with the path upstream dropped")
  end)
end

T.finish()
