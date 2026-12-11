-- What `.git` a plugin has, as the config load sees it with file opens only: a `gitdir:` file
-- or no `.git` holds nothing back; an unfinished discard record does; a `.git` that can't be
-- searched, or is neither a git directory nor a `gitdir:` file, holds a managed plugin back.
--
-- clutch-test: config-load (tests/run.sh runs this file with `rex config check`; see AGENTS.md)
--
--   rex config check tests/hold_back_load_spec.lua
--   luajit tests/hold_back_load_spec.lua
--   lua5.4 tests/hold_back_load_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local T = require("helpers.build").new("hold_back_load")

io.stderr:write("Running clutch.rex hold-back (load) tests in " .. _VERSION .. "...\n")

T.test("the hold-back check tells the kinds of .git apart without starting a process", function()
  local base = Util.join(T.tmp, "kinds")
  local function plugin(name, git)
    local dir = Util.join(base, name)
    Fs.mkdir_p(dir)
    if git == "dir" or git == "record" or git == "unsearchable" then
      Fs.write_file(Util.join(dir, ".git", "HEAD"), "ref: refs/heads/main\n")
    elseif type(git) == "string" then
      Fs.write_file(Util.join(dir, ".git"), git)
    end
    if git == "record" then
      Fs.write_file(Util.join(dir, ".git", Git.DISCARD_RECORD), "target " .. ("a"):rep(40) .. "\n")
    end
    return { name = name, dir = dir }
  end
  local cases = {
    { plugin("gitfile", "gitdir: /nowhere/x.git\n"), nil },
    { plugin("none", nil), nil },
    { plugin("clean", "dir"), nil },
    { plugin("record", "record"), Git.DISCARD_INCOMPLETE },
    { plugin("odd", "not a git file\n"), Git.GIT_UNREADABLE or "held back" },
    { plugin("unsearchable", "unsearchable"), Git.GIT_UNREADABLE or "held back" },
  }
  local unsearchable = Util.join(base, "unsearchable", ".git")
  assert(Process.exec({ "/bin/chmod", "a-x", unsearchable }).ok)
  local started = 0
  local exec = Process.exec
  Process.exec = function(...)
    started = started + 1
    return exec(...)
  end
  local ok, err = pcall(function()
    for _, c in ipairs(cases) do
      T.assert_eq(Git.incomplete_reason(c[1]), c[2], c[1].name)
    end
  end)
  Process.exec = exec
  assert(Process.exec({ "/bin/chmod", "a+x", unsearchable }).ok)
  if not ok then
    error(err, 0)
  end
  T.assert_eq(started, 0, "no process started")
end)

T.finish()
