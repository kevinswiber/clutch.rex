-- Fixtures for the self-update tests: local upstream repos and a fake clutch.rex checkout.
--
-- A test points `Config.me` at a clone made here, so clutch.rex manages that clone as itself
-- and never touches the real working tree. Fixture git goes through helpers.git.
--
--   local Fixture = require("helpers.me_fixture")
--   local fx = Fixture.new(tmp_root)          -- calls TestGit.setup(tmp_root)
--   local up = fx.upstream("clutch.rex")      -- file:// repo whose name makes it clutch.rex
--   local dir = fx.clone(up.url, Util.join(opts.root, "clutch.rex"))

local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")

local M = {}

---@param tmp_root string
function M.new(tmp_root)
  TestGit.setup(tmp_root)
  local fx = {}

  --- An upstream repo at <tmp>/upstream/<name> with one commit.
  function fx.upstream(name)
    local work = Util.join(tmp_root, "upstream", name)
    Fs.mkdir_p(Util.join(work, "lua"))
    Fs.write_file(Util.join(work, "lua", "marker.lua"), "return 1\n")
    TestGit.run(work, { "init", "-q", "-b", "main" })
    TestGit.run(work, { "add", "-A" })
    TestGit.run(work, { "commit", "-q", "-m", "initial" })
    local repo = { work = work, url = "file://" .. work, first = TestGit.run(work, { "rev-parse", "HEAD" }) }
    function repo.commit(content, msg, tag)
      Fs.write_file(Util.join(work, "lua", "marker.lua"), content)
      TestGit.run(work, { "commit", "-q", "-am", msg })
      if tag then
        TestGit.run(work, { "tag", tag })
      end
      return TestGit.run(work, { "rev-parse", "HEAD" })
    end
    return repo
  end

  --- Clone `url` to `dir`, optionally reset to `commit`.
  function fx.clone(url, dir, commit)
    Fs.mkdir_p(Util.dirname(dir))
    TestGit.run(tmp_root, { "clone", "-q", url, dir })
    if commit then
      TestGit.run(dir, { "reset", "-q", "--hard", commit })
    end
    return dir
  end

  function fx.head(dir)
    return Git.rev_parse(dir, "HEAD")
  end

  --- setup() options with every path under `base`.
  function fx.options(base)
    return {
      root = Util.join(base, "root"),
      config_dir = Util.join(base, "cfg"),
      lockfile = Util.join(base, "cfg", "clutch-lock.json"),
      state_dir = Util.join(base, "state"),
      git = { filter = false },
      actions = { enabled = false },
      install = { missing = false },
    }
  end

  function fx.read_lock(opts)
    return Util.json_decode(assert(Fs.read_file(opts.lockfile)))
  end

  return fx
end

return M
