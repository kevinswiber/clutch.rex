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
      "git "
        .. table.concat(args, " ")
        .. " failed in "
        .. tostring(dir)
        .. ": "
        .. tostring(err or (res and res.stderr)),
      2
    )
  end
  return Util.trim(res.stdout)
end

-- Stage a real mode-120000 entry without requiring Windows symlink privileges.
-- With core.symlinks=false Git checks it out as a file containing the target.
function M.stage_link(work, rel, target)
  local path = Util.join(work, rel)
  os.remove(path)
  assert(Fs.write_file(path, target))
  local blob = M.run(work, { "hash-object", "-w", "--no-filters", rel })
  M.run(work, { "update-index", "--add", "--cacheinfo", "120000," .. blob .. "," .. rel })
  -- Match the work tree to the index so a later git add -A preserves the link.
  M.run(work, { "checkout-index", "--force", "--", rel })
end

local import_seq = 0

--- Add commits to branch `main` of the bare repo `dir` with a single `git fast-import`, rather
--- than a few git processes per commit. `dir` is created (`git init --bare`) when missing; its
--- parent must exist. Each commit is `{ files = { [path] = content }, message = string,
--- tag? = string }`: it changes those files on top of the previous commit (the branch's tip
--- for the first one, if `dir` existed) and gets a lightweight tag when `tag` is set. Returns
--- the commits' SHAs, in order. Clone it through `file://<dir>`.
---@param dir string
---@param commits {files: table<string, string>, message: string, tag?: string}[]
---@return string[]
function M.import(dir, commits)
  -- Plain Lua checks and writes: each Fs call that touches a directory starts a process.
  local head = io.open(Util.join(dir, "HEAD"), "r")
  local fresh = head == nil
  if head then
    head:close()
  else
    M.run(Util.dirname(dir), { "init", "-q", "--bare", "-b", "main", dir })
  end
  import_seq = import_seq + 1
  local stream_path = Util.join(dir, "import-" .. import_seq .. ".stream")
  local marks_path = Util.join(dir, "import-" .. import_seq .. ".marks")
  local out = {}
  local function data(s)
    out[#out + 1] = "data " .. #s .. "\n" .. s .. "\n"
  end
  local ident = M.NAME .. " <" .. M.EMAIL .. ">"
  for i, c in ipairs(commits) do
    out[#out + 1] = "commit refs/heads/main\nmark :" .. i .. "\n"
    -- Distinct, increasing commit times, as commits made one after another would have.
    out[#out + 1] = ("committer %s %d +0000\n"):format(ident, 1700000000 + import_seq * 1000 + i)
    data(c.message)
    if i == 1 and not fresh then
      -- Continue from the branch's tip (a repo made here always has the branch).
      out[#out + 1] = "from refs/heads/main^0\n"
    end
    local paths = {}
    for path in pairs(c.files) do
      paths[#paths + 1] = path
    end
    table.sort(paths)
    for _, path in ipairs(paths) do
      out[#out + 1] = "M 100644 inline " .. path .. "\n"
      data(c.files[path])
    end
    out[#out + 1] = "\n"
    if c.tag then
      out[#out + 1] = "reset refs/tags/" .. c.tag .. "\nfrom :" .. i .. "\n\n"
    end
  end
  local f = assert(io.open(stream_path, "wb"))
  f:write(table.concat(out))
  f:close()
  local argv = { assert(require("clutch.manage.git").shell()), "-c", 'exec "$@" < "$0"', stream_path }
  for _, a in ipairs(M.argv({ "fast-import", "--quiet", "--export-marks=" .. marks_path })) do
    argv[#argv + 1] = a
  end
  local res, err = Process.exec(argv, { cwd = dir, timeout = 60, env = M.env() })
  if not (res and res.ok) then
    error("git fast-import failed in " .. dir .. ": " .. tostring(err or (res and res.stderr)), 2)
  end
  local shas = {}
  for mark, sha in (Fs.read_file(marks_path) or ""):gmatch(":(%d+) (%x+)") do
    shas[tonumber(mark)] = sha
  end
  os.remove(stream_path)
  os.remove(marks_path)
  return shas
end

return M
