-- Raw hashes are of the bytes the checkout actually wrote, so a file that matches some other
-- rendering of its blob is not taken back: attributes the target changed (eol=lf to eol=crlf),
-- or a filter that renders differently each time. A run killed during its checkout has no raw
-- hashes yet, so its files are left to the user, as is a record without them.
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
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("force_written")
local F = require("helpers.force").new(T)
local E = require("helpers.evidence").new(T, F)

io.stderr:write("Running clutch.rex force written-bytes tests in " .. _VERSION .. "...\n")

for _, kind in ipairs({ "smudge", "eol" }) do
  T.test("a checkout killed partway with " .. kind .. " conversion leaves its file to the user", function()
    local name = "ek" .. kind
    local repo, dir, path, before = E.interrupted(name, E.cases[kind], E.killed_in_checkout)
    local record = Fs.read_file(Util.join(dir, ".git", Git.DISCARD_RECORD))
    T.assert_true(record:find("\nnew %d+ %x+ %x+\n") or record:find("\nnew %d+ %x+ %x+$"), "no raw hash: " .. record)
    local target = repo.commit("b.txt", nil)
    local res = clutch.update({ force = true })
    T.assert_eq(#res.failed, 1, Util.inspect(res))
    T.assert_true(res.failed[1].error:find("b.txt", 1, true), res.failed[1].error)
    T.assert_eq(Fs.read_file(path), E.cases[kind].written, "the file is left as it is")
    T.assert_eq(Git.incomplete_reason(Config.plugins[name]), Git.DISCARD_INCOMPLETE, "held back")
    os.remove(path)
    F.assert_recovers(dir, before, target, name)
  end)

end

T.test("recovery leaves an edit after the target changed the file's eol attribute", function()
  local name = "ea"
  local repo, dir, file = F.installed(name, { [".gitattributes"] = "*.txt eol=lf\n" })
  local before = Git.head_commit(dir)
  Fs.write_file(Util.join(repo.work, ".gitattributes"), "*.txt eol=crlf\n")
  repo.commit("data.txt", "one\ntwo\n")
  Fs.write_file(file, "return 'edit'\n")
  F.interrupted_update(dir)
  local path = Util.join(dir, "data.txt")
  T.assert_eq(Fs.read_file(path), "one\r\ntwo\r\n", "the checkout wrote CRLF")
  Fs.write_file(path, "one\ntwo\n")
  repo.commit("data.txt", nil)
  local res = clutch.update({ force = true })
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(res.failed[1].error:find("data.txt", 1, true), res.failed[1].error)
  T.assert_eq(Fs.read_file(path), "one\ntwo\n", "the edit is still there")
  T.assert_eq(Git.incomplete_reason(Config.plugins[name]), Git.DISCARD_INCOMPLETE, "held back")
  T.assert_eq(Git.head_commit(dir), before)
end)

T.test("recovery leaves an edit when the filter renders differently each time", function()
  local name = "ec"
  local counter = Util.join(T.tmp, "ec-counter")
  local repo, dir, file = F.installed(name, { [".gitattributes"] = "*.txt filter=ctr\n" })
  E.configure(dir, {
    {
      "filter.ctr.smudge",
      ('f=%q; n=$(( $(cat "$f" 2>/dev/null || echo 0) + 1 )); echo $n > "$f"; sed "s/@/day$n/"'):format(counter),
    },
    { "filter.ctr.clean", "sed s/day[0-9]*/@/" },
  })
  local before = Git.head_commit(dir)
  repo.commit("data.txt", "Build: @\n")
  Fs.write_file(file, "return 'edit'\n")
  F.interrupted_update(dir)
  local path = Util.join(dir, "data.txt")
  local written = Fs.read_file(path)
  T.assert_true(written:find("^Build: day%d+\n$"), written)
  -- The edit is another rendering of the same blob: the first, when the checkout wrote the second.
  local edit = written == "Build: day1\n" and "Build: day2\n" or "Build: day1\n"
  Fs.write_file(path, edit)
  repo.commit("data.txt", nil)
  local res = clutch.update({ force = true })
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(res.failed[1].error:find("data.txt", 1, true), res.failed[1].error)
  T.assert_eq(Fs.read_file(path), edit, "the edit is still there")
  T.assert_eq(Git.incomplete_reason(Config.plugins[name]), Git.DISCARD_INCOMPLETE, "held back")
  T.assert_eq(Git.head_commit(dir), before)
end)

T.test("a record without raw hashes leaves the file to the user", function()
  local name = "eo"
  local repo, dir, file = F.installed(name)
  repo.commit("b.txt", "plain\n")
  Fs.write_file(file, "return 'edit'\n")
  F.interrupted_update(dir)
  -- A record as written before raw hashes: drop them.
  local record = Util.join(dir, ".git", Git.DISCARD_RECORD)
  Fs.write_file(record, (Fs.read_file(record):gsub("(new %d+ %x+ %x+) %x+\n", "%1\n")))
  local target = repo.commit("b.txt", nil)
  local res = clutch.update({ force = true })
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(res.failed[1].error:find("b.txt", 1, true), res.failed[1].error)
  T.assert_eq(Fs.read_file(Util.join(dir, "b.txt")), "plain\n")
  os.remove(Util.join(dir, "b.txt"))
  res = clutch.update({ force = true })
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(Git.head_commit(dir), target)
end)

T.finish()
