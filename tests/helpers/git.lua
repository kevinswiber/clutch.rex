-- Hermetic git for test fixtures.
--
-- Every git command that a test runs to build fixture repositories goes through this
-- module, so the developer's or CI runner's git configuration can't leak in: no system
-- or global config, a throwaway HOME, a pinned identity, `main` as the default branch,
-- no auto-gc, and no commit/tag signing.
--
-- Usage (after the test has put `<root>/lua` and `<root>/tests` on package.path):
--
--   local TestGit = require("helpers.git")
--   TestGit.setup(tmp_root)               -- once, creates <tmp_root>/git-home
--   local sha = TestGit.run(dir, { "rev-parse", "HEAD" })
--
-- The code under test (lua/clutch/...) is not affected by this module. Tests that need
-- clutch's own git calls to be hermetic must run them in a child process with
-- `TestGit.env()` (see tests/bootstrap_spec.lua).

local Fs = require("clutch.core.fs")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")

local M = {}

M.NAME = "clutch.rex tests"
M.EMAIL = "tests@clutch.invalid"

-- `-c` overrides that come before every subcommand.
M.CONFIG = {
  "user.name=" .. M.NAME,
  "user.email=" .. M.EMAIL,
  "init.defaultBranch=main",
  "gc.auto=0",
  "commit.gpgsign=false",
  "tag.gpgsign=false",
  "core.autocrlf=false",
}

---@type string?
M.home = nil

--- Create the throwaway HOME that git sees. Safe to call more than once.
---@param tmp_root string
---@return string home
function M.setup(tmp_root)
  local home = Util.join(tmp_root, "git-home")
  Fs.mkdir_p(home)
  M.home = home
  return home
end

--- Environment for hermetic git. `extra` entries override the defaults.
---@param extra? table<string, string>
---@return table<string, string>
function M.env(extra)
  assert(M.home, "helpers.git: call setup(tmp_root) first")
  local env = {
    HOME = M.home,
    XDG_CONFIG_HOME = Util.join(M.home, ".config"),
    GIT_CONFIG_NOSYSTEM = "1",
    GIT_CONFIG_GLOBAL = "/dev/null",
    GIT_AUTHOR_NAME = M.NAME,
    GIT_AUTHOR_EMAIL = M.EMAIL,
    GIT_COMMITTER_NAME = M.NAME,
    GIT_COMMITTER_EMAIL = M.EMAIL,
    GIT_TERMINAL_PROMPT = "0",
  }
  for k, v in pairs(extra or {}) do
    env[k] = v
  end
  return env
end

--- Full argv for a hermetic git invocation.
---@param args string[]
---@return string[]
function M.argv(args)
  local git = Process.find_git()
  assert(git, "helpers.git: `git` not found")
  local argv = { git }
  for _, kv in ipairs(M.CONFIG) do
    argv[#argv + 1] = "-c"
    argv[#argv + 1] = kv
  end
  for _, a in ipairs(args) do
    argv[#argv + 1] = a
  end
  return argv
end

--- Run git in `dir`; raise on failure, return trimmed stdout.
---@param dir string
---@param args string[]
---@return string
function M.run(dir, args)
  local res, err = Process.exec(M.argv(args), { cwd = dir, timeout = 60, env = M.env() })
  if not (res and res.ok) then
    error(
      "git " .. table.concat(args, " ") .. " failed in " .. tostring(dir) .. ": " .. tostring(err or (res and res.stderr)),
      2
    )
  end
  return Util.trim(res.stdout)
end

return M
