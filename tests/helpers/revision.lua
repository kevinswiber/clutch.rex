-- Shared disposable checkouts for revision approval tests.
local Config = require("clutch.core.config")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")

local M = {}
function M.new(label)
  local T = require("helpers.build").new(label)
  local eq = T.assert_eq
  local function fixture(name, build)
    local repo = T.make_repo(name, name)
    local options = T.options(Util.join(T.tmp, name), { security = { require_revision_approval = true } })
    local spec = { { name = name, url = repo.url, opts = {}, build = build } }
    local function reload()
      T.load(spec, options, { name })
      return Config.plugins[name]
    end
    return repo, reload(), reload, options, spec
  end

  local function decide(p, action, token, target)
    local result = clutch.revision({ plugin = p.name, action = action, token = token, target = target })
    eq(#result.failed, 0, Util.inspect(result))
    return result
  end

  T.fixture = fixture
  T.decide = decide
  function T.grant(p, target)
    local review = decide(p, "review", nil, target)
    decide(p, "approve", review.token)
    return review
  end
  function T.install(p)
    local review = T.grant(p, "install")
    local result = clutch.install({ plugins = p.name })
    eq(#result.installed, 1, Util.inspect(result))
    return review
  end
  function T.denied(result)
    eq(#result.failed, 1, Util.inspect(result))
    return result.failed[1].error
  end

  -- The three below are for config-load files, where building fixtures counts towards Rex's
  -- 5 seconds: each starts as few commands as it can.

  --- A checkout of `files` under `opts.root`, cloned from a new repo with all of them in one
  --- commit. Returns the repo's URL and the commit.
  ---@param opts table
  ---@param name string
  ---@param files table<string, string>
  ---@return string url
  ---@return string commit
  function T.checkout(opts, name, files)
    local dir = Util.join(T.tmp, name .. ".git")
    local commit = TestGit.import(dir, { { message = "initial", files = files } })[1]
    local url = "file://" .. dir
    TestGit.run(T.tmp, { "clone", "-q", url, Util.join(opts.root, name) })
    return url, commit
  end

  --- Grant the spec entry `p` its checked-out `commit`, through the local receipt under the
  --- real lock and without a network job. `Config.setup` comes first.
  ---@param p table
  ---@param commit string
  function T.approve_at(p, commit)
    local Approval = require("clutch.manage.approval")
    require("clutch.manage.oplock").with_lock(function()
      local token = assert(Approval.review(p, "current", { current = commit, target = commit, host = "test" }))
      return assert(Approval.approve(p, assert(Approval.pending(p, token)), commit, commit))
    end, error)
  end

  -- The two commands that read HEAD where `Git.head_commit` can't (a reftable checkout):
  -- `Git.current_commit`'s and the strict checks'.
  local HEAD_READS = {
    ["--git-dir=.git rev-parse --verify HEAD^{commit}"] = true,
    ["rev-parse --verify -q HEAD"] = true,
  }

  --- Count the Git commands the library runs while `fn` does: `fn` gets the counts, which go on
  --- changing. `calls` is every command but a read of HEAD in a checkout whose HEAD the files
  --- don't give, and `origins` is the origin lookups. `Git.exec` is put back also when `fn` fails.
  ---@param fn fun(n: { calls: integer, origins: integer })
  function T.count_git(fn)
    local Git = require("clutch.manage.git")
    local exec = Git.exec
    local n = { calls = 0, origins = 0 }
    Git.exec = function(args, options)
      if args[1] == "remote" and args[2] == "get-url" then
        n.origins = n.origins + 1
      end
      local cwd = options and options.cwd
      local reads_head = HEAD_READS[table.concat(args, " ")] and cwd and not Git.head_commit(cwd)
      if not reads_head then
        n.calls = n.calls + 1
      end
      return exec(args, options)
    end
    local ok, err = pcall(fn, n)
    Git.exec = exec
    if not ok then
      error(err, 0)
    end
  end
  return T
end
return M
