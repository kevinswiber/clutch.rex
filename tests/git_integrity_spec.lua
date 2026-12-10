-- Integrity tests for clutch.rex: verify, strict_lockfile, and lockfile-first install. Origin drift
-- and log are in tests/git_origin_spec.lua. Split from tests/git_ops_spec.lua to keep each file well
-- under Rex's config-load limit.
-- Runs cleanly under Rex GopherLua 5.1 (`tests/run.sh rex tests/git_integrity_spec.lua`),
-- LuaJIT (`luajit tests/git_integrity_spec.lua`), and Lua 5.4 (`lua tests/git_integrity_spec.lua`).

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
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

local tmp_root = "/tmp/clutch_rex_git_integrity_test_" .. tostring(os.time()) .. "_" .. tostring(math.random(10000, 99999))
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

test("integrity: verify, strict_lockfile, lockfile-first install", function()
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
end)

Fs.rm_rf(tmp_root)

io.stderr:write(string.format("\nResults: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  error("clutch.rex git test suite failed (" .. tostring(failed) .. " failure(s))", 0)
end
