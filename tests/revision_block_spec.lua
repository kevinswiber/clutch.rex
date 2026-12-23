-- A revision review names the program that the spec has Rex run from the revision (`block`), and
-- says whether the revision changes it (docs/decisions.md 43 and 46). Nothing here starts one.
-- tests/revision_block_grant_spec.lua has what an approval of the block allows.
-- tests/preview_block_spec.lua has the kinds of change.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir
  .. "/lua/?.lua;"
  .. root_dir
  .. "/lua/?/init.lua;"
  .. root_dir
  .. "/tests/?.lua;"
  .. package.path

local Fs = require("clutch.core.fs")
local Platform = require("clutch.core.platform")
local Script = require("clutch.script")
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
  eq(report(review, "arguments"), "Hidden. Check them in your Rex config")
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

T.test("an update says whether it changes the program", function()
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
  eq((review()), "The same in both commits. It can use other files")
  repo.commit("bin/weather", "#!/bin/sh\necho two\n")
  local said, result = review()
  eq(said, "Changed in this revision")
  local lines = table.concat(change(result, "bin/weather").diff.lines, "\n")
  check(lines:find("- echo one\n+ echo two", 1, true), lines)

  repo.commit("bin/weather", nil)
  eq((review()), "Removed in this revision. A build, a submodule, or a symbolic link has to supply it")
end)

T.test("the program is compared when the change list is cut short", function()
  local repo, _, reload, _, spec = T.fixture("crowded")
  spec[1].block = "zz/program"
  repo.commit("zz/program", "one\n")
  local p = reload()
  T.install(p)
  p = reload()
  for i = 1, 70 do
    Fs.write_file(Util.join(repo.work, ("file%02d.sh"):format(i)), "x\n")
  end
  repo.commit("zz/program", "two\n")
  local result = T.decide(p, "review", nil, "update")
  check(result.preview.truncated)
  eq(report(result, "program"), "Changed in this revision")
  eq(result.preview.changes[1].path, "zz/program", "listed before the scripts")
  check(result.preview.changes[1].diff)
end)

T.test("a block that isn't valid says that no program runs, and the job record doesn't quote the spec", function()
  local _, _, reload, _, spec = T.fixture("invalid")
  spec[1].block = { program = "bin/p", env = { ["TOKEN=" .. SECRET] = "x" } }
  local p = reload()
  -- With a job, the result also holds the body that the job record keeps.
  local review = require("clutch").revision({ plugin = p.name, action = "review", target = "install", job = "1-2-3" })
  eq(#review.failed, 0, Util.inspect(review))
  check(review.display.body:find("Check `block.env`", 1, true), review.display.body)
  check(not Util.inspect(review):find(SECRET, 1, true), Util.inspect(review))
  eq(report(review, "block"), "No program runs. The block in your Rex config isn't valid. Check `block.env`")
  eq(report(review, "program"), "")
end)

T.test("a review without changes still names the program, and one that isn't approved gets a full review", function()
  local repo, _, reload, _, spec = T.fixture("same")
  repo.commit("bin/weather", "#!/bin/sh\necho one\n")
  local p = reload()
  T.install(p)
  local function review(block)
    spec[1].block = block
    p = reload()
    return T.decide(p, "review", nil, "update")
  end
  local function up_to_date(result)
    check(result.preview.up_to_date)
    eq(result.token, nil)
    eq(#result.preview.changes, 0)
    return result
  end
  eq(report(up_to_date(review(nil)), "block"), "")
  -- On Windows no block starts, so there is nothing to approve.
  if not Platform.windows then
    local result = review("bin/weather")
    check(result.token and result.preview.from_empty, Util.inspect(result))
    check(change(result, "bin/weather").diff)
    T.decide(p, "approve", result.token)
  end
  local named = up_to_date(review("bin/weather"))
  eq(report(named, "block"), "Your Rex config names bin/weather for Rex to run, as the block clutch.same")
  eq(report(named, "program"), "Part of this revision")
  check(report(review("bin/built"), "program"):find("^This commit has no file of that name"))
  check(report(up_to_date(review({ program = 1 })), "block"):find("^No program runs"))
end)

T.finish()
