-- A URL change must preserve shorthand sources without confusing them with tracking destinations.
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
local T = require("helpers.build").new("source_shorthand")
local F = require("helpers.force").new(T)
local eq, check = T.assert_eq, T.assert_true
local key = "remote.origin.fetch"
local stable = "refs/remotes/origin/stable"
local next_ref = "refs/remotes/origin/next"

local function fixture(name)
  local old, dir, file = F.installed(name)
  local p = Config.plugins[name]
  local fork = T.make_repo(name .. "_fork", name)
  p.url = fork.url
  return p, old, file, fork, dir
end

local function switch_release(name, tag, branch)
  local p, old, _, fork, dir = fixture(name)
  local release = fork.head()
  TestGit.run(fork.work, { "tag", "release" })
  local upcoming = fork.commit("build.sh", "echo next\n")
  TestGit.run(fork.work, { "branch", "release/next" })
  local latest = fork.commit("build.sh", "echo main\n")
  TestGit.run(dir, { "config", key, "+" .. tag .. ":" .. stable })
  TestGit.run(dir, { "config", "--add", key, "+" .. branch .. ":" .. next_ref })
  -- Repeated mappings for one source must agree during the local import.
  TestGit.run(dir, { "config", "--add", key, "+" .. tag .. ":" .. stable })
  local built
  p.build = function()
    built = Fs.read_file(Util.join(dir, "build.sh"))
  end
  local list = { "for-each-ref", "--format=%(refname) %(objectname)", "refs/remotes/", "refs/tags/", Git.CHECK_ROOT }
  local before = TestGit.run(dir, list)
  local preview = clutch.check({ plugins = name, preview = true })
  eq(#preview.failed, 0, Util.inspect(preview.failed))
  eq(preview.preview.target, latest)
  eq(TestGit.run(dir, list), before)
  eq(Git.get_origin(dir), old.url)
  eq(built, nil)

  local result = clutch.update({ plugins = name })
  eq(#result.failed, 0, Util.inspect(result.failed))
  eq(built, "echo main\n")
  eq(TestGit.run(dir, { "rev-parse", "HEAD" }), latest)
  eq(Git.get_origin(dir), fork.url)
  local pin = assert(Util.json_decode(assert(Fs.read_file(Config.options.lockfile))))[name]
  eq(pin.url, fork.url)
  eq(pin.commit, latest)
  eq(TestGit.run(dir, { "rev-parse", stable }), release)
  eq(TestGit.run(dir, { "rev-parse", next_ref }), upcoming)
  eq(TestGit.run(dir, { "rev-parse", "refs/tags/release" }), release)
  eq(TestGit.run(dir, { "for-each-ref", Git.CHECK_ROOT }), "")
end

T.test("a switch keeps shorthand tag and branch sources that share a path prefix separate", function()
  switch_release("short_paths", "release", "release/next")
end)

T.test("fully qualified tag and branch sources give the same tracking refs", function()
  switch_release("full_paths", "refs/tags/release", "refs/heads/release/next")
end)

T.test("shorthand sources still check for conflicting public paths before forced discard", function()
  local p, old, file, fork, dir = fixture("short_conflict")
  TestGit.run(fork.work, { "tag", "release" })
  fork.commit("build.sh", "echo next\n")
  TestGit.run(fork.work, { "branch", "release/next" })
  TestGit.run(dir, { "config", key, "+release:" .. stable })
  TestGit.run(dir, { "config", "--add", key, "+release/next:" .. stable .. "/next" })
  local err = F.refused_switch(p, old, file, true)
  check(err:find("origin/stable/next", 1, true), err)
end)

T.test("a shorthand mapping outside heads and tags cannot authorize a commit", function()
  local p, old, file, fork, dir = fixture("short_selector")
  TestGit.run(fork.work, { "checkout", "-q", "--detach" })
  p.commit = fork.commit("build.sh", "echo pending\n")
  TestGit.run(fork.work, { "update-ref", "refs/pending", p.commit })
  TestGit.run(fork.work, { "checkout", "-q", "main" })
  TestGit.run(dir, { "config", key, "+pending:" .. stable })
  eq(#clutch.check({ plugins = p.name, preview = true }).failed, 1)
  local err = F.refused_switch(p, old, file, false)
  check(err:find("fetched branches or tags", 1, true), err)
end)

local function conflict(name, branch)
  local p, old, file, fork, dir = fixture(name)
  TestGit.run(fork.work, { "tag", "release" })
  fork.commit("build.sh", "echo next\n")
  TestGit.run(dir, { "config", key, "+release:" .. stable })
  TestGit.run(dir, { "config", "--add", key, "+" .. branch .. ":" .. stable })
  local err = F.refused_switch(p, old, file, false)
  check(err:find(stable, 1, true), err)
  check(err:find("release", 1, true) and err:find(branch, 1, true), err)
  eq(err:find(Git.CHECK_ROOT, 1, true), nil, err)
end

T.test("an import conflict names the configured shorthand sources and destination", function()
  conflict("short_duplicate", "main")
end)

T.test("an import conflict names a shorthand tag and a fully qualified branch", function()
  conflict("mixed_duplicate", "refs/heads/main")
end)

T.test("only the current import's staged sources are translated", function()
  local ns = Git.CHECK_ROOT .. "1-test/"
  local staged = ns .. "mapped/refs/heads/"
  local dest = "refs/remotes/origin/*"
  local source = {
    ns = ns,
    extra = { "+refs/heads/*:" .. staged .. "*" },
    tracking = { "+" .. staged .. "*:" .. dest },
  }
  local other = Git.CHECK_ROOT .. "2-test/mapped/refs/heads/topic " .. ns .. "heads/main"
  F.patched(Git, "exec", function()
    return function(args)
      if args[#args] == source.tracking[1] then
        -- Translated Git diagnostics can put punctuation right against a ref.
        return { ok = false, stderr = "conflict „" .. staged .. "fix/100%“, " .. other }
      end
      return { ok = true }
    end
  end, function()
    local ok, err = Git.adopt_source({ dir = T.tmp }, source)
    eq(ok, false)
    eq(err, "conflict „refs/heads/fix/100%“, " .. other)
  end)
end)

T.finish()
