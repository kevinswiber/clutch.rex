-- End-to-end test suite for lazy.rex.
-- Runs cleanly under both Rex's GopherLua 5.1 (`rex config check tests/lazy_spec.lua`)
-- and standalone LuaJIT / Lua 5.4 (`luajit tests/lazy_spec.lua`).

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path

local Config = require("lazy.core.config")
local Fs = require("lazy.core.fs")
local Loader = require("lazy.core.loader")
local Lock = require("lazy.manage.lock")
local Process = require("lazy.core.process")
local Semver = require("lazy.manage.semver")
local Util = require("lazy.core.util")
local lazy = require("lazy")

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

local tmp_root = "/tmp/lazy_rex_test_" .. tostring(os.time()) .. "_" .. tostring(math.random(10000, 99999))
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

io.stderr:write("Running lazy.rex tests in " .. _VERSION .. "...\n")

test("semver: parse, compare, ranges, and tag matching", function()
  local v1 = Semver.version("v1.2.3")
  local v2 = Semver.version("1.3.0")
  local v3 = Semver.version("2.0.0")
  local pre = Semver.version("1.2.3-alpha.1")
  assert_true(v1 < v2)
  assert_true(v2 < v3)
  assert_true(pre < v1)
  assert_eq(tostring(v1), "1.2.3")

  assert_true(Semver.range("^1.2.0"):matches("1.9.4"))
  assert_true(not Semver.range("^1.2.0"):matches("2.0.0"))
  assert_true(Semver.range("~1.2.0"):matches("1.2.9"))
  assert_true(not Semver.range("~1.2.0"):matches("1.3.0"))
  assert_true(Semver.range("1.0.0 - 2.0.0"):matches("1.5.0"))
  assert_true(not Semver.range("1.0.0 - 2.0.0"):matches("2.0.0"))

  local best = Semver.match_tags("^1.0", { "v0.9.0", "v1.0.0", "v1.4.2", "v2.0.0", "not-a-tag" })
  assert_true(best ~= nil)
  assert_eq(best.tag, "v1.4.2")
end)

test("spec: fragment merging, opts, optional, enabled, cond, dev", function()
  local local_a = Util.join(tmp_root, "local_a")
  Fs.mkdir_p(Util.join(local_a, "lua"))
  Fs.write_file(
    Util.join(local_a, "lua", "alpha.lua"),
    [[
    local M = {}
    function M.setup(opts)
      M.received = opts
    end
    return M
  ]]
  )

  local dev_root = Util.join(tmp_root, "dev_src")
  local dev_b = Util.join(dev_root, "beta")
  Fs.mkdir_p(Util.join(dev_b, "lua"))
  Fs.write_file(Util.join(dev_b, "lua", "beta.lua"), "return { ok = true }\n")

  local cond_loaded = false
  lazy.setup({
    {
      dir = local_a,
      name = "alpha",
      opts = { a = 1, nested = { x = true, y = 1 } },
    },
    {
      dir = local_a,
      name = "alpha",
      opts = function(_, opts)
        opts.nested.y = 2
        opts.from_fn = "yes"
        return opts
      end,
    },
    { "someone/only-optional", optional = true },
    { "someone/disabled-plug", enabled = false },
    {
      name = "cond-skip",
      virtual = true,
      cond = false,
      config = function()
        cond_loaded = true
      end,
    },
    { "myorg/beta", dev = true },
  }, {
    root = Util.join(tmp_root, "plugins_spec_test"),
    config_dir = Util.join(tmp_root, "cfg_spec_test"),
    lockfile = Util.join(tmp_root, "cfg_spec_test", "lazy-lock.json"),
    dev = { path = dev_root },
    actions = { enabled = false },
  })

  assert_true(Config.plugins["alpha"] ~= nil)
  assert_true(Config.plugins["only-optional"] == nil)
  assert_true(Config.plugins["disabled-plug"] == nil)
  assert_true(Config.disabled["disabled-plug"] ~= nil)
  assert_true(Config.plugins["cond-skip"] ~= nil)
  assert_true(not cond_loaded, "cond=false plugin should not run config")

  local alpha = require("alpha")
  assert_eq(alpha.received.a, 1)
  assert_eq(alpha.received.nested.x, true)
  assert_eq(alpha.received.nested.y, 2)
  assert_eq(alpha.received.from_fn, "yes")

  assert_eq(Config.plugins["beta"].dir, dev_b)
  assert_true(Config.plugins["beta"].dev)
  assert_true(require("beta").ok)
end)

test("loader: priority order, dependencies, lazy require, register() fallback, and import", function()
  local cfg_dir = Util.join(tmp_root, "cfg_loader")
  local plugins_spec_dir = Util.join(cfg_dir, "lua", "plugins")
  Fs.mkdir_p(plugins_spec_dir)

  local plug_dir = Util.join(tmp_root, "plug_modules")
  Fs.mkdir_p(Util.join(plug_dir, "dep_lib", "lua"))
  Fs.write_file(
    Util.join(plug_dir, "dep_lib", "lua", "dep_lib.lua"),
    [[
    local M = { value = 42 }
    return M
  ]]
  )

  Fs.mkdir_p(Util.join(plug_dir, "lazy_mod", "lua"))
  Fs.write_file(
    Util.join(plug_dir, "lazy_mod", "lua", "lazy_mod.lua"),
    [[
    local M = { configured = false }
    function M.setup(opts)
      M.configured = true
      M.greeting = opts.greeting
      M.dep_val = require("dep_lib").value
    end
    return M
  ]]
  )

  -- Plugin using Rex's existing `.register(opts)` pattern at repo root
  Fs.mkdir_p(Util.join(plug_dir, "reg_plug"))
  Fs.write_file(
    Util.join(plug_dir, "reg_plug", "reg_plug.lua"),
    [[
    local M = {}
    function M.register(opts)
      M.registered_with = opts
    end
    return M
  ]]
  )

  -- Plugin with `plugin/*.lua` auto-entry script
  Fs.mkdir_p(Util.join(plug_dir, "auto_entry", "plugin"))
  Fs.write_file(
    Util.join(plug_dir, "auto_entry", "plugin", "01_boot.lua"),
    "_G.__lazy_test_auto_entry = true\n"
  )

  -- Write an imported spec file in lua/plugins/extra.lua
  Fs.write_file(
    Util.join(plugins_spec_dir, "extra.lua"),
    string.format(
      [[
      return {
        { dir = %q, name = "auto_entry" },
      }
    ]],
      Util.join(plug_dir, "auto_entry")
    )
  )

  local order = {}
  local init_ran = false
  _G.__lazy_test_auto_entry = nil
  package.loaded["lazy_mod"] = nil
  package.loaded["dep_lib"] = nil
  package.loaded["reg_plug"] = nil

  lazy.setup({
    {
      name = "low_prio",
      virtual = true,
      priority = 10,
      config = function()
        order[#order + 1] = "low"
      end,
    },
    {
      name = "high_prio",
      virtual = true,
      priority = 1000,
      config = function()
        order[#order + 1] = "high"
      end,
    },
    {
      dir = Util.join(plug_dir, "lazy_mod"),
      name = "lazy_mod",
      lazy = true,
      dependencies = {
        { dir = Util.join(plug_dir, "dep_lib"), name = "dep_lib" },
      },
      init = function()
        init_ran = true
      end,
      opts = { greeting = "hello rex" },
    },
    {
      dir = Util.join(plug_dir, "reg_plug"),
      name = "reg_plug",
      opts = { flag = true },
    },
    { import = "plugins" },
  }, {
    root = Util.join(tmp_root, "root_loader"),
    config_dir = cfg_dir,
    lockfile = Util.join(cfg_dir, "lazy-lock.json"),
    actions = { enabled = false },
  })

  assert_eq(order[1], "high", "high priority plugin should load first")
  assert_eq(order[2], "low", "low priority plugin should load after high")
  assert_true(init_ran, "init() should run even for lazy=true plugin")
  assert_true(Config.plugins["lazy_mod"]._.loaded == nil, "lazy plugin must not be loaded at startup")
  assert_true(Config.plugins["dep_lib"]._.loaded == nil, "dependency of lazy plugin must stay unloaded")
  assert_true(_G.__lazy_test_auto_entry == true, "imported plugin's plugin/*.lua should execute")

  -- Check `.register(opts)` fallback worked
  local reg = require("reg_plug")
  assert_eq(reg.registered_with.flag, true)

  -- Trigger automatic lazy-load via require()!
  local lm = require("lazy_mod")
  assert_true(Config.plugins["lazy_mod"]._.loaded ~= nil, "lazy plugin should load on require")
  assert_true(Config.plugins["dep_lib"]._.loaded ~= nil, "dependency should load before lazy plugin")
  assert_true(lm.configured)
  assert_eq(lm.greeting, "hello rex")
  assert_eq(lm.dep_val, 42)

  -- Test deactivate() clears loaded state and package.loaded
  lazy.deactivate("lazy_mod")
  assert_true(Config.plugins["lazy_mod"]._.loaded == nil)
  assert_true(package.loaded["lazy_mod"] == nil)
  _G.__lazy_test_auto_entry = nil
end)

test("handlers: lazy action triggers plugin load before running", function()
  local act_plug = Util.join(tmp_root, "act_plug")
  Fs.mkdir_p(Util.join(act_plug, "lua"))
  Fs.write_file(
    Util.join(act_plug, "lua", "act_plug.lua"),
    [[
    local M = { calls = 0 }
    function M.setup(opts)
      M.prefix = opts.prefix
    end
    function M.hello(ctx, args)
      M.calls = M.calls + 1
      return (M.prefix or "") .. (args.who or "world")
    end
    return M
  ]]
  )

  package.loaded["act_plug"] = nil
  lazy.setup({
    {
      dir = act_plug,
      name = "act_plug",
      opts = { prefix = "hi " },
      actions = {
        {
          name = "test_lazy_act_hello",
          title = "Test Lazy Hello",
          method = "hello",
        },
      },
    },
  }, {
    root = Util.join(tmp_root, "root_handlers"),
    config_dir = Util.join(tmp_root, "cfg_handlers"),
    lockfile = Util.join(tmp_root, "cfg_handlers", "lazy-lock.json"),
    actions = { enabled = false },
  })

  local p = Config.plugins["act_plug"]
  assert_true(p.lazy == true, "plugin with actions should default to lazy=true")
  assert_true(p._.loaded == nil, "should not be loaded yet")
  assert_true(p._.registered and p._.registered.actions["test_lazy_act_hello"] ~= nil)

  local out = p._.registered.actions["test_lazy_act_hello"].run({}, { who = "rex" })
  assert_eq(out, "hi rex")
  assert_true(p._.loaded ~= nil, "invoking lazy action should load plugin")
end)

test("pkg metadata: lazy.lua inside plugin repo merges optional base spec", function()
  local pkg_dir = Util.join(tmp_root, "pkg_plug")
  Fs.mkdir_p(Util.join(pkg_dir, "lua"))
  Fs.write_file(
    Util.join(pkg_dir, "lazy.lua"),
    [[
    return {
      name = "pkg_plug",
      opts = { from_pkg = true, override_me = "pkg" },
    }
  ]]
  )
  Fs.write_file(
    Util.join(pkg_dir, "lua", "pkg_plug.lua"),
    [[
    local M = {}
    function M.setup(opts) M.opts = opts end
    return M
  ]]
  )

  package.loaded["pkg_plug"] = nil
  lazy.setup({
    {
      dir = pkg_dir,
      name = "pkg_plug",
      opts = { override_me = "user" },
    },
  }, {
    root = Util.join(tmp_root, "root_pkg"),
    config_dir = Util.join(tmp_root, "cfg_pkg"),
    lockfile = Util.join(tmp_root, "cfg_pkg", "lazy-lock.json"),
    actions = { enabled = false },
  })

  local mod = require("pkg_plug")
  assert_eq(mod.opts.from_pkg, true)
  assert_eq(mod.opts.override_me, "user")
end)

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
  local lock_path = Util.join(cfg_dir, "lazy-lock.json")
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
    git = { filter = false }, -- file:// local clone works cleanly with or without filter
    actions = { enabled = false },
  }

  lazy.setup(spec, opts)

  -- Initially not installed
  assert_true(not Config.plugins["plug-a"]._.installed)

  -- 1. Install
  local inst = lazy.install()
  assert_eq(#inst.installed, 3, "should install all 3 plugins")
  assert_eq(#inst.failed, 0, "no install failures: " .. Util.inspect(inst.failed))
  assert_eq(built_count, 1, "build hook should run on install")
  assert_true(Fs.fast_file_exists(lock_path), "lockfile should be written")

  -- Verify semver plugin checked out v1.2.0 (NOT v2.0.0!)
  local st1 = lazy.status()
  local by_name = {}
  for _, p in ipairs(st1.plugins) do
    by_name[p.name] = p
  end
  assert_eq(by_name["plug-ver"].full_commit, v12, "semver ^1.0 should pick v1.2.0 over v2.0.0")
  assert_eq(by_name["plug-a"].full_commit, repo_a.first_commit)

  -- Snapshot lockfile before pushing new commits
  local saved_lock = Fs.read_file(lock_path)

  -- Push new commits to repo_a and repo_b, and a v1.3.0 tag to repo_v
  local a_second = repo_a.commit_file("lua/plug_a.lua", "return { version = 2 }\n", "second commit on a")
  local _b_second = repo_b.commit_file("lua/plug_b.lua", "return { version = 2 }\n", "second commit on b")
  local v13 = repo_v.commit_file("lua/plug_ver.lua", "return { ver = '1.3.0' }\n", "v1.3.0", "v1.3.0")

  -- 2. Check updates (should detect plug-a and plug-ver, skip pinned plug-b)
  local chk = lazy.check()
  assert_eq(#chk.updates, 2, "should find updates for plug-a and plug-ver")
  assert_eq(#chk.pinned, 1, "plug-b should be reported pinned")

  -- 3. Update (should advance plug-a and plug-ver, leave plug-b pinned, re-run build)
  local upd = lazy.update()
  assert_eq(#upd.updated, 2, "should update plug-a and plug-ver")
  assert_eq(#upd.pinned, 1)
  assert_eq(#upd.failed, 0, "no update failures: " .. Util.inspect(upd.failed))
  assert_eq(built_count, 2, "build hook should re-run on update")

  local st2 = lazy.status()
  local by_name2 = {}
  for _, p in ipairs(st2.plugins) do
    by_name2[p.name] = p
  end
  assert_eq(by_name2["plug-a"].full_commit, a_second)
  assert_eq(by_name2["plug-b"].full_commit, repo_b.first_commit, "pinned plugin must stay at first commit")
  assert_eq(by_name2["plug-ver"].full_commit, v13, "semver ^1.0 should advance to v1.3.0")

  -- 4. Restore from earlier lockfile snapshot
  Fs.write_file(lock_path, saved_lock)
  local rest = lazy.restore()
  assert_eq(#rest.restored, 2, "should restore plug-a and plug-ver to locked commits")
  assert_eq(#rest.failed, 0)

  local st3 = lazy.status()
  local by_name3 = {}
  for _, p in ipairs(st3.plugins) do
    by_name3[p.name] = p
  end
  assert_eq(by_name3["plug-a"].full_commit, repo_a.first_commit, "plug-a restored to lockfile")
  assert_eq(by_name3["plug-ver"].full_commit, v12, "plug-ver restored to lockfile")

  -- 5. Clean unmanaged directory (and verify dry_run)
  local orphan = Util.join(plug_root, "orphan-plugin")
  Fs.mkdir_p(orphan)
  Fs.write_file(Util.join(orphan, "README.md"), "orphan\n")
  local dry = lazy.clean({ dry_run = true })
  assert_eq(#dry.removed, 1)
  assert_eq(dry.removed[1], "orphan-plugin")
  assert_true(Fs.is_dir(orphan), "dry_run must not delete directory")

  local cln = lazy.clean()
  assert_eq(#cln.removed, 1)
  assert_true(not Fs.is_dir(orphan), "clean must delete unmanaged directory")

  -- 6. Log, health, profile
  local logs = lazy.log({ plugins = "plug-a", limit = 5 })
  assert_true(logs["plug-a"] and #logs["plug-a"] >= 1)

  local health = lazy.health()
  assert_true(health.ok, "health check should pass")

  -- 7. Origin URL drift detection + auto-sync on update (reusing repo_b as new origin for plug-a)
  lazy.setup({ { name = "plug-a", url = repo_b.url } }, opts)
  local h_drift = lazy.health()
  local saw_origin_warn = false
  for _, c in ipairs(h_drift.checks) do
    if c.label == "plug-a" and c.detail and c.detail:find("origin", 1, true) then
      saw_origin_warn = true
    end
  end
  assert_true(saw_origin_warn, "health() should flag origin URL drift")
  local upd_origin = lazy.update({ plugins = "plug-a" })
  assert_eq(#upd_origin.failed, 0, "update() should sync origin cleanly: " .. Util.inspect(upd_origin.failed))
  assert_eq(require("lazy.manage.git").get_origin(Config.plugins["plug-a"].dir), repo_b.url)

  local prof = lazy.profile()
  assert_true(type(prof.setup_ms) == "number")
end)

test("hardening: owner/repo shorthand, dev.patterns fallback, and self-clean guard", function()
  local dev_root = Util.join(tmp_root, "dev_patterns")
  local local_plug = Util.join(dev_root, "local-one.rex")
  Fs.mkdir_p(Util.join(local_plug, "lua"))
  Fs.write_file(Util.join(local_plug, "lua", "local_one.lua"), "return { ok = true }\n")

  lazy.setup({
    { "kevinswiber/session-names.rex" },
    { "kevinswiber/with-suffix.rex.git" },
    { "kevinswiber/local-one.rex" },
    { "kevinswiber/not-checked-out.rex" },
  }, {
    root = Util.join(tmp_root, "root_shorthand"),
    config_dir = Util.join(tmp_root, "cfg_shorthand"),
    lockfile = Util.join(tmp_root, "cfg_shorthand", "lazy-lock.json"),
    dev = {
      path = dev_root,
      patterns = { "kevinswiber" },
      fallback = true,
    },
    actions = { enabled = false },
  })

  assert_eq(Config.plugins["session-names.rex"].url, "https://github.com/kevinswiber/session-names.rex.git")
  assert_eq(Config.plugins["with-suffix.rex"].url, "https://github.com/kevinswiber/with-suffix.rex.git")
  assert_eq(Config.plugins["local-one.rex"].dir, local_plug)
  assert_true(Config.plugins["local-one.rex"].dev == true)
  assert_true(Config.plugins["not-checked-out.rex"].dev == false, "dev.fallback should fall back to git root")

  -- Self-clean guard: Config.me inside `root` must never appear in Config.to_clean
  local fake_root = Util.join(tmp_root, "root_self_guard")
  local fake_me = Util.join(fake_root, "lazy.rex")
  Fs.mkdir_p(fake_me)
  local saved_me = Config.me
  Config.me = fake_me
  lazy.setup({}, {
    root = fake_root,
    config_dir = Util.join(tmp_root, "cfg_self_guard"),
    lockfile = Util.join(tmp_root, "cfg_self_guard", "lazy-lock.json"),
    actions = { enabled = false },
  })
  assert_eq(#Config.to_clean, 0, "lazy.rex must never schedule itself for cleanup")
  assert_eq(Config.options.dev.path, Util.norm("~/projects"), "dev.path should default to ~/projects")
  Config.me = saved_me

  -- Config lua/ path auto-registration + lua/plugins/<group>/init.lua + helper require + lazy.load({ plugins = ... })
  local mod_cfg = Util.join(tmp_root, "cfg_modular")
  Fs.mkdir_p(Util.join(mod_cfg, "lua", "plugins", "group"))
  Fs.write_file(
    Util.join(mod_cfg, "lua", "plugins", "group", "helper.lua"),
    "return { answer = 99 }\n"
  )
  Fs.write_file(
    Util.join(mod_cfg, "lua", "plugins", "group", "init.lua"),
    [[
    return {
      {
        name = "group_plug",
        virtual = true,
        lazy = true,
        config = function()
          _G.__lazy_modular_helper_val = require("plugins.group.helper").answer
        end,
      },
    }
  ]]
  )
  _G.__lazy_modular_helper_val = nil
  package.loaded["plugins.group.helper"] = nil
  lazy.setup("plugins", {
    root = Util.join(tmp_root, "root_modular"),
    config_dir = mod_cfg,
    lockfile = Util.join(mod_cfg, "lazy-lock.json"),
    actions = { enabled = false },
  })
  assert_true(_G.__lazy_modular_helper_val == nil, "lazy modular plugin should not run yet")
  lazy.load({ plugins = { "group_plug" } })
  assert_eq(_G.__lazy_modular_helper_val, 99, "helper inside config_dir/lua should be require()-able")
  _G.__lazy_modular_helper_val = nil
end)

-- Cleanup temp directory
Fs.rm_rf(tmp_root)

io.stderr:write(string.format("\nResults: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  error("lazy.rex test suite failed (" .. tostring(failed) .. " failure(s))", 0)
end
