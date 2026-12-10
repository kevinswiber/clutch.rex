-- Shared fixture for the git lifecycle suites (tests/git_spec.lua, tests/git_restore_spec.lua):
-- three upstream repos and the spec and options that manage them.
--
--   plug-a    one commit; its build counts how often it ran
--   plug-b    one commit; pinned
--   plug-ver  0.9.0, then tags v1.0.0, v1.2.0, and v2.0.0; `version = "^1.0"`
--
-- Usage (after TestGit.setup(tmp_root)):
--
--   local L = require("helpers.lifecycle").new(tmp_root)
--   clutch.setup(L.spec, L.opts)
--   clutch.install()
--   L.built()            -- how many times plug-a's build ran

local Fs = require("clutch.core.fs")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")

local M = {}

---@param tmp_root string
function M.new(tmp_root)
  local L = {}

  -- Bare upstreams built with one `git fast-import` each (see TestGit.import).
  local function repo(name)
    local dir = Util.join(tmp_root, "remote_" .. name)
    return { dir = dir, url = "file://" .. dir }
  end
  local function file(rel, content, message, tag)
    return { files = { [rel] = content }, message = message, tag = tag }
  end

  L.repo_a, L.repo_b, L.repo_v = repo("plug-a"), repo("plug-b"), repo("plug-ver")
  L.repo_a.first_commit = TestGit.import(L.repo_a.dir, {
    file("lua/plug_a.lua", "return { version = 1 }\n", "initial commit"),
  })[1]
  L.repo_b.first_commit = TestGit.import(L.repo_b.dir, {
    file("lua/plug_b.lua", "return { version = 1 }\n", "initial commit"),
  })[1]
  local shas = TestGit.import(L.repo_v.dir, {
    file("lua/plug_ver.lua", "return { ver = '0.9.0' }\n", "initial commit"),
    file("lua/plug_ver.lua", "return { ver = '1.0.0' }\n", "v1.0.0", "v1.0.0"),
    file("lua/plug_ver.lua", "return { ver = '1.2.0' }\n", "v1.2.0", "v1.2.0"),
    file("lua/plug_ver.lua", "return { ver = '2.0.0' }\n", "v2.0.0", "v2.0.0"),
  })
  L.repo_v.first_commit, L.v10, L.v12, L.v20 = shas[1], shas[2], shas[3], shas[4]

  L.plug_root = Util.join(tmp_root, "git_root")
  local cfg_dir = Util.join(tmp_root, "git_cfg")
  L.lock_path = Util.join(cfg_dir, "clutch-lock.json")

  local built_count = 0
  function L.built()
    return built_count
  end

  L.spec = {
    {
      url = L.repo_a.url,
      name = "plug-a",
      build = function(p)
        built_count = built_count + 1
        Fs.write_file(Util.join(p.dir, ".built"), tostring(built_count))
      end,
    },
    {
      url = L.repo_b.url,
      name = "plug-b",
      pin = true,
    },
    {
      url = L.repo_v.url,
      name = "plug-ver",
      version = "^1.0",
    },
  }

  L.opts = {
    root = L.plug_root,
    config_dir = cfg_dir,
    lockfile = L.lock_path,
    state_dir = Util.join(cfg_dir, "state"),
    git = { filter = false },
    actions = { enabled = false },
    install = { missing = false },
  }

  --- Push a new commit to each upstream; plug-ver's is tagged v1.3.0. Returns plug-a's and
  --- plug-ver's new commits.
  function L.push_updates()
    local a_second = TestGit.import(L.repo_a.dir, {
      file("lua/plug_a.lua", "return { version = 2 }\n", "second commit on a"),
    })[1]
    TestGit.import(L.repo_b.dir, { file("lua/plug_b.lua", "return { version = 2 }\n", "second commit on b") })
    local v13 = TestGit.import(L.repo_v.dir, {
      file("lua/plug_ver.lua", "return { ver = '1.3.0' }\n", "v1.3.0", "v1.3.0"),
    })[1]
    return a_second, v13
  end

  --- Commit of each plugin, by name, as status() reports it.
  function L.commits(status)
    local by_name = {}
    for _, p in ipairs(status.plugins) do
      by_name[p.name] = p.full_commit
    end
    return by_name
  end

  return L
end

return M
