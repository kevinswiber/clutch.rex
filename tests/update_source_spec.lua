-- Fetch for Update and Check, including source changes and partial clones.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("update_source")
local eq, check = T.assert_eq, T.assert_true

local function install(name, repo)
  local opts = T.options(Util.join(T.tmp, name))
  T.load({ { name = name, url = repo.url } }, opts, {})
  local result = clutch.install()
  eq(#result.failed, 0, Util.inspect(result.failed))
  return Config.plugins[name]
end

local function preview(p)
  return clutch.check({ plugins = p.name, preview = true })
end

local function no_refs(p)
  eq(TestGit.run(p.dir, { "for-each-ref", "--format=%(refname)", "refs/clutch/check/" }), "")
end

local function thin(name, gone)
  local remote = T.make_repo(name, name)
  TestGit.run(remote.work, { "config", "uploadpack.allowFilter", "true" })
  TestGit.run(remote.work, { "config", "uploadpack.allowAnySHA1InWant", "true" })
  local first = remote.commit("build.sh", "echo old\n")
  TestGit.run(remote.work, { "tag", "v1.0.0" })
  -- Git can send a small edit as a delta against a blob in the
  -- unvisited tip. Leave that base out of this partial clone.
  local payload, value = {}, 117
  for n = 1, 1440 do
    value = (value * 16807) % 2147483647
    payload[n] = ("%08x"):format(value) .. (n % 8 == 0 and "\n" or "")
  end
  local text = table.concat(payload)
  remote.commit("build.sh", text)
  local blob = TestGit.run(remote.work, { "rev-parse", "HEAD:build.sh" })
  local opts = T.options(Util.join(T.tmp, name), { git = { filter = true } })
  local dir = Util.join(opts.root, name)
  TestGit.run(T.tmp, { "clone", "-q", "--filter=blob:none", "--branch", "v1.0.0", remote.url, dir })
  -- For the source switch only the configured source can supply it.
  local old = gone and "file://" .. Util.join(T.tmp, "missing") or remote.url
  if gone then
    TestGit.run(dir, { "remote", "set-url", "origin", old })
  end
  T.load({ { name = name, url = remote.url } }, opts, {})
  local p = Config.plugins[name]
  local latest = remote.commit("build.sh", text .. "echo new\n")
  local function exists()
    local r = Git.read_objects(dir, { "cat-file", "-e", blob })
    return r and r.ok
  end
  eq(TestGit.run(dir, { "rev-parse", "HEAD" }), first)
  check(not exists(), "expected a missing delta base")
  local result = preview(p)
  eq(#result.failed, 0, Util.inspect(result.failed))
  eq(result.preview.target, latest)
  local entry = result.preview.changes[1]
  local lines = assert(entry.diff, entry.note).lines
  eq(lines[#lines], "+ echo new")
  eq(Git.get_origin(dir), old)
  eq(TestGit.run(dir, { "rev-parse", "HEAD" }), first)
  local checked = clutch.check({ plugins = name })
  eq(#checked.failed, 0, Util.inspect(checked.failed))
  local update = clutch.update({ plugins = name })
  eq(#update.failed, 0, Util.inspect(update.failed))
  eq(TestGit.run(dir, { "rev-parse", "HEAD" }), latest)
  eq(Git.get_origin(dir), remote.url)
  no_refs(p)
end

T.test("explicit fetch can complete a thin pack without a local base", function()
  thin("thin", false)
end)
T.test("explicit fetch uses intended source when old origin is gone", function()
  thin("newbase", true)
end)

local function prune(switch)
  local name = switch and "switch" or "stay"
  local old = T.make_repo(name, name)
  local first = old.head()
  TestGit.run(old.work, { "branch", "topic" })
  TestGit.run(old.work, { "tag", "v1.0.0" })
  local p = install(name, old)
  local repo = switch and T.make_repo("fork", "fork") or old
  if not switch then
    TestGit.run(old.work, { "branch", "-d", "topic" })
  end
  TestGit.run(p.dir, { "tag", "v9.0.0" })
  local release = repo.commit("release.txt", "release\n")
  TestGit.run(repo.work, { "branch", "topic/new" })
  TestGit.run(repo.work, { "tag", "v2.0.0" })
  p.url, p.version = repo.url, "*"
  eq(preview(p).preview.target, release)
  local update = clutch.update({ plugins = p.name })
  eq(#update.failed, 0, Util.inspect(update.failed))
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), release)
  eq(TestGit.run(p.dir, { "rev-parse", "refs/remotes/origin/topic/new" }), release)
  eq(TestGit.run(p.dir, { "rev-parse", "refs/tags/v9.0.0" }), first)
  no_refs(p)
end

T.test("Update prunes deleted branches while retaining local tags", function()
  prune(false)
end)
T.test("new source can use a branch prefix from an old source", function()
  prune(true)
end)

local function rejected(name)
  local old = T.make_repo("old_" .. name, "old_" .. name)
  local fork = T.make_repo("new_" .. name, "new_" .. name)
  if name == "conflict" then
    TestGit.run(old.work, { "tag", "v1.0.0" })
  elseif name == "prefix" then
    TestGit.run(old.work, { "tag", "release" })
  elseif name == "parent" then
    TestGit.run(old.work, { "tag", "release/beta" })
  end
  local p = install(name, old)
  local pin = assert(Fs.read_file(Config.options.lockfile))
  p.url = fork.url
  if name == "dirty" then
    assert(Fs.write_file(Util.join(p.dir, "lua", "old_dirty", "init.lua"), "return {}\n"))
  elseif name == "signature" then
    TestGit.run(fork.work, { "tag", "-a", "-m", "unsigned", "v2.0.0" })
    p.version = "*"
    p.verify_signature = true
  elseif name == "prefix" or name == "parent" then
    TestGit.run(fork.work, { "tag", name == "prefix" and "release/beta" or "release" })
  else
    TestGit.run(fork.work, { "tag", "v1.0.0" })
    p.version = "*"
  end
  local update = clutch.update({ plugins = p.name })
  eq(#update.failed, 1, Util.inspect(update))
  check(type(update.failed[1].error) == "string" and update.failed[1].error ~= "")
  if name == "signature" then
    check(update.failed[1].error:find("Signature verification failed", 1, true))
  end
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), old.head())
  eq(Git.incomplete_reason(p), nil)
  eq(Git.get_origin(p.dir), old.url)
  eq(TestGit.run(p.dir, { "rev-parse", "refs/remotes/origin/main" }), old.head())
  eq(Fs.read_file(Config.options.lockfile), pin)
  no_refs(p)
end

for _, refusal in ipairs({ "signature", "conflict", "prefix", "parent", "dirty" }) do
  T.test(refusal .. " refusal keeps the previous source, tracking branch and pin", function()
    rejected(refusal)
  end)
end

T.finish()
