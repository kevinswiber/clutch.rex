-- Install staging, operation lock, lockfile URL, and integrity tests for clutch.rex.
-- Runs cleanly under Rex GopherLua 5.1 (`rex config check tests/git_ops_spec.lua`),
-- LuaJIT (`luajit tests/git_ops_spec.lua`), and Lua 5.4 (`lua tests/git_ops_spec.lua`).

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

local tmp_root = "/tmp/clutch_rex_git_ops_test_" .. tostring(os.time()) .. "_" .. tostring(math.random(10000, 99999))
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

test("install staging, operation lock, and lockfile URLs", function()
  local repo = make_remote_repo("plug-good", { ["lua/plug_good.lua"] = "return {}\n" })
  local repo_bad = make_remote_repo("plug-bad", { ["lua/plug_bad.lua"] = "return {}\n" })
  local plug_root = Util.join(tmp_root, "staging_root")
  local cfg_dir = Util.join(tmp_root, "staging_cfg")
  local lock_path = Util.join(cfg_dir, "clutch-lock.json")

  clutch.setup({
    { url = repo.url, name = "plug-good" },
    -- A tag that does not exist: the clone succeeds but the checkout fails.
    { url = repo_bad.url, name = "plug-bad", tag = "v9.9.9" },
  }, {
    root = plug_root,
    config_dir = cfg_dir,
    lockfile = lock_path,
    state_dir = Util.join(cfg_dir, "state"),
    git = { filter = false },
    actions = { enabled = false },
    install = { missing = false },
  })

  -- A staging dir left by an interrupted install is swept, never reported as a plugin to clean.
  local leftover = Util.join(plug_root, ".staging-plug-good-1-1")
  Fs.mkdir_p(leftover)
  assert_eq(#clutch.clean({ dry_run = true }).removed, 0, "bookkeeping dirs must not be cleanable")

  local inst = clutch.install()
  assert_eq(#inst.installed, 1, Util.inspect(inst))
  assert_eq(#inst.failed, 1)
  assert_eq(inst.failed[1].name, "plug-bad")
  assert_true(not Fs.exists(Util.join(plug_root, "plug-bad")), "a failed checkout must not leave a plugin dir")
  assert_true(not Config.plugins["plug-bad"]._.installed)
  for _, entry in ipairs(Fs.list_dir(plug_root)) do
    -- `.oplock` is the operation lock's file, which stays (unlocked) between operations.
    assert_true(entry.name:sub(1, 1) ~= "." or entry.name == ".oplock", "no staging dirs should remain: " .. entry.name)
  end

  local lock = Util.json_decode(Fs.read_file(lock_path))
  assert_eq(lock["plug-good"].url, repo.url, "lockfile should record the plugin URL")
  assert_eq(lock["plug-good"].commit, repo.first_commit)

  -- A lock held by another process blocks changes and says why. (A separate copy of the lock
  -- module plays the other process.)
  local saved_oplock = package.loaded["clutch.manage.oplock"]
  package.loaded["clutch.manage.oplock"] = nil
  local other = require("clutch.manage.oplock")
  package.loaded["clutch.manage.oplock"] = saved_oplock
  assert_true(other.acquire(), "another process takes the lock")
  local busy = clutch.install()
  assert_true(busy.busy ~= nil, "install should report the busy lock")
  assert_eq(#busy.installed, 0)
  assert_true(busy.failed[1].error:find("Another clutch.rex operation", 1, true) ~= nil, busy.failed[1].error)
  local busy_sync = clutch.sync()
  assert_true(busy_sync.busy ~= nil and busy_sync.update.updated ~= nil)
  assert_true(other.ensure(), "a busy caller leaves the holder's lock alone")
  other.release()

  -- Once it's released, the next operation runs; a leftover lock directory of an earlier
  -- version (here with a fresh start time) doesn't block it and is swept.
  local lock_dir = Util.join(plug_root, ".lock")
  Fs.mkdir_p(lock_dir)
  Fs.write_file(Util.join(lock_dir, "started"), tostring(os.time()) .. "\n")
  local after = clutch.install()
  assert_true(after.busy == nil, Util.inspect(after.failed))
  assert_true(not Fs.exists(lock_dir), "the old lock directory is swept")
end)

test("integrity: verify, strict_lockfile, lockfile-first install, origin drift, log", function()
  local repo_a = make_remote_repo("plug-a", {
    ["lua/plug_a.lua"] = "return { version = 1 }\n",
  })
  local repo_b = make_remote_repo("plug-b", {
    ["lua/plug_b.lua"] = "return { version = 1 }\n",
  })
  local plug_root = Util.join(tmp_root, "integrity_root")
  local cfg_dir = Util.join(tmp_root, "integrity_cfg")
  local lock_path = Util.join(cfg_dir, "clutch-lock.json")
  local opts = {
    root = plug_root,
    config_dir = cfg_dir,
    lockfile = lock_path,
    state_dir = Util.join(cfg_dir, "state"),
    git = { filter = false },
    actions = { enabled = false },
    install = { missing = false },
  }
  clutch.setup({ { url = repo_a.url, name = "plug-a" }, { url = repo_b.url, name = "plug-b", pin = true } }, opts)
  local inst = clutch.install()
  assert_eq(#inst.installed, 2, "no install failures: " .. Util.inspect(inst.failed))
  local saved_lock = Fs.read_file(lock_path)
  repo_a.commit_file("lua/plug_a.lua", "return { version = 2 }\n", "second commit on a")
  local upd = clutch.update()
  assert_eq(#upd.updated, 1, "no update failures: " .. Util.inspect(upd.failed))

  -- 6. Integrity verify() + strict_lockfile + lockfile-first install
  local ver_ok = clutch.verify()
  assert_true(ver_ok.ok, "verify() should pass on clean locked repos: " .. Util.inspect(ver_ok.issues))
  assert_eq(#ver_ok.verified, 2)

  local tracked_a = Util.join(Config.plugins["plug-a"].dir, "lua", "plug_a.lua")
  local orig_a_src = Fs.read_file(tracked_a)
  Fs.write_file(tracked_a, "return { tampered = true }\n")
  local ver_dirty = clutch.verify()
  assert_true(not ver_dirty.ok, "verify() should fail on dirty tracked file")

  local strict_opts = Util.deepcopy(opts)
  strict_opts.security = { strict_lockfile = true }
  clutch.setup({ { url = repo_a.url, name = "plug-a" } }, strict_opts)
  assert_true(Config.plugins["plug-a"]._.loaded == nil, "strict_lockfile must refuse to load dirty plugin")
  assert_true(Config.plugins["plug-a"]._.error ~= nil)

  Fs.write_file(tracked_a, orig_a_src)
  Fs.rm_rf(Config.plugins["plug-a"].dir)
  Fs.write_file(lock_path, saved_lock)
  clutch.setup({ { url = repo_a.url, name = "plug-a" } }, opts)
  local inst_locked = clutch.install()
  assert_eq(#inst_locked.installed, 1)
  assert_eq(Git.info(Config.plugins["plug-a"].dir).commit, repo_a.first_commit, "install() must honor locked SHA")

  -- 7. Origin URL drift detection + auto-sync on update
  clutch.setup({ { name = "plug-a", url = repo_b.url } }, opts)
  local h_drift = clutch.health()
  local saw_origin_warn = false
  for _, c in ipairs(h_drift.checks) do
    if c.label == "plug-a" and c.detail and c.detail:find("origin", 1, true) then
      saw_origin_warn = true
    end
  end
  assert_true(saw_origin_warn, "health() should flag origin URL drift")
  local upd_origin = clutch.update({ plugins = "plug-a" })
  assert_eq(#upd_origin.failed, 0, "update() should sync origin cleanly: " .. Util.inspect(upd_origin.failed))
  assert_eq(Git.get_origin(Config.plugins["plug-a"].dir), repo_b.url)

  -- 8. Log & profile
  local logs = clutch.log({ plugins = "plug-a", limit = 5 })
  assert_true(logs["plug-a"] and #logs["plug-a"] >= 1)
  local prof = clutch.profile()
  assert_true(type(prof.setup_ms) == "number")
end)

Fs.rm_rf(tmp_root)

io.stderr:write(string.format("\nResults: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  error("clutch.rex git test suite failed (" .. tostring(failed) .. " failure(s))", 0)
end
