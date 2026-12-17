-- An Update after a repository move must get missing files from the new source.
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
local T = require("helpers.build").new("update_transfer")
local eq, check = T.assert_eq, T.assert_true

local function no_refs(p)
  eq(TestGit.run(p.dir, { "for-each-ref", "--format=%(refname)", "refs/clutch/check/" }), "")
end

local function refused_download(p, file, blob, first)
  local pin = assert(Fs.read_file(Config.options.lockfile))
  local origin = Git.get_origin(p.dir)
  local run = Git.exec
  Git.exec = function(args, opts)
    if Util.tbl_contains(args, "fetch") and Util.tbl_contains(args, blob) then
      check(Util.tbl_contains(args, p.url), "must ask the new source")
      return nil, "missing file unavailable"
    end
    return run(args, opts)
  end
  local ok, result = pcall(clutch.update, { plugins = p.name, force = true })
  Git.exec = run
  check(ok, tostring(result))
  eq(#result.failed, 1)
  check(result.failed[1].error:find("missing file unavailable", 1, true))
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), first)
  eq(Git.get_origin(p.dir), origin)
  eq(Fs.read_file(file), "echo edited\n")
  eq(Fs.read_file(Config.options.lockfile), pin)
  eq(Git.discard_pending(p.dir), nil)
  no_refs(p)
end

-- After a repository moves, every commit can already be local even
-- though a partial clone has never checked out the new tip's files.
local function transfer(force)
  local name = force and "forced_move" or "move"
  local repo = T.make_repo(name, name)
  TestGit.run(repo.work, { "config", "uploadpack.allowFilter", "true" })
  TestGit.run(repo.work, { "config", "uploadpack.allowAnySHA1InWant", "true" })
  local first = repo.commit("build.sh", "echo installed\n")
  local opts = T.options(Util.join(T.tmp, name), { git = { filter = true } })
  T.load({ { name = name, url = repo.url } }, opts, {})
  local installed = clutch.install()
  eq(#installed.failed, 0, Util.inspect(installed.failed))
  local p = Config.plugins[name]
  local dir = p.dir
  repo.commit("build.sh", "echo intermediate\n")
  local other = TestGit.run(repo.work, { "rev-parse", "HEAD:build.sh" })
  local latest = repo.commit("build.sh", "echo proposed\n")
  local blob = TestGit.run(repo.work, { "rev-parse", "HEAD:build.sh" })
  TestGit.run(dir, { "fetch", "--filter=blob:none", "origin" })
  local moved = Util.join(T.tmp, name .. "_new")
  assert(Fs.rename(repo.work, moved))
  p.url = "file://" .. moved
  local file = Util.join(dir, "build.sh")
  if force then
    assert(Fs.write_file(file, "echo edited\n"))
  end
  local function present(oid)
    local r = Git.read_objects(dir, { "cat-file", "-e", oid })
    return r and r.ok
  end
  check(present(latest) and not present(blob), "expected the commit without its blob")
  local result = clutch.check({ plugins = name, preview = true })
  eq(#result.failed, 0, Util.inspect(result.failed))
  eq(result.preview.target, latest)
  check(not present(blob), "Preview downloaded an omitted blob")
  eq(TestGit.run(dir, { "rev-parse", "HEAD" }), first)
  eq(Git.get_origin(dir), repo.url)
  if force then
    refused_download(p, file, blob, first)
  end
  local update = clutch.update({ plugins = name, force = force })
  eq(#update.failed, 0, Util.inspect(update.failed))
  eq(TestGit.run(dir, { "rev-parse", "HEAD" }), latest)
  eq(Git.get_origin(dir), "file://" .. moved)
  local contents = assert(Fs.read_file(Config.options.lockfile))
  local pin = assert(Util.json_decode(contents))[name]
  eq(pin.url, "file://" .. moved)
  eq(pin.commit, latest)
  eq(Fs.read_file(file), "echo proposed\n")
  check(not present(other), "Update downloaded an unrelated historical blob")
  no_refs(p)
end

T.test("checkout preflight gets missing files from the new source even for a cached tip", function()
  transfer(false)
end)
T.test("forced checkout gets missing files from the new source even for a cached tip", function()
  transfer(true)
end)

local function filtered(force)
  local name = force and "filtered_force" or "filtered"
  local old = T.make_repo(name .. "_previous", "previous")
  local fork = T.make_repo(name .. "_fork", "fork")
  fork.commit(".gitattributes", "asset.bin filter=record\n")
  fork.commit("asset.bin", "new asset\n")
  local opts = T.options(Util.join(T.tmp, name))
  T.load({ { name = name, url = old.url } }, opts, {})
  local installed = clutch.install()
  eq(#installed.failed, 0, Util.inspect(installed.failed))
  local p = Config.plugins[name]
  if force then
    assert(Fs.write_file(Util.join(p.dir, "lua/previous/init.lua"), "return 'edited'\n"))
  end
  TestGit.run(p.dir, { "config", "filter.record.smudge", "git config --get remote.origin.url > .git/seen-url && cat" })
  TestGit.run(p.dir, { "config", "filter.record.required", "true" })
  TestGit.run(p.dir, { "config", "filter.record.clean", "cat" })
  p.url = fork.url
  local result = clutch.update({ plugins = p.name, force = force })
  eq(#result.failed, 0, Util.inspect(result.failed))
  eq(Util.trim(assert(Fs.read_file(Util.join(p.dir, ".git/seen-url")))), fork.url)
  eq(Fs.read_file(Util.join(p.dir, "asset.bin")), "new asset\n")
  eq(Git.get_origin(p.dir), fork.url)
end

T.test("an ordinary checkout gives a smudge filter the new URL before adopting it", function()
  filtered(false)
end)

T.test("a forced checkout gives a smudge filter the new URL before adopting it", function()
  filtered(true)
end)

T.finish()
