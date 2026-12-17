-- Ref names can denote the same loose path even when lowercasing them gives different bytes.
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
local T = require("helpers.build").new("ordinary_ref_alias")
local F = require("helpers.force").new(T)
local eq, check = T.assert_eq, T.assert_true

local function resolves(dir, ref)
  local alias = assert(Git.read_objects(dir, { "show-ref", "--verify", "--quiet", ref }))
  check(alias.ok or alias.code == 1, alias.stderr)
  return alias.ok
end

local function cleaned(dir)
  for _, entry in ipairs(Fs.list_dir(Util.join(dir, ".git", "refs"))) do
    check(not entry.name:match("^%.clutch%-paths%-"), "left behind " .. entry.name)
  end
end

local function ordinary_tags(name, local_tag, incoming, alternate, force, mapping)
  local repo, dir, file = F.installed(name)
  local p = Config.plugins[name]
  local first = repo.head()
  TestGit.run(dir, { "tag", local_tag })
  local alias = resolves(dir, "refs/tags/" .. alternate)
  local latest = repo.commit("build.sh", "echo changed\n")
  if mapping == "tag" then
    -- "tag" is a valid branch in config, but on the fetch command line it
    -- would turn the next source-only argument into a public tag import.
    TestGit.run(repo.work, { "branch", "tag" })
    TestGit.run(repo.work, { "tag", incoming })
    TestGit.run(dir, { "config", "--add", "remote.origin.fetch", "tag" })
    TestGit.run(dir, { "config", "--add", "remote.origin.fetch", incoming })
  elseif mapping then
    TestGit.run(dir, { "config", "--add", "remote.origin.fetch", mapping .. "refs/tags/" .. incoming })
  else
    TestGit.run(repo.work, { "tag", incoming })
  end
  local built = false
  p.build = function()
    eq(TestGit.run(dir, { "rev-parse", "HEAD" }), latest)
    eq(Fs.read_file(Util.join(dir, "build.sh")), "echo changed\n")
    built = true
  end
  -- Exercise discard protection when a path would collide. Stores with
  -- distinct names should import both tags on a clean checkout.
  if force and alias then
    assert(Fs.write_file(file, "local edit\n"))
  end
  local contents = assert(Fs.read_file(file))
  local lock = assert(Fs.read_file(Config.options.lockfile))
  local result = clutch.update({ plugins = name, force = force })
  if alias then
    eq(#result.failed, 1, Util.inspect(result))
    local err = result.failed[1].error
    check(err:find(local_tag, 1, true), err)
    check(err:find(incoming, 1, true), err)
    eq(TestGit.run(dir, { "rev-parse", "HEAD" }), first)
    eq(TestGit.run(dir, { "rev-parse", "refs/remotes/origin/main" }), first)
    eq(Fs.read_file(file), contents)
    eq(Fs.read_file(Config.options.lockfile), lock)
    eq(built, false)
    eq(Git.discard_pending(dir), nil)
    eq(TestGit.run(dir, { "rev-parse", "refs/tags/" .. local_tag }), first)
    TestGit.run(dir, { "tag", "-d", local_tag })
    result = clutch.update({ plugins = name, force = force })
  else
    eq(TestGit.run(dir, { "rev-parse", "refs/tags/" .. local_tag }), first)
  end
  eq(#result.failed, 0, Util.inspect(result.failed))
  eq(TestGit.run(dir, { "rev-parse", "HEAD" }), latest)
  eq(TestGit.run(dir, { "rev-parse", "refs/tags/" .. incoming }), latest)
  eq(built, true)
  cleaned(dir)
end

T.test("ordinary Update preserves an equivalent Unicode tag and retries after repair", function()
  ordinary_tags("ordinary_equal", "τέλος", "ΤΈΛΟΣ", "ΤΈΛΟΣ", false)
end)

T.test("ordinary Update detects a local tag blocking an incoming parent before forced discard", function()
  ordinary_tags("ordinary_child", "τέλος", "ΤΈΛΟΣ/v2", "ΤΈΛΟΣ", true)
end)

T.test("ordinary Update detects an incoming tag aliasing a local directory", function()
  ordinary_tags("ordinary_parent", "τέλος/v1", "ΤΈΛΟΣ", "ΤΈΛΟΣ/v1", false)
end)

T.test("ordinary Update keeps distinct tags in a shared Unicode directory", function()
  ordinary_tags("ordinary_siblings", "Δοκιμή/v1", "Δοκιμή/v2", "Δοκιμή/v2", false)
end)

T.test("a fetch mapping with an empty source stages the remote HEAD before writing a tag", function()
  ordinary_tags("empty_source", "τέλος", "ΤΈΛΟΣ", "ΤΈΛΟΣ", true, ":")
end)

T.test("a forced mapping with an empty source protects aliased parent tags too", function()
  ordinary_tags("empty_force", "τέλος", "ΤΈΛΟΣ/v2", "ΤΈΛΟΣ", true, "+:")
end)

T.test("a source named tag cannot turn the next fetch mapping into a public tag import", function()
  ordinary_tags("literal_tag", "τέλος", "ΤΈΛΟΣ", "ΤΈΛΟΣ", true, "tag")
end)

T.finish()
