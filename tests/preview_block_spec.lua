-- What a review says about a block's program, by what the two commits have at its path
-- (docs/decisions.md 43 and 46). It compares commits made for it, without a checkout or a fetch.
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
local Git = require("clutch.manage.git")
local Preview = require("clutch.manage.preview")
local Process = require("clutch.core.process")
local Script = require("clutch.script")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local T = require("helpers.build").new("preview_block")
local eq = T.assert_eq

local SECRET = "BLOCK_SECRET"
require("clutch").setup({}, T.options(T.tmp))

-- Commits that hold only what the program's path is about. One `git fast-import` writes them all.
local trees = Util.join(T.tmp, "trees.git")
TestGit.run(T.tmp, { "init", "-q", "--bare", trees })
local COMMITS = {
  none = { "100644 one README" },
  file = { "100755 one bin/weather" },
  plain = { "100644 one bin/weather" },
  link = { "120000 one bin/weather" },
  same_link = { "120000 one bin/weather", "100644 one README" },
  other_link = { "120000 two bin/weather" },
  dir = { "100755 one bin/weather/main" },
  submodule = { "160000 sub bin/weather" },
  case = { "100755 one bin/Weather" },
  case_changed = { "100755 two bin/Weather" },
  case_parent = { "100755 one Bin/weather" },
  case_dir = { "100755 one bin/Weather/main" },
  both = { "100755 one bin/Weather", "100755 one bin/weather" },
  pattern = { "100755 one bin/weather2" },
  accented = { "100755 one bin/caf\195\169" },
}
do
  local names = Util.tbl_keys(COMMITS)
  local out = { "blob\nmark :1\ndata 4\none\n", "blob\nmark :2\ndata 4\ntwo\n" }
  local blobs = { one = ":1", two = ":2", sub = ("a"):rep(40) }
  for i, name in ipairs(names) do
    out[#out + 1] = ("commit refs/heads/%s\nmark :%d\ncommitter t <t@example.invalid> 0 +0000\ndata 0"):format(
      name,
      i + 2
    )
    for _, entry in ipairs(COMMITS[name]) do
      local mode, blob, path = entry:match("^(%d+) (%a+) (.+)$")
      out[#out + 1] = ("M %s %s %s"):format(mode, blobs[blob], path)
    end
    out[#out + 1] = ""
  end
  -- A standalone Lua has no stdin to give, so the shell reads the stream from a file, as in
  -- `TestGit.import`. fast-import takes two letter cases of a path for one when Git ignores case.
  local stream = Util.join(trees, "import.stream")
  assert(Fs.write_file(stream, table.concat(out, "\n") .. "\n"))
  local argv = { assert(Git.shell()), "-c", 'exec "$@" < "$0"', stream }
  Util.list_extend(argv, TestGit.argv({ "-c", "core.ignorecase=false", "fast-import", "--quiet" }))
  local res = Process.exec(argv, { cwd = trees, env = TestGit.env(), timeout = 30 })
  assert(res and res.ok, res and res.stderr)
  local ids = TestGit.run(trees, { "for-each-ref", "--format=%(refname:short) %(objectname)", "refs/heads" })
  for name, id in ids:gmatch("(%S+) (%x+)") do
    COMMITS[name] = id
  end
end

--- What a review from commit `old` to `new` says about `block`, after `label`.
local function said(label, old, new, block)
  local plugin = { name = "trees", url = "https://example.invalid/trees", dir = trees, block = block or "bin/weather" }
  for _, item in ipairs(Script.review_lines(assert(Preview.review(plugin, COMMITS[old], COMMITS[new])))) do
    local text = item.text:match("^  " .. label .. " +(.*)$")
    if text then
      return text
    end
  end
end

local LINK = ". It's a symbolic link, and Clutch doesn't check what it leads to"
local ABSENT = "This commit has no file of that name. A build, a submodule, or a symbolic link has to supply it"
local REMOVED = "Removed in this revision. A build, a submodule, or a symbolic link has to supply it"
local UNKNOWN = "Could not compare it. Check it in the source repository"

T.test("what is wrong with a block is said without quoting it", function()
  for _, case in ipairs({
    { { program = "/usr/bin/env KEY=" .. SECRET .. " bin/p" }, "Check `block.program`" },
    { { program = "bin/p", args = { SECRET, 1 } }, "Check `block.args`" },
    { { program = "bin/p", env = { ["TOKEN_" .. SECRET] = 1 } }, "Check `block.env`" },
    { { program = "bin/p", settings = { [SECRET] = print } }, "Check `block.settings`" },
    { { program = "bin/p", [SECRET] = true }, "It has a field clutch.rex doesn't know" },
    { true, "It should be a path or a table" },
  }) do
    eq(
      said("block", "file", "file", case[1]),
      "No program runs. The block in your Rex config isn't valid. " .. case[2],
      Util.inspect(case[1])
    )
  end
end)

T.test("a program that is or becomes a link, a directory or a submodule is compared as what it is", function()
  for _, case in ipairs({
    { "file", "dir", REMOVED },
    { "file", "submodule", REMOVED },
    { "link", "none", REMOVED },
    { "none", "link", "New in this revision" .. LINK },
    { "file", "link", "Changed in this revision" .. LINK },
    { "link", "other_link", "Changed in this revision" .. LINK },
    { "link", "same_link", "The same in both commits. It can use other files" .. LINK },
    { "link", "file", "Changed in this revision" },
    { "file", "plain", "Changed in this revision" },
    { "dir", "file", "New in this revision" },
    { "none", "dir", ABSENT },
  }) do
    eq(said("program", case[1], case[2]), case[3], case[1] .. " to " .. case[2])
  end
  eq(said("program", "link", "link"), "Part of this revision" .. LINK)
end)

T.test("a program in another letter case is never called absent, new or removed", function()
  for _, case in ipairs({
    { "none", "case" },
    { "case", "none" },
    { "case", "case_changed" },
    { "case", "case" },
    { "file", "case" },
    { "file", "both" },
    { "file", "case_parent" },
    { "none", "case_dir" },
  }) do
    eq(
      said("program", case[1], case[2]),
      "A commit has this path in another letter case, so Clutch can't tell which file runs. "
        .. "Check it in the source repository",
      case[1] .. " to " .. case[2]
    )
  end
  -- What is known of the revision is still said.
  eq(
    said("program", "case", "link"),
    "A commit has this path in another letter case, so Clutch can't tell which file runs. "
      .. "Check it in the source repository"
      .. LINK
  )
  -- What a pattern would match isn't the program.
  eq(said("program", "none", "pattern", "bin/weather?"), ABSENT)
  -- A file system can take two spellings of a letter that isn't ASCII for one name.
  eq(said("program", "accented", "accented", "bin/caf\195\169"), "Part of this revision")
  eq(said("program", "none", "accented", "bin/caf\195\169"), UNKNOWN)
  eq(said("program", "none", "accented", "bin/cafe\204\129"), UNKNOWN)
end)

T.finish()
