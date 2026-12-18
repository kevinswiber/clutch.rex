-- Check the startup gate against a real config load, before init or handler registration.
-- clutch-test: config-load
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir
  .. "/lua/?.lua;"
  .. root_dir
  .. "/lua/?/init.lua;"
  .. root_dir
  .. "/tests/?.lua;"
  .. package.path

local Approval = require("clutch.manage.approval")
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Oplock = require("clutch.manage.oplock")
local Spec = require("clutch.core.spec")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local T = require("helpers.revision").new("rev_load")
local eq, check = T.assert_eq, T.assert_true

T.test("metadata, init and lazy registration wait for consent even at a locked commit", function()
  local repo = T.make_repo("gated", "gated")
  local tip = repo.commit("clutch.lua", "return { opts = { reviewed = true } }\n")
  local opts = T.options(T.tmp, { security = { require_revision_approval = true, strict_lockfile = true } })
  TestGit.run(T.tmp, { "clone", "-q", repo.url, Util.join(opts.root, "gated") })
  local function pin(commit)
    assert(Fs.write_file(opts.lockfile, assert(Util.json_encode({ gated = { commit = commit, url = repo.url } }))))
  end
  pin(tip)
  local ran = 0
  local spec = {
    {
      name = "gated",
      url = repo.url,
      opts = {},
      lazy = true,
      actions = { { name = "gated_test", run = function() end } },
      init = function()
        ran = ran + 1
      end,
    },
    {
      name = "parent",
      lazy = true,
      virtual = true,
      dependencies = { "gated" },
      init = function()
        ran = ran + 1
      end,
    },
  }
  local function load()
    T.load(spec, opts, { "gated" })
    return Config.plugins.gated
  end
  local p = load()
  eq(ran, 0)
  check(p._.pkg_unavailable)
  eq(Spec.resolve_opts(p).reviewed, nil)
  check(Config.spec.incomplete_metadata)
  check(Config.plugins.parent._.held_back)
  check(not p._.registered or not p._.registered.actions.gated_test)
  check(not pcall(require, "gated"))
  -- Exercise the local receipt under the real lock, without a network job.
  Oplock.with_lock(function()
    local token = assert(Approval.review(p, "current", { current = tip, target = tip, host = "test" }))
    return assert(Approval.approve(p, assert(Approval.pending(p, token)), tip, tip))
  end, error)
  pin(string.rep("a", 40))
  p = load()
  eq(ran, 0, "revision approval cannot override the independent pin")
  check(p._.held_back)
  eq(Spec.resolve_opts(p).reviewed, nil)
  pin(tip)
  p = load()
  eq(ran, 2)
  check(p._.registered.actions.gated_test)
  check(not p._.loaded)
  eq(Spec.resolve_opts(p).reviewed, true)
  Oplock.with_lock(function()
    return assert(Approval.revoke(p, "test"))
  end, error)
  check(not pcall(require, "gated"))
  eq(rawget(_G, "__gated"), nil)
  opts.pkg = { enabled = false }
  opts.security.strict_lockfile = false
  opts.security.require_revision_approval = "typo"
  p = load()
  check(p._.held_back)
  eq(ran, 2, "disabling metadata cannot remove the gate")
  check(not p._.loaded)
end)

T.finish()
