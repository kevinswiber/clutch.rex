-- Approved proposals are hints. Only a fresh, matching grant authorizes a checkout.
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
local Fs = require("clutch.core.fs")
local Util = require("clutch.core.util")
local Script = require("clutch.script")
local TestGit = require("helpers.git")
local clutch = require("clutch")
local T = require("helpers.revision").new("proposal")
local eq, check = T.assert_eq, T.assert_true

local function status(p)
  for _, entry in ipairs(clutch.status().plugins) do
    if entry.name == p.name then
      return entry
    end
  end
  error("plugin missing from status")
end

local function proposed(p, target, commit)
  local entry = status(p)
  local proposal = assert(entry.approved_proposal, Util.inspect(entry))
  eq(proposal.target, target)
  eq(proposal.commit, commit)
  check(not entry.needs_approval)
  local text = Script.format("status", clutch.status())
  check(text:find(commit:sub(1, 12), 1, true), text)
end

T.test("a missing approved install survives reload but cannot authorize a moved target", function()
  local repo, p, reload = T.fixture("missing")
  local first = repo.head()
  eq(status(p).approved_proposal, nil)
  T.grant(p, "install")
  p = reload()
  proposed(p, "install", first)
  check(not Fs.present(p.dir))
  local repeat_review = T.decide(p, "review", nil, "install")
  eq(repeat_review.token, nil)
  check(repeat_review.preview.approved_for)
  local text = Script.format("revision", repeat_review)
  check(text:find("Run Install", 1, true) and not text:find("token"), text)
  p.build = "echo changed"
  eq(status(p).approved_proposal, nil)
  p.build = nil
  p.branch = "different"
  eq(status(p).approved_proposal, nil)
  p.branch = nil
  p.version = true
  eq(status(p).approved_proposal, nil)
  p.version = nil
  for _, field in ipairs({ "tag", "branch", "commit", "version" }) do
    p[field] = 2
    eq(status(p).approved_proposal, nil)
    p[field] = nil
  end
  repo.commit("changed", "unreviewed")
  proposed(p, "install", first) -- status is offline
  T.denied(clutch.install())
  check(not Fs.present(p.dir))
  check(T.decide(p, "review", nil, "install").token)
  T.decide(p, "revoke")
  eq(status(p).approved_proposal, nil)
  T.denied(clutch.install())
end)

T.test("a mistyped selector cannot turn a saved decision into an error", function()
  local repo, p = T.fixture("mistyped")
  p.branch = 2
  T.grant(p, "install")
  check(Approval.check(p, repo.head()))
  eq(status(p).approved_proposal, nil)
end)

T.test("a lost hint only costs a recheck and a stale hint cannot restore a revoked grant", function()
  local repo, p = T.fixture("hint")
  local path = Approval.path(p) .. ".proposal"
  local pending = T.decide(p, "review", nil, "install")
  local F = require("helpers.force").new(T)
  local tried = false
  F.patched(Fs, "write_file", function(write)
    return function(file, bytes, options)
      if file == path then
        check(options and options.guard)
        tried = true
        return false, "simulated failure writing the hint"
      end
      return write(file, bytes, options)
    end
  end, function()
    check(T.decide(p, "approve", pending.token).saved)
  end)
  check(tried and Approval.check(p, repo.head()))
  eq(status(p).approved_proposal, nil)
  eq(T.decide(p, "review", nil, "install").token, nil)
  proposed(p, "install", repo.head())
  local bytes = assert(Fs.read_file(path))
  for _, bad in ipairs({ "truncated", bytes:rep(4), (bytes:gsub("install", "restore")) }) do
    assert(Fs.write_file(path, bad))
    eq(status(p).approved_proposal, nil)
  end
  T.decide(p, "revoke")
  assert(Fs.write_file(path, bytes))
  eq(status(p).approved_proposal, nil)
  T.denied(clutch.install())
end)

T.test("rechecking a granted update preserves another pending review and grants no new permission", function()
  local repo, p, reload = T.fixture("waiting")
  local before = repo.head()
  T.install(p)
  eq(status(p).approved_proposal, nil)
  local next_head = repo.commit("new", "approved")
  T.grant(p, "update")
  p = reload()
  proposed(p, "update", next_head)
  eq(status(p).full_commit, before)
  local pending = T.decide(p, "review", nil, "current")
  local path = Approval.path(p)
  local bytes = Fs.read_file(path)
  local result = T.decide(p, "review", nil, "update")
  check(result.preview.approved_for and not result.preview.up_to_date)
  eq(result.token, nil)
  eq(Fs.read_file(path), bytes)
  T.decide(p, "skip", pending.token)
  proposed(p, "update", next_head)
  eq(#clutch.update().updated, 1)
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), next_head)
  eq(status(p).approved_proposal, nil)
end)

T.test("Restore follows only the approved pin on this installation", function()
  local repo, p, reload, opts = T.fixture("pinned")
  local first = repo.head()
  local second = repo.commit("new", "later")
  local function pin(commit)
    assert(Fs.write_file(opts.lockfile, assert(Util.json_encode({ [p.name] = { url = p.url, commit = commit } }))))
  end
  pin(first)
  T.grant(p, "restore")
  p = reload()
  proposed(p, "restore", first)
  pin(second)
  eq(status(p).approved_proposal, nil)
  T.denied(clutch.restore())
  check(not Fs.present(p.dir))
  pin(first)
  proposed(p, "restore", first)
  eq(#clutch.restore().failed, 0)
  eq(status(p).approved_proposal, nil)
  eq(status(p).full_commit, first)
end)

T.finish()
