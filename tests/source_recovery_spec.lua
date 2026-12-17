-- An unfinished source switch must not redefine what Restore will build.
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
local T = require("helpers.build").new("source_recovery")
local eq = T.assert_eq

local function rollback(force)
  local name = force and "forced" or "ordinary"
  local opts = T.options(Util.join(T.tmp, name))
  local old = T.make_repo(name .. "_old", name)
  local fork = T.make_repo(name .. "_fork", name)
  local first = old.commit("build.sh", "echo original\n")
  local other = fork.commit("build.sh", "echo other\n")
  local file = Util.join(opts.root, name, "build.sh")
  local builds = {}
  local function build()
    builds[#builds + 1] = assert(Fs.read_file(file))
  end
  local function load_source(repo)
    T.load({ { name = name, url = repo.url, build = build } }, opts, { name })
    return Config.plugins[name]
  end
  load_source(old)
  eq(#clutch.install().failed, 0)
  eq(builds[1], "echo original\n")
  local locked = assert(Fs.read_file(opts.lockfile))
  local p = load_source(fork)
  if force then
    assert(Fs.write_file(file, "local edit\n"))
  end
  -- Checkout can succeed but Git cannot save the new URL.
  local config_lock = Util.join(p.dir, ".git", "config.lock")
  assert(Fs.write_file(config_lock, "busy\n"))
  local update = clutch.update({ plugins = name, force = force })
  assert(os.remove(config_lock))
  eq(#update.failed, 1, Util.inspect(update))
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), other, Util.inspect(update.failed))
  eq(Git.get_origin(p.dir), old.url)
  eq(Fs.read_file(opts.lockfile), locked)
  eq(Git.incomplete_reason(p), force and Git.DISCARD_INCOMPLETE or Git.CHECKOUT_INCOMPLETE)
  eq(#builds, 1)

  -- Each step loads the spec again. Once the spec goes back to the
  -- original URL it matches origin, even though HEAD is still the fork.
  load_source(old)
  local clean = clutch.clean()
  eq(clean.lock_error, nil)
  local after_clean = assert(Fs.read_file(opts.lockfile))
  p = load_source(old)
  local restore = clutch.restore({ plugins = name, force = force })
  eq(#restore.failed, 0, Util.inspect(restore.failed))
  eq(builds[2], "echo original\n")
  eq(#builds, 2)
  eq(after_clean, locked)
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), first)
  eq(Git.get_origin(p.dir), old.url)
  eq(Git.incomplete_reason(p), nil)
  eq(Fs.read_file(opts.lockfile), locked)
end

T.test("rolling back a failed source switch keeps Restore on the original commit", function()
  rollback(false)
end)

T.test("a forced source switch keeps the original pin through rollback and Clean", function()
  rollback(true)
end)

T.test("a source switch cannot move an unmarkable checkout", function()
  local opts = T.options(Util.join(T.tmp, "separate"))
  local old = T.make_repo("separate_old", "separate")
  local fork = T.make_repo("separate_fork", "separate")
  fork.commit("build.sh", "echo other\n")
  T.load({ { name = "separate", url = old.url } }, opts, {})
  eq(#clutch.install().failed, 0)
  local p = Config.plugins.separate
  local locked = assert(Fs.read_file(opts.lockfile))
  local path = Util.join(p.dir, ".git")
  local separate = Util.join(T.tmp, "separate.git")
  assert(os.rename(path, separate))
  assert(Fs.write_file(path, "gitdir: " .. separate .. "\n"))
  eq(Git.git_kind(p.dir), "gitfile")
  p.url = fork.url
  local result = clutch.update({ plugins = p.name })
  eq(#result.failed, 1)
  T.assert_true(result.failed[1].error:find(".git directory", 1, true), result.failed[1].error)
  eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), old.head())
  eq(Git.get_origin(p.dir), old.url)
  eq(Fs.read_file(opts.lockfile), locked)
  eq(TestGit.run(p.dir, { "for-each-ref", "refs/clutch/check/" }), "")
end)

T.finish()
