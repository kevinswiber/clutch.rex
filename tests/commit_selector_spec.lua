-- A hexadecimal commit selects an object, even after Update imports tags.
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
local T = require("helpers.build").new("commit_selector")
local eq, check = T.assert_eq, T.assert_true

local function install(name, url, commit)
  local opts = T.options(Util.join(T.tmp, name))
  T.load({ { name = name, url = url, commit = commit } }, opts, {})
  local result = clutch.install()
  eq(#result.failed, 0, Util.inspect(result.failed))
  return Config.plugins[name]
end

local function preview(p)
  return clutch.check({ plugins = p.name, preview = true })
end

local function no_refs(p)
  eq(TestGit.run(p.dir, { "for-each-ref", "refs/clutch/check/" }), "")
end

T.test("a tag named after a short commit cannot redirect Update, Build or the pin", function()
  local repo = T.make_repo("collision", "collision")
  local p = install("collision", repo.url)
  local chosen = repo.commit("build.sh", "echo chosen\n")
  local other = repo.commit("build.sh", "echo other\n")
  local prefix = chosen:sub(1, 12)
  TestGit.run(repo.work, { "tag", prefix, other })
  p.commit = prefix
  local built
  p.build = function()
    built = Fs.read_file(Util.join(p.dir, "build.sh"))
  end
  local result = preview(p)
  eq(#result.failed, 0, Util.inspect(result.failed))
  eq(result.preview.target, chosen)
  eq(built, nil)
  local update = clutch.update({ plugins = p.name })
  eq(#update.failed, 0, Util.inspect(update.failed))
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), chosen)
  eq(built, "echo chosen\n")
  local lock = assert(Fs.read_file(Config.options.lockfile))
  eq(assert(Util.json_decode(lock))[p.name].commit, chosen)
  eq(TestGit.run(p.dir, { "rev-parse", "refs/tags/" .. prefix }), other)

  -- The tag now exists locally during Check and Preview too.
  eq(preview(p).preview.target, chosen)
  eq(#clutch.check({ plugins = p.name }).up_to_date, 1)
  p.commit = prefix:upper()
  eq(preview(p).preview.target, chosen)
  p.commit, p.tag = nil, prefix
  eq(preview(p).preview.target, other)
  no_refs(p)
  local fresh = install("fresh", repo.url, prefix)
  eq(TestGit.run(fresh.dir, { "rev-parse", "HEAD" }), chosen)
end)

local function refused(p, reason)
  local head = TestGit.run(p.dir, { "rev-parse", "HEAD" })
  local pin = assert(Fs.read_file(Config.options.lockfile))
  local built = false
  p.build = function()
    built = true
  end
  for _, result in ipairs({ preview(p), clutch.check({ plugins = p.name }), clutch.update({ plugins = p.name }) }) do
    eq(#result.failed, 1, Util.inspect(result.failed))
    if reason then
      check(result.failed[1].error:find(reason, 1, true), result.failed[1].error)
    end
    eq(result.preview, nil)
  end
  eq(built, false)
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), head)
  eq(Fs.read_file(Config.options.lockfile), pin)
  no_refs(p)
end

T.test("a symbolic commit cannot select a stale tracking branch in Preview", function()
  local repo = T.make_repo("symbolic", "symbolic")
  local p = install("symbolic", repo.url)
  local chosen = repo.commit("build.sh", "echo new\n")
  p.commit = "origin/main"
  refused(p, "hexadecimal")
  -- A Git revision expression must not go through rev-parse either.
  for _, selector in ipairs({ "HEAD", "HEAD~1", "refs/remotes/origin/main", "main", "" }) do
    local target, why = Git.resolve_target({ dir = p.dir, commit = selector })
    eq(target, nil)
    check(why and why:find("hexadecimal", 1, true), why)
  end
  p.commit, p.branch = nil, "main"
  local built
  p.build = function()
    built = Fs.read_file(Util.join(p.dir, "build.sh"))
  end
  eq(preview(p).preview.target, chosen)
  eq(#clutch.update({ plugins = p.name }).failed, 0)
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), chosen)
  eq(built, "echo new\n")
end)

T.test("a fresh Install refuses symbolic commit selectors", function()
  local repo = T.make_repo("symbolicinstall", "symbolicinstall")
  local opts = T.options(Util.join(T.tmp, "symbolicinstall"))
  T.load({ { name = "symbolicinstall", url = repo.url, commit = "HEAD" } }, opts, {})
  local result = clutch.install()
  eq(#result.failed, 1)
  check(result.failed[1].error:find("hexadecimal", 1, true), result.failed[1].error)
  eq(Fs.present(Config.plugins.symbolicinstall.dir), false)
end)

T.test("a matching local tag does not supply a nonexistent commit", function()
  local repo = T.make_repo("missing", "missing")
  local prefix = "bad0bad0bad0bad0"
  TestGit.run(repo.work, { "tag", prefix })
  local p = install("missing", repo.url)
  p.commit = prefix
  refused(p)
end)

T.test("a fresh partial clone can install a full commit ID outside the fetched branches and tags", function()
  local repo = T.make_repo("unlisted", "unlisted")
  TestGit.run(repo.work, { "config", "uploadpack.allowFilter", "true" })
  TestGit.run(repo.work, { "config", "uploadpack.allowAnySHA1InWant", "true" })
  local first = repo.head()
  TestGit.run(repo.work, { "checkout", "-q", "--detach" })
  local chosen = repo.commit("build.sh", "echo chosen\n")
  TestGit.run(repo.work, { "update-ref", "refs/pull/1/head", chosen })
  TestGit.run(repo.work, { "checkout", "-q", "main" })
  TestGit.run(repo.work, { "tag", chosen, first })
  local opts = T.options(Util.join(T.tmp, "unlisted"), { git = { filter = true } })
  T.load({ { name = "unlisted", url = repo.url, commit = chosen, pin = true } }, opts, {})
  local result = clutch.install()
  eq(#result.failed, 0, Util.inspect(result.failed))
  local p = Config.plugins.unlisted
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), chosen)
  eq(Fs.read_file(Util.join(p.dir, "build.sh")), "echo chosen\n")
  eq(TestGit.run(p.dir, { "rev-parse", "refs/tags/" .. chosen }), first)
end)

T.test("a tag cannot break a tie between two object IDs", function()
  -- One fast-import gives us a deterministic history with real short ID collisions.
  local dir = Util.join(T.tmp, "ambiguous.git")
  local commits = {}
  for i = 1, 1024 do
    commits[i] = { message = "commit " .. i, files = {} }
  end
  local seen, prefix = {}, nil
  for _, sha in ipairs(TestGit.import(dir, commits)) do
    local short = sha:sub(1, 4)
    if seen[short] then
      prefix = short
      break
    end
    seen[short] = sha
  end
  assert(prefix, "expected two objects with a common prefix")
  TestGit.run(dir, { "tag", prefix, seen[prefix] })
  local p = install("ambiguous", "file://" .. dir)
  -- The later commit stays cached but is no longer reachable upstream.
  -- Measure ambiguity before filtering by the fetched refs.
  TestGit.run(dir, { "update-ref", "refs/heads/main", seen[prefix] })
  p.commit = prefix
  refused(p, "ambiguous")
end)

T.finish()
