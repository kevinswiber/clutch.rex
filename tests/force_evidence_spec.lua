-- What a take-back can't lose. An edit made right after the checkout wrote a file, which the
-- clean filter maps to the same blob as the checkout's output, is never taken back: its bytes
-- aren't the blob. And a file taken back goes into the snapshot as its exact bytes, with no clean
-- filter run on it, even where that filter would map those bytes to something else.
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

T.test("an edit made right after the checkout wrote the file is left to the user", function()
  local name = "en"
  local path
  local case = {
    attributes = "*.txt filter=note\n",
    config = {
      { "filter.note.smudge", "sed s/@/Monday/" },
      { "filter.note.clean", "sed -e s/Monday/@/ -e 's/local note/@/'" },
    },
    content = "Build: @\n",
  }
  local repo, dir, _, before = E.interrupted(name, case, function(d)
    path = Util.join(d, "b.txt")
    F.patched(Git, "exec", function(exec)
      return function(args, opts)
        local res, err = exec(args, opts)
        if args[1] == "checkout" and opts and opts.env and opts.env.GIT_DIR then
          T.assert_eq(Fs.read_file(path), "Build: Monday\n", "the checkout wrote it")
          Fs.write_file(path, "Build: local note\n")
        end
        return res, err
      end
    end, function()
      F.interrupted_update(d)
    end)
  end)
  T.assert_eq(Fs.read_file(path), "Build: local note\n")
  repo.commit("b.txt", nil)
  local res = clutch.update({ force = true })
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(res.failed[1].error:find("b.txt", 1, true), res.failed[1].error)
  T.assert_eq(Fs.read_file(path), "Build: local note\n", "the edit is still there")
  T.assert_eq(Git.incomplete_reason(Config.plugins[name]), Git.DISCARD_INCOMPLETE, "held back")
  T.assert_eq(Git.head_commit(dir), before)
end)

T.test("a file taken back enters the snapshot as its bytes, with no clean filter run", function()
  local name = "es"
  -- Only a clean filter: the checkout writes the blob's bytes, which the filter would change.
  local case = {
    attributes = "*.txt filter=strip\n",
    config = { { "filter.strip.clean", "sed s/Monday/@/" } },
    content = "Build: Monday\n",
    written = function(s)
      return s == "Build: Monday\n"
    end,
  }
  local repo, dir, path = E.interrupted(name, case, F.interrupted_update)
  local target = repo.commit("b.txt", nil)
  local res = clutch.update({ force = true })
  local discarded = E.blob_at(dir, Git.DISCARDED_REF, "b.txt")
  T.assert_eq(discarded, "Build: Monday\n", "the snapshot holds the exact bytes")
  -- Git compares the file through the clean filter, sees a change, and refuses to remove it:
  -- the file stays and the plugin is held back until the user moves it.
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(res.failed[1].error:find("clean filter", 1, true), res.failed[1].error)
  T.assert_eq(Fs.read_file(path), "Build: Monday\n", "the file is still there")
  T.assert_eq(Git.incomplete_reason(Config.plugins[name]), Git.DISCARD_INCOMPLETE, "held back")
  T.assert_true(Git.head_commit(dir) ~= target)
end)

T.finish()
