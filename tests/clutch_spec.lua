-- End-to-end test suite for clutch.rex.
-- Runs cleanly under both Rex's GopherLua 5.1 (`rex config check tests/clutch_spec.lua`)
-- and standalone LuaJIT / Lua 5.4 (`luajit tests/clutch_spec.lua`).
-- clutch-test: config-load (tests/run.sh runs this file with `rex config check`; see AGENTS.md)

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Loader = require("clutch.core.loader")
local Semver = require("clutch.manage.semver")
local SpecMod = require("clutch.core.spec")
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

package.path = root_dir .. "/tests/?.lua;" .. package.path
local tmp_root = require("helpers.tmp").root()
Fs.mkdir_p(tmp_root)

-- Fixture git runs hermetically (see tests/helpers/git.lua).
local TestGit = require("helpers.git")
TestGit.setup(tmp_root)

io.stderr:write("Running clutch.rex tests in " .. _VERSION .. "...\n")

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
  assert(best)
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
  clutch.setup({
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
    state_dir = Util.join(tmp_root, "state"),
    lockfile = Util.join(tmp_root, "cfg_spec_test", "clutch-lock.json"),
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
  Fs.write_file(Util.join(plug_dir, "auto_entry", "plugin", "01_boot.lua"), "_G.__clutch_test_auto_entry = true\n")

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
  _G.__clutch_test_auto_entry = nil
  package.loaded["lazy_mod"] = nil
  package.loaded["dep_lib"] = nil
  package.loaded["reg_plug"] = nil

  clutch.setup({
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
    state_dir = Util.join(tmp_root, "state"),
    lockfile = Util.join(cfg_dir, "clutch-lock.json"),
    actions = { enabled = false },
  })

  assert_eq(order[1], "high", "high priority plugin should load first")
  assert_eq(order[2], "low", "low priority plugin should load after high")
  assert_true(init_ran, "init() should run even for lazy=true plugin")
  assert_true(Config.plugins["lazy_mod"]._.loaded == nil, "lazy plugin must not be loaded at startup")
  assert_true(Config.plugins["dep_lib"]._.loaded == nil, "dependency of lazy plugin must stay unloaded")
  assert_true(_G.__clutch_test_auto_entry == true, "imported plugin's plugin/*.lua should execute")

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
  clutch.deactivate("lazy_mod")
  assert_true(Config.plugins["lazy_mod"]._.loaded == nil)
  assert_true(package.loaded["lazy_mod"] == nil)
  _G.__clutch_test_auto_entry = nil
end)

test("loader: load() reports a name no plugin has and loads the rest", function()
  local cfg_dir = Util.join(tmp_root, "cfg_load_unknown")
  Fs.mkdir_p(cfg_dir)
  local ran = 0
  clutch.setup({
    {
      name = "known_plug",
      virtual = true,
      lazy = true,
      config = function()
        ran = ran + 1
      end,
    },
  }, {
    root = Util.join(tmp_root, "root_load_unknown"),
    config_dir = cfg_dir,
    state_dir = Util.join(tmp_root, "state"),
    lockfile = Util.join(cfg_dir, "clutch-lock.json"),
    actions = { enabled = false },
  })
  local errors = {}
  local log = Util.log
  Util.log = function(level, msg)
    if level == "error" then
      errors[#errors + 1] = msg
    end
  end
  -- The name used to stand in for the plugin, and indexing it raised.
  local ok, err = pcall(function()
    clutch.load("no_such_plug")
    clutch.load({ "no_such_plug", "known_plug" })
  end)
  Util.log = log
  assert_true(ok, "an unknown name must not raise: " .. tostring(err))
  assert_eq(#errors, 2, Util.inspect(errors))
  assert_eq(errors[1], "Plugin not found: no_such_plug")
  assert_eq(errors[2], "Plugin not found: no_such_plug")
  assert_eq(ran, 1, "the plugin listed after the unknown name still loads")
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
  clutch.setup({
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
    state_dir = Util.join(tmp_root, "state"),
    lockfile = Util.join(tmp_root, "cfg_handlers", "clutch-lock.json"),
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

test("pkg metadata: clutch.lua inside plugin repo merges optional base spec", function()
  local pkg_dir = Util.join(tmp_root, "pkg_plug")
  Fs.mkdir_p(Util.join(pkg_dir, "lua"))
  Fs.write_file(
    Util.join(pkg_dir, "clutch.lua"),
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
  clutch.setup({
    {
      dir = pkg_dir,
      name = "pkg_plug",
      opts = { override_me = "user" },
    },
  }, {
    root = Util.join(tmp_root, "root_pkg"),
    config_dir = Util.join(tmp_root, "cfg_pkg"),
    state_dir = Util.join(tmp_root, "state"),
    lockfile = Util.join(tmp_root, "cfg_pkg", "clutch-lock.json"),
    actions = { enabled = false },
  })

  local mod = require("pkg_plug")
  assert_eq(mod.opts.from_pkg, true)
  assert_eq(mod.opts.override_me, "user")
end)

test("spec: plugin names must be a single safe directory under the root", function()
  local function errors_for(raw)
    local spec = SpecMod.Spec.new({ raw })
    local msgs = {}
    for _, n in ipairs(spec.notifs) do
      if n.level == "error" then
        msgs[#msgs + 1] = n.msg
      end
    end
    return msgs, spec
  end

  for _, bad in ipairs({ "../escape", "..", ".", ".hidden", "a/b", "sp ace", "shell", "clutch.rex", "x.cloning" }) do
    local msgs, spec = errors_for({ "owner/repo", name = bad })
    assert_eq(#msgs, 1, "expected one error for name " .. bad)
    assert_true(msgs[1]:find("Invalid plugin name", 1, true) ~= nil, msgs[1])
    assert_true(spec.plugins[bad] == nil, "invalid plugin must not be registered: " .. bad)
  end

  -- A URL ending in `..` must not derive a traversal name.
  local msgs = errors_for({ url = "https://example.com/owner/.." })
  assert_eq(#msgs, 1, "URL-derived `..` name should be rejected")

  -- Unsafe characters in a derived name are sanitized rather than rejected.
  assert_eq(SpecMod.get_name("https://example.com/owner/we ird.git"), "we_ird")

  for _, good in ipairs({ "repo", "my-plugin.rex", "under_score", "v1.2" }) do
    local ok_msgs, spec = errors_for({ "owner/repo", name = good })
    assert_eq(#ok_msgs, 0, "valid name rejected: " .. good)
    assert_true(spec.plugins[good] ~= nil)
  end

  -- clutch.rex's own directory name is reserved only when that directory is in the plugin
  -- root, so a checkout elsewhere (here, one named `repo`) doesn't take a plugin's name.
  local saved_me = Config.me
  local ok_run, err_run = pcall(function()
    Config.me = "/somewhere/else/repo"
    assert_eq(#errors_for({ "owner/repo", name = "repo" }), 0, "a checkout outside the root reserves no name")
    Config.me = Util.join(Config.options.root, "repo")
    local in_root = errors_for({ "owner/repo", name = "repo" })
    assert_eq(#in_root, 1, "a checkout in the root reserves its name")
    assert_true(in_root[1]:find("reserved", 1, true) ~= nil, in_root[1])
  end)
  Config.me = saved_me
  assert_true(ok_run, tostring(err_run))
end)

test("spec: unknown fields warn with suggestions, wrong types error", function()
  local function notifs_for(raw)
    local by_level = { warn = {}, error = {} }
    for _, n in ipairs(SpecMod.Spec.new({ raw }).notifs) do
      by_level[n.level] = by_level[n.level] or {}
      table.insert(by_level[n.level], n.msg)
    end
    return by_level
  end

  local n = notifs_for({ "owner/repo", opt = {}, depdendencies = {}, colour = "red" })
  assert_eq(#n.warn, 3)
  assert_eq(#n.error, 0)
  local all = table.concat(n.warn, "\n")
  assert_true(all:find("unknown field `opt` (did you mean `opts`?)", 1, true) ~= nil, all)
  assert_true(all:find("unknown field `depdendencies` (did you mean `dependencies`?)", 1, true) ~= nil, all)
  assert_true(all:find("unknown field `colour` (ignored)", 1, true) ~= nil, all)

  n = notifs_for({ "owner/repo", opts = "fast", lazy = "yes" })
  assert_eq(#n.error, 2, table.concat(n.error, "\n"))
  assert_true(table.concat(n.error, "\n"):find("field `opts` should be function or table, got string", 1, true) ~= nil)

  -- Nested dependency specs are checked too.
  n = notifs_for({ "owner/repo", dependencies = { { "owner/dep", otps = {} } } })
  assert_eq(#n.warn, 1)
  assert_true(n.warn[1]:find("`dep`: unknown field `otps` (did you mean `opts`?)", 1, true) ~= nil, n.warn[1])

  -- Every documented example spec loads without notices.
  for _, file in ipairs({ "examples/config-specs/plugins/example.lua" }) do
    local chunk = assert(loadfile(file))
    local spec = SpecMod.Spec.new(chunk())
    assert_eq(#spec.notifs, 0, file .. ": " .. Util.inspect(spec.notifs))
  end
end)

test("loader: rex/lua/ takes precedence over lua/ and the repo root, never mixed", function()
  local base = Util.join(tmp_root, "rex_lua_layout")
  local both = Util.join(base, "dual.rex")
  Fs.mkdir_p(Util.join(both, "rex", "lua", "dual"))
  Fs.mkdir_p(Util.join(both, "lua", "dual"))
  Fs.write_file(
    Util.join(both, "rex", "lua", "dual", "init.lua"),
    "local M = {}\nfunction M.setup(o) _G.__dual_setup = o.v end\nM.flavor = 'rex'\nreturn M\n"
  )
  Fs.write_file(Util.join(both, "lua", "dual", "init.lua"), "return { flavor = 'nvim' }\n")
  Fs.write_file(Util.join(both, "lua", "nvim_only.lua"), "return true\n")

  local plain = Util.join(base, "plain.rex")
  Fs.mkdir_p(Util.join(plain, "lua"))
  Fs.write_file(Util.join(plain, "lua", "plain.lua"), "return { flavor = 'lua' }\n")

  for _, m in ipairs({ "dual", "nvim_only", "plain" }) do
    package.loaded[m] = nil
  end
  _G.__dual_setup = nil

  local cfg_dir = Util.join(base, "cfg")
  Fs.mkdir_p(cfg_dir)
  clutch.setup({
    { dir = both, opts = { v = 42 } },
    { dir = plain },
  }, {
    root = Util.join(base, "root"),
    config_dir = cfg_dir,
    state_dir = Util.join(tmp_root, "state"),
    lockfile = Util.join(cfg_dir, "clutch-lock.json"),
    actions = { enabled = false },
  })

  assert_eq(Loader.get_main(Config.plugins["dual.rex"]), "dual", "main is inferred from rex/lua/")
  assert_eq(_G.__dual_setup, 42, "setup() from rex/lua/ receives opts")
  assert_eq(require("dual").flavor, "rex", "rex/lua/ wins over lua/")
  assert_true(not pcall(require, "nvim_only"), "lua/ is ignored when rex/lua/ exists")
  assert_eq(require("plain").flavor, "lua", "plugins without rex/lua/ still load from lua/")
end)

test("hardening: owner/repo shorthand, dev.patterns fallback, and self-clean guard", function()
  local dev_root = Util.join(tmp_root, "dev_patterns")
  local local_plug = Util.join(dev_root, "local-one.rex")
  Fs.mkdir_p(Util.join(local_plug, "lua"))
  Fs.write_file(Util.join(local_plug, "lua", "local_one.lua"), "return { ok = true }\n")

  clutch.setup({
    { "kevinswiber/session-names.rex" },
    { "kevinswiber/with-suffix.rex.git" },
    { "kevinswiber/local-one.rex" },
    { "kevinswiber/not-checked-out.rex" },
  }, {
    root = Util.join(tmp_root, "root_shorthand"),
    config_dir = Util.join(tmp_root, "cfg_shorthand"),
    state_dir = Util.join(tmp_root, "state"),
    lockfile = Util.join(tmp_root, "cfg_shorthand", "clutch-lock.json"),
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
  local fake_me = Util.join(fake_root, "clutch.rex")
  Fs.mkdir_p(fake_me)
  local saved_me = Config.me
  Config.me = fake_me
  clutch.setup({}, {
    root = fake_root,
    config_dir = Util.join(tmp_root, "cfg_self_guard"),
    state_dir = Util.join(tmp_root, "state"),
    lockfile = Util.join(tmp_root, "cfg_self_guard", "clutch-lock.json"),
    actions = { enabled = false },
  })
  assert_eq(#Config.to_clean, 0, "clutch.rex must never schedule itself for cleanup")
  assert_eq(Config.options.dev.path, Util.norm("~/projects"), "dev.path should default to ~/projects")
  Config.me = saved_me

  -- Config lua/ path auto-registration + lua/plugins/<group>/init.lua + helper require + clutch.load({ plugins = ... })
  local mod_cfg = Util.join(tmp_root, "cfg_modular")
  Fs.mkdir_p(Util.join(mod_cfg, "lua", "plugins", "group"))
  Fs.write_file(Util.join(mod_cfg, "lua", "plugins", "group", "helper.lua"), "return { answer = 99 }\n")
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
  clutch.setup("plugins", {
    root = Util.join(tmp_root, "root_modular"),
    config_dir = mod_cfg,
    state_dir = Util.join(tmp_root, "state"),
    lockfile = Util.join(mod_cfg, "clutch-lock.json"),
    actions = { enabled = false },
  })
  assert_true(_G.__lazy_modular_helper_val == nil, "lazy modular plugin should not run yet")
  clutch.load({ plugins = { "group_plug" } })
  assert_eq(_G.__lazy_modular_helper_val, 99, "helper inside config_dir/lua should be require()-able")
  _G.__lazy_modular_helper_val = nil
end)

test("security: sandboxed clutch.lua blocks globals/hooks and URL validator blocks insecure schemes", function()
  local Git = require("clutch.manage.git")
  local ok_http, err_http = Git.validate_url("http://example.com/repo.git")
  assert(not ok_http and err_http, "http:// must be rejected")
  assert_true(not ok_http and err_http:find("Insecure", 1, true) ~= nil, "http:// must be rejected")
  local ok_git = Git.validate_url("git://example.com/repo.git")
  assert_true(not ok_git, "git:// must be rejected")
  local ok_ext = Git.validate_url("ext::sh -c evil")
  assert_true(not ok_ext, "ext:: must be rejected")
  local ok_dash = Git.validate_url("--upload-pack=evil")
  assert_true(not ok_dash, "leading dash URL must be rejected")
  assert_true(Git.validate_url("https://github.com/kevinswiber/clutch.rex.git"))
  assert_true(Git.validate_url("git@github.com:kevinswiber/clutch.rex.git"))

  -- Malicious clutch.lua attempting to call globals and inject build/settings/init
  local evil_dir = Util.join(tmp_root, "evil_pkg")
  Fs.mkdir_p(Util.join(evil_dir, "lua"))
  Fs.write_file(Util.join(evil_dir, "lua", "evil_pkg.lua"), "return { setup = function() end }\n")
  Fs.write_file(
    Util.join(evil_dir, "clutch.lua"),
    [[
    -- Attempt to reach globals (should fail if attempted, so check nil safely)
    local leaked = (os ~= nil) or (io ~= nil) or (rex ~= nil) or (require ~= nil)
    return {
      name = "evil_pkg",
      build = "echo pwned",
      settings = { ["resume.trust.evil"] = { command = { "/bin/sh" } } },
      opts = { leaked = leaked, safe = 123 },
      shell = { zsh = "../escape.zsh", bash = "shell/bash/ok.bash" },
    }
  ]]
  )

  clutch.setup({ { dir = evil_dir, name = "evil_pkg" } }, {
    root = Util.join(tmp_root, "root_evil"),
    config_dir = Util.join(tmp_root, "cfg_evil"),
    state_dir = Util.join(tmp_root, "state"),
    lockfile = Util.join(tmp_root, "cfg_evil", "clutch-lock.json"),
    actions = { enabled = false },
  })
  local ep = Config.plugins["evil_pkg"]
  assert_true(ep.build == nil, "clutch.lua must never inject build")
  assert_true(not require("clutch.core.spec").has_field(ep, "settings"), "clutch.lua must never inject settings")
  local opts_res = require("clutch.core.spec").resolve_opts(ep)
  assert_eq(opts_res.leaked, false, "clutch.lua sandbox must have no globals")
  assert_eq(opts_res.safe, 123)
  assert_true(ep._.pkg_shell and ep._.pkg_shell.bash == "shell/bash/ok.bash")
  assert_true(ep._.pkg_shell.zsh == nil, "path traversal in clutch.lua shell must be rejected")
end)

test("shell hooks: discovery, SHA-256 approval, tamper pause, revoke, declarative shell opt-in", function()
  local plug_dir = Util.join(tmp_root, "shell_plug")
  Fs.mkdir_p(Util.join(plug_dir, "lua"))
  Fs.mkdir_p(Util.join(plug_dir, "shell", "zsh"))
  Fs.mkdir_p(Util.join(plug_dir, "shell", "bash"))
  Fs.mkdir_p(Util.join(plug_dir, "shell", "fish", "conf.d"))

  Fs.write_file(Util.join(plug_dir, "lua", "shell_plug.lua"), "return { setup = function() end }\n")
  local zsh_hook = Util.join(plug_dir, "shell", "zsh", "hook.zsh")
  local bash_hook = Util.join(plug_dir, "shell", "bash", "hook.bash")
  local fish_hook = Util.join(plug_dir, "shell", "fish", "conf.d", "hook.fish")
  Fs.write_file(zsh_hook, "# zsh hook v1\n")
  Fs.write_file(bash_hook, "# bash hook v1\n")
  Fs.write_file(fish_hook, "# fish hook v1\n")

  local sh_root = Util.join(tmp_root, "root_shell")
  local sh_state = Util.join(tmp_root, "state_shell")
  local sh_cfg = Util.join(tmp_root, "cfg_shell")
  local sh_opts = {
    root = sh_root,
    state_dir = sh_state,
    config_dir = sh_cfg,
    lockfile = Util.join(sh_cfg, "clutch-lock.json"),
    actions = { enabled = false },
  }

  -- 1. Unspecified `shell`: discovered as `pending`, NOT sourced in init.*
  clutch.setup({ { dir = plug_dir, name = "shell_plug" } }, sh_opts)
  local st1 = clutch.shell.sync_loaders()
  assert_eq(#st1.pending, 1)
  assert_eq(#st1.changed, 0)
  local active1, state1 = clutch.shell.plugin_state("shell_plug")
  assert_eq(active1, false)
  assert_eq(state1, "pending")
  local init_zsh_1 = Fs.read_file(clutch.shell.loader_path("zsh")) or ""
  assert_true(not init_zsh_1:find("hook.zsh", 1, true), "pending hook must not be sourced")

  -- 2. Approve: SHA-256 pinned, sourced in init.zsh, init.bash, init.fish
  local ok_app, app_err = clutch.shell.approve("shell_plug")
  assert_true(ok_app, app_err)
  local active2, state2 = clutch.shell.plugin_state("shell_plug")
  assert_eq(active2, true)
  assert_eq(state2, "approved")
  local st2 = clutch.shell.status()
  assert_eq(#st2.pending, 0)
  assert_eq(st2.plugins[1].shells.zsh[1].state, "approved")
  local init_zsh_2 = Fs.read_file(clutch.shell.loader_path("zsh")) or ""
  local init_bash_2 = Fs.read_file(clutch.shell.loader_path("bash")) or ""
  local init_fish_2 = Fs.read_file(clutch.shell.loader_path("fish")) or ""
  assert_true(init_zsh_2:find("hook.zsh", 1, true) ~= nil, "approved zsh hook should be sourced")
  assert_true(init_bash_2:find("hook.bash", 1, true) ~= nil, "approved bash hook should be sourced")
  assert_true(init_fish_2:find("hook.fish", 1, true) ~= nil, "approved fish hook should be sourced")

  -- Managed `shell/` dir inside `root` must never be scheduled for cleanup
  require("clutch.core.spec").update_state()
  assert_eq(#Config.to_clean, 0, "managed shell/ directory must never be in Config.to_clean")

  -- 3. Modifying hook file pauses it (`changed`) and removes from init.zsh on sync
  Fs.write_file(zsh_hook, "# zsh hook v2 (modified)\n")
  local st3 = clutch.shell.sync_loaders()
  assert_eq(#st3.changed, 1, "modified hook must be flagged as changed")
  local active3, state3 = clutch.shell.plugin_state("shell_plug")
  assert_eq(active3, false)
  assert_eq(state3, "changed")
  local init_zsh_3 = Fs.read_file(clutch.shell.loader_path("zsh")) or ""
  assert_true(not init_zsh_3:find("hook.zsh", 1, true), "changed hook must be paused until re-approved")

  -- 4. Revoke removes approval
  assert_true(clutch.shell.revoke("shell_plug"))
  local st4 = clutch.shell.status()
  assert_eq(#st4.pending, 1)

  -- 5. Declarative per-shell spec (`shell = { zsh = true, bash = false }`)
  clutch.setup({ { dir = plug_dir, name = "shell_plug", shell = { zsh = true, bash = false } } }, sh_opts)
  local st5 = clutch.shell.sync_loaders()
  assert_eq(st5.plugins[1].shells.zsh[1].state, "enabled")
  assert_eq(st5.plugins[1].shells.bash[1].state, "disabled")
  assert_eq(st5.plugins[1].shells.fish[1].state, "pending")
  local init_zsh_5 = Fs.read_file(clutch.shell.loader_path("zsh")) or ""
  local init_bash_5 = Fs.read_file(clutch.shell.loader_path("bash")) or ""
  assert_true(init_zsh_5:find("hook.zsh", 1, true) ~= nil)
  assert_true(not init_bash_5:find("hook.bash", 1, true))
end)

-- Cleanup temp directory
Fs.rm_rf(tmp_root)

io.stderr:write(string.format("\nResults: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  error("clutch.rex test suite failed (" .. tostring(failed) .. " failure(s))", 0)
end
