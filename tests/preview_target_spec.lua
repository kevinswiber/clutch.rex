-- Preview and Update resolve a target against what the configured source supplied.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Script = require("clutch.script")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("preview_target")
local eq, check = T.assert_eq, T.assert_true

local function install(name, repo, extra)
  local opts = T.options(Util.join(T.tmp, name), extra)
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

T.test("a preview never asks the old promisor for a commit absent from the new source", function()
  local old = T.make_repo("original", "original")
  local fork = T.make_repo("fork", "fork")
  TestGit.run(old.work, { "config", "uploadpack.allowFilter", "true" })
  TestGit.run(old.work, { "config", "uploadpack.allowAnySHA1InWant", "true" })
  local p = install("original", old, { git = { filter = true } })
  eq(TestGit.run(p.dir, { "config", "remote.origin.partialclonefilter" }), "blob:none")
  p.url = fork.url
  p.commit = old.commit("build.sh", "echo old-origin-only\n")
  local function present()
    local res = Git.read_objects(p.dir, { "cat-file", "-e", p.commit })
    return res and res.ok
  end
  check(not present(), "expected a missing commit before Preview")
  local result = preview(p)
  check(not present(), "Preview downloaded the missing commit from the old origin")
  eq(#result.failed, 1)
  check(result.failed[1].error:find("fetched branches or tags", 1, true))
  eq(result.preview, nil)
  eq(Git.get_origin(p.dir), old.url)
  no_refs(p)
end)

T.test("a cached commit must be reachable from the selected source, even with a matching local ref", function()
  local old = T.make_repo("cached", "cached")
  local fork = T.make_repo("unrelated", "unrelated")
  local p = install("cached", old)
  local pin = assert(Fs.read_file(Config.options.lockfile))
  p.url, p.commit = fork.url, old.head()
  local result = preview(p)
  eq(#result.failed, 1, "a local-only commit was attributed to another source")
  eq(result.preview, nil)
  eq(#clutch.check({ plugins = p.name }).failed, 1)
  eq(#clutch.update({ plugins = p.name }).failed, 1)
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), old.head())
  eq(Git.get_origin(p.dir), old.url)
  eq(TestGit.run(p.dir, { "rev-parse", "refs/remotes/origin/main" }), old.head())
  eq(Fs.read_file(Config.options.lockfile), pin)
  no_refs(p)
end)

T.test("a short commit from the new source's history is eligible even before it is cached", function()
  local old = T.make_repo("before", "before")
  local fork = T.make_repo("after", "after")
  local chosen = fork.commit("file.txt", "chosen\n")
  fork.commit("file.txt", "newer\n")
  local p = install("history", old)
  p.url, p.commit = fork.url, chosen:sub(1, 12)
  local result = preview(p)
  eq(#result.failed, 0, Util.inspect(result.failed))
  eq(result.preview.target, chosen)
  eq(Git.get_origin(p.dir), old.url)
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), old.head())
  local updated = clutch.update({ plugins = p.name })
  eq(#updated.failed, 0, Util.inspect(updated.failed))
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), chosen)
  eq(Git.get_origin(p.dir), fork.url)
  eq(TestGit.run(p.dir, { "rev-parse", "refs/remotes/origin/main" }), fork.head())
  no_refs(p)
end)

T.test("a new source can supply a commit reachable only through an annotated release", function()
  local old = T.make_repo("previous", "previous")
  local fork = T.make_repo("releases", "releases")
  TestGit.run(fork.work, { "checkout", "-q", "--detach" })
  local release = fork.commit("release.txt", "tag only\n")
  TestGit.run(fork.work, { "tag", "-a", "-m", "release", "v3.0.0" })
  TestGit.run(fork.work, { "checkout", "-q", "main" })
  local p = install("tagged", old)
  p.url, p.commit = fork.url, release
  eq(preview(p).preview.target, release)
  p.commit, p.version = nil, "^3.0"
  eq(preview(p).preview.target, release)
  local updated = clutch.update({ plugins = p.name })
  eq(#updated.failed, 0, Util.inspect(updated.failed))
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), release)
  eq(TestGit.run(p.dir, { "rev-parse", "refs/tags/v3.0.0" }), TestGit.run(fork.work, { "rev-parse", "v3.0.0" }))
  no_refs(p)
end)

T.test("Preview and Update ignore a deleted upstream release without deleting the user's tag", function()
  local repo = T.make_repo("versions", "versions")
  local first = repo.commit("build.sh", "echo one\n")
  TestGit.run(repo.work, { "tag", "v1.0.0" })
  local p = install("versions", repo)
  local second = repo.commit("build.sh", "echo two\n")
  TestGit.run(repo.work, { "tag", "v2.0.0" })
  TestGit.run(p.dir, { "fetch", "--tags", "origin" })
  TestGit.run(repo.work, { "tag", "-d", "v2.0.0" })
  p.version = "*"
  local result = preview(p)
  eq(#result.failed, 0, Util.inspect(result.failed))
  eq(result.preview.target, first)
  local updated = clutch.update({ plugins = p.name })
  eq(#updated.failed, 0, Util.inspect(updated.failed))
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), result.preview.target, "Update selected the stale v2.0.0 tag")
  eq(TestGit.run(p.dir, { "rev-parse", "refs/tags/v2.0.0" }), second)
  eq(Fs.read_file(Util.join(p.dir, "build.sh")), "echo one\n")
  p.tag = "v2.0.0"
  eq(#preview(p).failed, 1)
  eq(#clutch.update({ plugins = p.name }).failed, 1)
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), first)
  no_refs(p)
end)

T.test("a wildcard falls back to the tracked branch only when the source has no releases", function()
  local repo = T.make_repo("wild", "wild")
  local first = repo.head()
  TestGit.run(repo.work, { "tag", "-a", "-m", "release", "v1.0.0" })
  local p = install("wild", repo)
  local second = repo.commit("another.txt", "next\n")
  p.version = "*"
  eq(preview(p).preview.target, first)
  -- A failed listing must never make the newer branch look like the fallback.
  local read = Git.read_objects
  Git.read_objects = function(dir, args, ...)
    if args[1] == "for-each-ref" then
      return nil, "unavailable"
    end
    return read(dir, args, ...)
  end
  local unavailable = preview(p)
  local refused = clutch.update({ plugins = p.name })
  Git.read_objects = read
  eq(#unavailable.failed, 1)
  eq(#refused.failed, 1)
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), first)
  no_refs(p)
  TestGit.run(repo.work, { "tag", "-d", "v1.0.0" })
  eq(preview(p).preview.target, second)
  local updated = clutch.update({ plugins = p.name })
  eq(#updated.failed, 0, Util.inspect(updated.failed))
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), second)
  eq(TestGit.run(p.dir, { "rev-parse", "--abbrev-ref", "@{upstream}" }), "origin/main")
  eq(TestGit.run(p.dir, { "rev-parse", "refs/remotes/origin/main" }), second)
  eq(TestGit.run(p.dir, { "rev-parse", "refs/tags/v1.0.0^{commit}" }), first)
  no_refs(p)
end)

T.test("case variants of standard and configured metadata are shown as text on every platform", function()
  local repo = T.make_repo("casing", "casing")
  local p = install("casing", repo, { pkg = { files = { "./custom.lua" } } })
  for _, file in ipairs({ "Clutch.lua", "CLUTCH.JSON", "Rex-Plugin.Lua", "Custom.Lua" }) do
    assert(Fs.write_file(Util.join(repo.work, file), "review the bytes of " .. file .. "\n"))
  end
  repo.commit("other.txt", "unrelated\n")
  local result = preview(p)
  local text = Script.format("check", result)
  eq(#result.failed, 0, text)
  for _, file in ipairs({ "Clutch.lua", "CLUTCH.JSON", "Rex-Plugin.Lua", "Custom.Lua" }) do
    check(text:find("+ review the bytes of " .. file, 1, true), text)
  end
end)

T.finish()
