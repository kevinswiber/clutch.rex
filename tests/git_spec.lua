-- Git-backed operations end to end: the lifecycle (install, build, lockfile, check, update, pin,
-- semver, restore from an earlier lockfile, and clean); install staging, the operation lock, and
-- lockfile URLs; and integrity (verify, strict_lockfile, lockfile-first install, origin URL drift,
-- log, and profile).
--
--   tests/run.sh rex tests/git_spec.lua
--   luajit tests/git_spec.lua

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
local T = require("helpers.build").new("git")

io.stderr:write("Running clutch.rex git tests in " .. _VERSION .. "...\n")

local assert_eq, assert_true = T.assert_eq, T.assert_true
local tmp_root = T.tmp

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

--- The lifecycle fixture: three upstream repos under `base`, and the spec and options that
--- manage them.
---
---   plug-a    one commit; its build counts how often it ran
---   plug-b    one commit; pinned
---   plug-ver  0.9.0, then tags v1.0.0, v1.2.0, and v2.0.0; `version = "^1.0"`
local function lifecycle(base)
  Fs.mkdir_p(base)
  local L = {}

  -- Bare upstreams built with one `git fast-import` each (see TestGit.import).
  local function repo(name)
    local dir = Util.join(base, "remote_" .. name)
    return { dir = dir, url = "file://" .. dir }
  end
  local function file(rel, content, message, tag)
    return { files = { [rel] = content }, message = message, tag = tag }
  end

  L.repo_a, L.repo_b, L.repo_v = repo("plug-a"), repo("plug-b"), repo("plug-ver")
  L.repo_a.first_commit = TestGit.import(L.repo_a.dir, {
    file("lua/plug_a.lua", "return { version = 1 }\n", "initial commit"),
  })[1]
  L.repo_b.first_commit = TestGit.import(L.repo_b.dir, {
    file("lua/plug_b.lua", "return { version = 1 }\n", "initial commit"),
  })[1]
  local shas = TestGit.import(L.repo_v.dir, {
    file("lua/plug_ver.lua", "return { ver = '0.9.0' }\n", "initial commit"),
    file("lua/plug_ver.lua", "return { ver = '1.0.0' }\n", "v1.0.0", "v1.0.0"),
    file("lua/plug_ver.lua", "return { ver = '1.2.0' }\n", "v1.2.0", "v1.2.0"),
    file("lua/plug_ver.lua", "return { ver = '2.0.0' }\n", "v2.0.0", "v2.0.0"),
  })
  L.repo_v.first_commit, L.v10, L.v12, L.v20 = shas[1], shas[2], shas[3], shas[4]

  L.plug_root = Util.join(base, "git_root")
  local cfg_dir = Util.join(base, "git_cfg")
  L.lock_path = Util.join(cfg_dir, "clutch-lock.json")

  local built_count = 0
  function L.built()
    return built_count
  end

  L.spec = {
    {
      url = L.repo_a.url,
      name = "plug-a",
      build = function(p)
        built_count = built_count + 1
        Fs.write_file(Util.join(p.dir, ".built"), tostring(built_count))
      end,
    },
    {
      url = L.repo_b.url,
      name = "plug-b",
      pin = true,
    },
    {
      url = L.repo_v.url,
      name = "plug-ver",
      version = "^1.0",
    },
  }

  L.opts = {
    root = L.plug_root,
    config_dir = cfg_dir,
    lockfile = L.lock_path,
    state_dir = Util.join(cfg_dir, "state"),
    git = { filter = false },
    actions = { enabled = false },
    install = { missing = false },
  }

  --- Push a new commit to each upstream; plug-ver's is tagged v1.3.0. Returns plug-a's and
  --- plug-ver's new commits.
  function L.push_updates()
    local a_second = TestGit.import(L.repo_a.dir, {
      file("lua/plug_a.lua", "return { version = 2 }\n", "second commit on a"),
    })[1]
    TestGit.import(L.repo_b.dir, { file("lua/plug_b.lua", "return { version = 2 }\n", "second commit on b") })
    local v13 = TestGit.import(L.repo_v.dir, {
      file("lua/plug_ver.lua", "return { ver = '1.3.0' }\n", "v1.3.0", "v1.3.0"),
    })[1]
    return a_second, v13
  end

  --- Commit of each plugin, by name, as status() reports it.
  function L.commits(status)
    local by_name = {}
    for _, p in ipairs(status.plugins) do
      by_name[p.name] = p.full_commit
    end
    return by_name
  end

  return L
end

T.test("a staged link survives a later commit that adds the whole work tree", function()
  local repo = T.make_repo("linkstage", "linkstage")
  TestGit.stage_link(repo.work, "alias", "lua/linkstage/init.lua")
  run_git(repo.work, { "commit", "-q", "-m", "add link" })
  assert_eq(run_git(repo.work, { "status", "--porcelain" }), "", "clean after committing the link")
  repo.commit("other", "unrelated change")
  assert_true(run_git(repo.work, { "ls-tree", "HEAD", "alias" }):match("^120000 "))
end)

T.test("reading a checkout's state takes no index lock and writes no index", function()
  local dir = make_remote_repo("no_lock", { ["a.lua"] = "return 1\n" }).work
  local index = Util.join(dir, ".git", "index")
  -- The same text in a new file: Git finds it unchanged and would save its new times.
  os.remove(Util.join(dir, "a.lua"))
  assert(Fs.write_file(Util.join(dir, "a.lua"), "return 1\n"))
  local before = assert(Fs.read_file(index))
  assert_eq(Git.info(dir).dirty, false)
  assert_true(Fs.read_file(index) == before, "git status saved the index")
  run_git(dir, { "status", "--porcelain" })
  assert_true(Fs.read_file(index) ~= before, "without the setting Git saves it")
end)

T.test("git lifecycle: install, build, lockfile, check, update, pin, semver, restore, clean", function()
  local L = lifecycle(Util.join(tmp_root, "lifecycle"))
  local repo_a, repo_b = L.repo_a, L.repo_b
  assert_true(L.v10 ~= L.v12)

  clutch.setup(L.spec, L.opts)
  assert_true(not Config.plugins["plug-a"]._.installed)

  -- 1. Install
  local inst = clutch.install()
  assert_eq(#inst.installed, 3, "should install all 3 plugins")
  assert_eq(#inst.failed, 0, "no install failures: " .. Util.inspect(inst.failed))
  assert_eq(L.built(), 1, "build hook should run on install")
  assert_true(Fs.fast_file_exists(L.lock_path), "lockfile should be written")
  local saved_lock = assert(Fs.read_file(L.lock_path))

  local st1 = L.commits(clutch.status())
  assert_eq(st1["plug-ver"], L.v12, "semver ^1.0 should pick v1.2.0 over v2.0.0")
  assert_eq(st1["plug-a"], repo_a.first_commit)

  -- Push new commits & tag
  local a_second, v13 = L.push_updates()

  -- 2. Check updates
  local chk = clutch.check()
  assert_eq(#chk.updates, 2, "should find updates for plug-a and plug-ver")
  assert_eq(#chk.pinned, 1, "plug-b should be reported pinned")

  -- 3. Update
  local upd = clutch.update()
  assert_eq(#upd.updated, 2, "should update plug-a and plug-ver")
  assert_eq(#upd.pinned, 1)
  assert_eq(#upd.failed, 0, "no update failures: " .. Util.inspect(upd.failed))
  assert_eq(L.built(), 2, "build hook should re-run on update")

  local st2 = L.commits(clutch.status())
  assert_eq(st2["plug-a"], a_second)
  assert_eq(st2["plug-b"], repo_b.first_commit, "pinned plugin must stay at first commit")
  assert_eq(st2["plug-ver"], v13, "semver ^1.0 should advance to v1.3.0")

  -- Restore from the lockfile saved after the install
  Fs.write_file(L.lock_path, saved_lock)
  local rest = clutch.restore()
  assert_eq(#rest.restored, 2, "should restore plug-a and plug-ver to locked commits")
  assert_eq(#rest.failed, 0)
  local after = L.commits(clutch.status())
  for _, name in ipairs({ "plug-a", "plug-b", "plug-ver" }) do
    assert_eq(after[name], st1[name], name .. " back at its locked commit")
  end

  -- Clean an unmanaged directory (and verify dry_run)
  local orphan = Util.join(L.plug_root, "orphan-plugin")
  Fs.mkdir_p(orphan)
  Fs.write_file(Util.join(orphan, "README.md"), "orphan\n")
  local dry = clutch.clean({ dry_run = true })
  assert_eq(#dry.removed, 1)
  assert_true(Fs.is_dir(orphan), "dry_run must not delete directory")

  local cln = clutch.clean()
  assert_eq(#cln.removed, 1)
  assert_true(not Fs.is_dir(orphan), "clean must delete unmanaged directory")
end)

T.test("install staging, operation lock, and lockfile URLs", function()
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

  local lock = Util.json_decode(assert(Fs.read_file(lock_path)))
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

T.test("integrity: verify, strict_lockfile, lockfile-first install, origin drift, log", function()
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
  local saved_lock = assert(Fs.read_file(lock_path))
  repo_a.commit_file("lua/plug_a.lua", "return { version = 2 }\n", "second commit on a")
  local upd = clutch.update()
  assert_eq(#upd.updated, 1, "no update failures: " .. Util.inspect(upd.failed))

  -- 6. Integrity verify() + strict_lockfile + lockfile-first install
  local ver_ok = clutch.verify()
  assert_true(ver_ok.ok, "verify() should pass on clean locked repos: " .. Util.inspect(ver_ok.issues))
  assert_eq(#ver_ok.verified, 2)

  local tracked_a = Util.join(Config.plugins["plug-a"].dir, "lua", "plug_a.lua")
  local orig_a_src = assert(Fs.read_file(tracked_a))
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

T.finish()
