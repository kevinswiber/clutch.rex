-- Git lifecycle, lockfile, verification, and strict_lockfile tests for clutch.rex.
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

local function run_git(dir, args)
  local git = Process.find_git()
  local argv = { git, "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false" }
  for _, a in ipairs(args) do
    argv[#argv + 1] = a
  end
  local res, err = Process.exec(argv, {
    cwd = dir,
    timeout = 30,
    env = {
      GIT_AUTHOR_NAME = "Test",
      GIT_AUTHOR_EMAIL = "test@example.com",
      GIT_COMMITTER_NAME = "Test",
      GIT_COMMITTER_EMAIL = "test@example.com",
      GIT_TERMINAL_PROMPT = "0",
    },
  })
  assert_true(res and res.ok, "git failed: " .. tostring(err or (res and res.stderr)))
  return Util.trim(res.stdout)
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

test("git lifecycle: install, build, lockfile, check, update, pin, semver, restore, clean, verify, origin sync", function()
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
    git = { filter = false },
    actions = { enabled = false },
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

  -- 6. Integrity verify() + strict_lockfile + lockfile-first install
  local ver_ok = clutch.verify()
  assert_true(ver_ok.ok, "verify() should pass on clean locked repos: " .. Util.inspect(ver_ok.issues))
  assert_eq(#ver_ok.verified, 3)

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
    git = { filter = false },
    actions = { enabled = false },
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
    assert_true(entry.name:sub(1, 1) ~= ".", "no staging or lock dirs should remain: " .. entry.name)
  end

  local lock = Util.json_decode(Fs.read_file(lock_path))
  assert_eq(lock["plug-good"].url, repo.url, "lockfile should record the plugin URL")
  assert_eq(lock["plug-good"].commit, repo.first_commit)

  -- A live lock held by another process blocks changes and says why.
  local lock_dir = Util.join(plug_root, ".lock")
  Fs.mkdir_p(lock_dir)
  Fs.write_file(Util.join(lock_dir, "started"), tostring(os.time()) .. "\n")
  local busy = clutch.install()
  assert_true(busy.busy ~= nil, "install should report the busy lock")
  assert_eq(#busy.installed, 0)
  assert_true(busy.failed[1].error:find("Another clutch.rex operation", 1, true) ~= nil, busy.failed[1].error)
  local busy_sync = clutch.sync()
  assert_true(busy_sync.busy ~= nil and busy_sync.update.updated ~= nil)
  assert_true(Fs.is_dir(lock_dir), "a busy caller must not remove someone else's lock")

  -- A stale lock (older than the timeout) is taken over.
  Fs.write_file(Util.join(lock_dir, "started"), tostring(os.time() - 100000) .. "\n")
  local after = clutch.install()
  assert_true(after.busy == nil, Util.inspect(after.failed))
  assert_true(not Fs.exists(lock_dir), "lock should be released after the operation")
end)

Fs.rm_rf(tmp_root)

io.stderr:write(string.format("\nResults: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  error("clutch.rex git test suite failed (" .. tostring(failed) .. " failure(s))", 0)
end
