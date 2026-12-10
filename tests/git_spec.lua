-- Git lifecycle tests for clutch.rex: install, build, lockfile, check, update, pin, semver, restore, clean.
-- Runs cleanly under Rex GopherLua 5.1 (`rex config check tests/git_spec.lua`),
-- LuaJIT (`luajit tests/git_spec.lua`), and Lua 5.4 (`lua tests/git_spec.lua`).

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local clutch = require("clutch")

local passed = 0
local failed = 0

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    error(
      (msg or "Assertion failed")
        .. "\n  expected: "
        .. Util.inspect(expected)
        .. "\n  actual:   "
        .. Util.inspect(actual),
      2
    )
  end
end

local function assert_true(val, msg)
  if not val then
    error(msg or "Expected truthy value", 2)
  end
end

local function test(name, fn)
  local ok, err = xpcall(fn, function(e)
    return debug.traceback(tostring(e), 2)
  end)
  if ok then
    passed = passed + 1
    io.stderr:write("  PASS  " .. name .. "\n")
  else
    failed = failed + 1
    io.stderr:write("  FAIL  " .. name .. "\n" .. tostring(err) .. "\n")
  end
end

local tmp_root = "/tmp/clutch_rex_git_test_" .. tostring(os.time()) .. "_" .. tostring(math.random(10000, 99999))
Fs.mkdir_p(tmp_root)

-- Fixture git runs hermetically (see tests/helpers/git.lua).
package.path = root_dir .. "/tests/?.lua;" .. package.path
local TestGit = require("helpers.git")
TestGit.setup(tmp_root)

local function run_git(dir, args)
  return TestGit.run(dir, args)
end

local function make_remote_repo(name, files, opts)
  local work = Util.join(tmp_root, "remote_" .. name)
  Fs.mkdir_p(work)

  run_git(work, { "init", "-b", (opts and opts.branch) or "main" })
  for rel, content in pairs(files) do
    local ok, err = Fs.write_file(Util.join(work, rel), content)
    assert_true(ok, err)
  end
  run_git(work, { "add", "." })
  run_git(work, { "commit", "-m", "initial commit" })
  local first_commit = run_git(work, { "rev-parse", "HEAD" })

  return {
    work = work,
    url = "file://" .. work,
    first_commit = first_commit,
    commit_file = function(rel, content, msg, tag)
      local ok, err = Fs.write_file(Util.join(work, rel), content)
      assert_true(ok, err)
      run_git(work, { "add", "." })
      run_git(work, { "commit", "-m", msg or "update" })
      local sha = run_git(work, { "rev-parse", "HEAD" })
      if tag then
        run_git(work, { "tag", tag })
      end
      return sha
    end,
  }
end

io.stderr:write("Running clutch.rex git & security tests in " .. _VERSION .. "...\n")

test("git lifecycle: install, build, lockfile, check, update, pin, semver, restore, clean", function()
  local repo_a = make_remote_repo("plug-a", {
    ["lua/plug_a.lua"] = "return { version = 1 }\n",
  })
  local repo_b = make_remote_repo("plug-b", {
    ["lua/plug_b.lua"] = "return { version = 1 }\n",
  })
  local repo_v = make_remote_repo("plug-ver", {
    ["lua/plug_ver.lua"] = "return { ver = '0.9.0' }\n",
  })
  local v10 = repo_v.commit_file("lua/plug_ver.lua", "return { ver = '1.0.0' }\n", "v1.0.0", "v1.0.0")
  local v12 = repo_v.commit_file("lua/plug_ver.lua", "return { ver = '1.2.0' }\n", "v1.2.0", "v1.2.0")
  local _v20 = repo_v.commit_file("lua/plug_ver.lua", "return { ver = '2.0.0' }\n", "v2.0.0", "v2.0.0")
  assert_true(v10 ~= v12)

  local plug_root = Util.join(tmp_root, "git_root")
  local cfg_dir = Util.join(tmp_root, "git_cfg")
  local lock_path = Util.join(cfg_dir, "clutch-lock.json")
  local built_count = 0

  local spec = {
    {
      url = repo_a.url,
      name = "plug-a",
      build = function(p)
        built_count = built_count + 1
        Fs.write_file(Util.join(p.dir, ".built"), tostring(built_count))
      end,
    },
    {
      url = repo_b.url,
      name = "plug-b",
      pin = true,
    },
    {
      url = repo_v.url,
      name = "plug-ver",
      version = "^1.0",
    },
  }

  local opts = {
    root = plug_root,
    config_dir = cfg_dir,
    lockfile = lock_path,
    state_dir = Util.join(cfg_dir, "state"),
    git = { filter = false },
    actions = { enabled = false },
    install = { missing = false },
  }

  clutch.setup(spec, opts)
  assert_true(not Config.plugins["plug-a"]._.installed)

  -- 1. Install
  local inst = clutch.install()
  assert_eq(#inst.installed, 3, "should install all 3 plugins")
  assert_eq(#inst.failed, 0, "no install failures: " .. Util.inspect(inst.failed))
  assert_eq(built_count, 1, "build hook should run on install")
  assert_true(Fs.fast_file_exists(lock_path), "lockfile should be written")

  local st1 = clutch.status()
  local by_name = {}
  for _, p in ipairs(st1.plugins) do
    by_name[p.name] = p
  end
  assert_eq(by_name["plug-ver"].full_commit, v12, "semver ^1.0 should pick v1.2.0 over v2.0.0")
  assert_eq(by_name["plug-a"].full_commit, repo_a.first_commit)

  local saved_lock = Fs.read_file(lock_path)

  -- Push new commits & tag
  local a_second = repo_a.commit_file("lua/plug_a.lua", "return { version = 2 }\n", "second commit on a")
  local _b_second = repo_b.commit_file("lua/plug_b.lua", "return { version = 2 }\n", "second commit on b")
  local v13 = repo_v.commit_file("lua/plug_ver.lua", "return { ver = '1.3.0' }\n", "v1.3.0", "v1.3.0")

  -- 2. Check updates
  local chk = clutch.check()
  assert_eq(#chk.updates, 2, "should find updates for plug-a and plug-ver")
  assert_eq(#chk.pinned, 1, "plug-b should be reported pinned")

  -- 3. Update
  local upd = clutch.update()
  assert_eq(#upd.updated, 2, "should update plug-a and plug-ver")
  assert_eq(#upd.pinned, 1)
  assert_eq(#upd.failed, 0, "no update failures: " .. Util.inspect(upd.failed))
  assert_eq(built_count, 2, "build hook should re-run on update")

  local st2 = clutch.status()
  local by_name2 = {}
  for _, p in ipairs(st2.plugins) do
    by_name2[p.name] = p
  end
  assert_eq(by_name2["plug-a"].full_commit, a_second)
  assert_eq(by_name2["plug-b"].full_commit, repo_b.first_commit, "pinned plugin must stay at first commit")
  assert_eq(by_name2["plug-ver"].full_commit, v13, "semver ^1.0 should advance to v1.3.0")

  -- 4. Restore from earlier lockfile snapshot
  Fs.write_file(lock_path, saved_lock)
  local rest = clutch.restore()
  assert_eq(#rest.restored, 2, "should restore plug-a and plug-ver to locked commits")
  assert_eq(#rest.failed, 0)

  -- 5. Clean unmanaged directory (and verify dry_run)
  local orphan = Util.join(plug_root, "orphan-plugin")
  Fs.mkdir_p(orphan)
  Fs.write_file(Util.join(orphan, "README.md"), "orphan\n")
  local dry = clutch.clean({ dry_run = true })
  assert_eq(#dry.removed, 1)
  assert_true(Fs.is_dir(orphan), "dry_run must not delete directory")

  local cln = clutch.clean()
  assert_eq(#cln.removed, 1)
  assert_true(not Fs.is_dir(orphan), "clean must delete unmanaged directory")

end)


Fs.rm_rf(tmp_root)

io.stderr:write(string.format("\nResults: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  error("clutch.rex git test suite failed (" .. tostring(failed) .. " failure(s))", 0)
end
