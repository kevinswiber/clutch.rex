-- A revision review names the program that the spec has Rex run from the revision (`block`), and
-- says whether the revision changes it (docs/decisions.md 43 and 46). Nothing here starts one.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir
  .. "/lua/?.lua;"
  .. root_dir
  .. "/lua/?/init.lua;"
  .. root_dir
  .. "/tests/?.lua;"
  .. package.path

local Script = require("clutch.script")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local T = require("helpers.revision").new("rev_block")
local eq, check = T.assert_eq, T.assert_true

local SECRET = "BLOCK_SECRET"

--- The report's lines that start with `label`, without it, in one piece.
local function report(result, label)
  local found = {}
  for _, item in ipairs(Script.review_lines(result.preview)) do
    local text = item.text:match("^  " .. label .. " +(.*)$")
    if text then
      found[#found + 1] = text
    end
  end
  return table.concat(found, "\n")
end

--- What the review says about the file at `path`.
local function change(result, path)
  for _, c in ipairs(result.preview.changes) do
    if c.path == path then
      return c
    end
  end
end

T.test("the first review names the program and shows its text, but not what the config passes to it", function()
  local repo, _, reload, _, spec = T.fixture("first", { "make", SECRET })
  repo.commit("bin/weather", "#!/bin/sh\necho sunny\n")
  spec[1].block = {
    program = "bin/weather",
    args = { SECRET },
    env = { KEY = SECRET },
    settings = { key = SECRET },
  }
  local p = reload()
  local review = T.decide(p, "review", nil, "install")
  eq(
    report(review, "block"),
    "Your Rex config names bin/weather for Rex to run with arguments, as the block clutch.first"
  )
  eq(report(review, "program"), "Part of this revision")
  local file = change(review, "bin/weather")
  check(file.diff and table.concat(file.diff.lines, "\n"):find("+ echo sunny", 1, true), Util.inspect(file))
  check(not Util.inspect(review):find(SECRET, 1, true))

  -- Without the block the same file is only a path, and nothing says that it runs.
  spec[1].block = nil
  p = reload()
  review = T.decide(p, "review", nil, "install")
  eq(report(review, "block") .. report(review, "program"), "")
  eq(change(review, "bin/weather").note, "path only")
end)

T.test("an update says whether it changes the program, also when the program isn't a file in it", function()
  local repo, _, reload, _, spec = T.fixture("moving")
  repo.commit("bin/weather", "#!/bin/sh\necho one\n")
  spec[1].block = "bin/weather"
  local p = reload()
  T.install(p)
  p = reload()

  local function review()
    local result = T.decide(p, "review", nil, "update")
    eq(report(result, "block"), "Your Rex config names bin/weather for Rex to run, as the block clutch.moving")
    return report(result, "program"), result
  end

  repo.commit("README.md", "more\n")
  eq((review()), "The same file in both commits. It can use other files")
  repo.commit("bin/weather", "#!/bin/sh\necho two\n")
  local said, result = review()
  eq(said, "Changed in this revision")
  local lines = table.concat(change(result, "bin/weather").diff.lines, "\n")
  check(lines:find("- echo one\n+ echo two", 1, true), lines)

  -- Set modes in the index, which works on Windows too.
  local oid = TestGit.run(repo.work, { "rev-parse", "HEAD:bin/weather" })
  local function commit_as(mode)
    TestGit.run(repo.work, { "update-index", "--add", "--cacheinfo", mode .. "," .. oid .. ",bin/weather" })
    TestGit.run(repo.work, { "commit", "-q", "-m", mode })
  end
  commit_as("120000")
  eq((review()), "A symbolic link in this revision. Clutch doesn't check what it leads to")
  commit_as("100755")
  T.grant(p, "update")
  eq(#require("clutch").update().updated, 1)
  commit_as("100644")
  eq((review()), "Changed in this revision", "the executable bit alone")

  TestGit.run(repo.work, { "reset", "-q", "--hard" })
  repo.commit("bin/weather", nil)
  eq((review()), "Removed in this revision. A build, a submodule, or a symbolic link has to supply it")
  spec[1].block = "bin/built"
  p = reload()
  result = T.decide(p, "review", nil, "update")
  eq(
    report(result, "program"),
    "This commit has no file of that name. A build, a submodule, or a symbolic link has to supply it"
  )
  repo.commit("bin/built", "new\n")
  spec[1].block = "bin/built"
  p = reload()
  eq(report(T.decide(p, "review", nil, "update"), "program"), "New in this revision")
  spec[1].block = "bin"
  p = reload()
  eq(
    report(T.decide(p, "review", nil, "update"), "program"),
    "This commit has no file of that name. A build, a submodule, or a symbolic link has to supply it",
    "a directory"
  )
end)

T.test("the program is compared when the change list is cut short", function()
  local repo, _, reload, _, spec = T.fixture("crowded")
  spec[1].block = "zz/program"
  repo.commit("zz/program", "one\n")
  local p = reload()
  T.install(p)
  p = reload()
  for i = 1, 70 do
    require("clutch.core.fs").write_file(Util.join(repo.work, ("file%02d.sh"):format(i)), "x\n")
  end
  repo.commit("zz/program", "two\n")
  local result = T.decide(p, "review", nil, "update")
  check(result.preview.truncated)
  eq(report(result, "program"), "Changed in this revision")
  eq(result.preview.changes[1].path, "zz/program", "listed before the scripts")
  check(result.preview.changes[1].diff)
end)

T.test("a block that can't be declared as written says that no program runs, and why", function()
  local _, _, reload, _, spec = T.fixture("invalid")
  spec[1].block = { program = "../elsewhere" }
  local p = reload()
  local review = T.decide(p, "review", nil, "install")
  local said = report(review, "block")
  check(said:find("^No program runs%. The block in your Rex config isn't valid: `%.%./elsewhere` isn't"), said)
  eq(report(review, "program"), "")
end)

T.finish()
