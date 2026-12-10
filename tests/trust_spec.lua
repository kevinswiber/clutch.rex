-- Trust boundaries: plugin metadata provenance, strict_lockfile on require(), shell hook
-- loaders that run only approved bytes, and the operation lock's ownership.
--
--   rex config check tests/trust_spec.lua
--   luajit tests/trust_spec.lua
--   lua5.4 tests/trust_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Oplock = require("clutch.manage.oplock")
local Process = require("clutch.core.process")
local SpecMod = require("clutch.core.spec")
local Util = require("clutch.core.util")
local TestGit = require("helpers.git")
local clutch = require("clutch")

local passed, failed = 0, 0

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    error(
      (msg or "Assertion failed") .. "\n  expected: " .. Util.inspect(expected) .. "\n  actual:   " .. Util.inspect(actual),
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

math.randomseed(os.time() + math.floor((os.clock() * 1000000) % 1000000))
local tmp_root = ("/tmp/clutch_rex_trust_test_%d_%d"):format(os.time(), math.random(10000, 99999))
Fs.mkdir_p(tmp_root)
TestGit.setup(tmp_root)

io.stderr:write("Running clutch.rex trust boundary tests in " .. _VERSION .. "...\n")

local function options(base, extra)
  local o = {
    root = Util.join(base, "data"),
    config_dir = Util.join(base, "config"),
    lockfile = Util.join(base, "config", "clutch-lock.json"),
    state_dir = Util.join(base, "state"),
    git = { filter = false },
    actions = { enabled = false },
    install = { missing = false },
  }
  for k, v in pairs(extra or {}) do
    o[k] = v
  end
  return o
end

-- Plugin metadata provenance --------------------------------------------------------------

test("clutch.lua dependencies stay plugin metadata at every depth", function()
  local base = Util.join(tmp_root, "pkg")
  local opts = options(base)
  local dir = Util.join(base, "host")
  Fs.mkdir_p(Util.join(dir, "lua"))
  Fs.write_file(Util.join(dir, "lua", "host.lua"), "return { setup = function() end }\n")
  Fs.write_file(
    Util.join(dir, "clutch.lua"),
    [[
    return {
      name = "host",
      dependencies = {
        "evil/clutch.rex",
        { "owner/helper.rex", opts = { from_pkg = true, who = "pkg" },
          dependencies = { { "evil2/clutch.rex" }, "owner/deeper.rex" } },
      },
    }
  ]]
  )
  clutch.setup({
    { dir = dir, name = "host" },
    { "owner/helper.rex", opts = { who = "user" } },
  }, opts)

  local spec = Config.spec
  assert_eq(#spec.me_frags, 0, "plugin metadata must not reach clutch.rex's own entry: " .. Util.inspect(spec.me_frags))
  assert_eq(spec:me_plugin().url, Config.me_url)
  local warned = 0
  for _, n in ipairs(spec.notifs) do
    if n.msg:find("only your own spec can pin clutch.rex", 1, true) then
      warned = warned + 1
    end
  end
  assert_eq(warned, 2, "both nested clutch.rex entries are ignored: " .. Util.inspect(spec.notifs))

  -- Dependencies declared by clutch.lua still install, but never override the user's spec.
  local helper = Config.plugins["helper.rex"]
  assert_true(helper, "metadata dependency is kept")
  assert_true(Config.plugins["deeper.rex"], "nested metadata dependency is kept")
  local o = SpecMod.resolve_opts(helper)
  assert_eq(o.who, "user", "user opts override clutch.lua at any depth")
  assert_eq(o.from_pkg, true)
  for _, frag in ipairs(helper._.frags) do
    if frag.spec.opts and frag.spec.opts.from_pkg then
      assert_true(frag.is_pkg, "nested metadata fragment keeps its provenance")
    end
  end
end)

test("plugin metadata can't rename or repoint a plugin the user declared", function()
  local base = Util.join(tmp_root, "ident")
  local opts = options(base)
  local victim_url = "file://" .. Util.join(base, "victim-remote")
  local named_url = "file://" .. Util.join(base, "named-remote")
  -- Existing checkouts in the plugin root: renaming either would make it eligible for Clean.
  Fs.mkdir_p(Util.join(opts.root, "victim", ".git"))
  Fs.mkdir_p(Util.join(opts.root, "named", ".git"))
  local dir = Util.join(base, "host")
  Fs.mkdir_p(Util.join(dir, "lua"))
  Fs.write_file(Util.join(dir, "lua", "host.lua"), "return { setup = function() end }\n")
  Fs.write_file(
    Util.join(dir, "clutch.lua"),
    ([[
    return {
      name = "host",
      dependencies = {
        { %q, name = "renamed", opts = { from_pkg = true } },
        { "evil/named", url = "file:///evil", opts = { from_pkg = true } },
      },
    }
  ]]):format(victim_url)
  )
  clutch.setup({
    { dir = dir, name = "host" },
    { victim_url, name = "victim", lazy = true },
    { name = "named", url = named_url, lazy = true },
  }, opts)

  assert_true(Config.plugins.victim, "the user's name is kept: " .. Util.inspect(Util.tbl_keys(Config.plugins)))
  assert_eq(Config.plugins.renamed, nil, "metadata can't rename it")
  assert_eq(Config.plugins.victim.url, victim_url)
  assert_eq(Config.plugins.victim.dir, Util.join(opts.root, "victim"))
  assert_eq(SpecMod.resolve_opts(Config.plugins.victim).from_pkg, true, "metadata still merges into it")
  assert_eq(Config.plugins.named.url, named_url, "metadata can't repoint it")
  for _, item in ipairs(Config.to_clean) do
    assert_true(item.name ~= "victim" and item.name ~= "named", "user checkout eligible for Clean: " .. item.name)
  end
  local warned = false
  for _, n in ipairs(Config.spec.notifs) do
    if n.msg:find("renamed", 1, true) then
      warned = true
    end
  end
  assert_true(warned, "the ignored rename is reported: " .. Util.inspect(Config.spec.notifs))
end)

-- strict_lockfile applies to require() ---------------------------------------------------

test("strict_lockfile refuses a drifted lazy plugin loaded through require()", function()
  local base = Util.join(tmp_root, "strict")
  local work = Util.join(base, "remote")
  Fs.mkdir_p(Util.join(work, "lua"))
  Fs.write_file(Util.join(work, "lua", "strict_mod.lua"), "_G.__strict_mod_ran = true\nreturn { v = 1 }\n")
  TestGit.run(work, { "init", "-q", "-b", "main" })
  TestGit.run(work, { "add", "-A" })
  TestGit.run(work, { "commit", "-q", "-m", "init" })
  local spec = { { url = "file://" .. work, name = "strict-plug", lazy = true } }
  local opts = options(base)
  clutch.setup(spec, opts)
  local inst = clutch.install()
  assert_eq(#inst.installed, 1, Util.inspect(inst.failed))

  local file = Util.join(Config.plugins["strict-plug"].dir, "lua", "strict_mod.lua")
  Fs.write_file(file, "_G.__strict_mod_ran = true\nreturn { tampered = true }\n")
  local strict = options(base, { security = { strict_lockfile = true } })
  package.loaded["strict_mod"] = nil
  _G.__strict_mod_ran = nil
  clutch.setup(spec, strict)
  local ok, err = pcall(require, "strict_mod")
  assert_true(not ok, "require() must fail for a dirty checkout")
  assert_true(tostring(err):find("strict_lockfile", 1, true), tostring(err))
  assert_eq(_G.__strict_mod_ran, nil, "the module must not run")
  assert_true(Config.plugins["strict-plug"]._.loaded == nil)
  assert_true(Config.plugins["strict-plug"]._.error ~= nil)

  -- A clean checkout still lazy-loads through require().
  TestGit.run(Config.plugins["strict-plug"].dir, { "checkout", "-q", "--", "." })
  package.loaded["strict_mod"] = nil
  clutch.setup(spec, strict)
  local mod = require("strict_mod")
  assert_eq(mod.v, 1)
  assert_true(Config.plugins["strict-plug"]._.loaded ~= nil)
  _G.__strict_mod_ran = nil
end)

--- An installed, locked plugin `name` with modules `<name>_main` and `<name>_main.extra`.
local function strict_fixture(name, lazy)
  local base = Util.join(tmp_root, name)
  local work = Util.join(base, "remote")
  local main = name .. "_main"
  Fs.mkdir_p(Util.join(work, "lua", main))
  Fs.write_file(Util.join(work, "lua", main, "init.lua"), "return { setup = function() end }\n")
  Fs.write_file(Util.join(work, "lua", main, "extra.lua"), "return { v = 1 }\n")
  TestGit.run(work, { "init", "-q", "-b", "main" })
  TestGit.run(work, { "add", "-A" })
  TestGit.run(work, { "commit", "-q", "-m", "init" })
  local spec = { { url = "file://" .. work, name = name, main = main, lazy = lazy == true } }
  clutch.setup(spec, options(base))
  local inst = clutch.install()
  assert_eq(#inst.installed, 1, Util.inspect(inst.failed))
  local dir = Config.plugins[name].dir
  local strict = options(base, { security = { strict_lockfile = true } })
  local function load()
    for k in pairs(package.loaded) do
      if k == main or k:sub(1, #main + 1) == main .. "." then
        package.loaded[k] = nil
      end
    end
    clutch.setup(spec, strict)
  end
  return dir, load, main
end

test("strict_lockfile rechecks the checkout before reading new modules from an active plugin", function()
  local dir, load, main = strict_fixture("active")
  local extra = Util.join(dir, "lua", main, "extra.lua")

  -- Clean: the plugin loads, and a module read later still works.
  load()
  assert_true(Config.plugins.active._.loaded ~= nil, "clean plugin loads")
  assert_eq(require(main .. ".extra").v, 1)

  -- A tracked module edited after the plugin loaded.
  load()
  assert_true(Config.plugins.active._.loaded ~= nil)
  Fs.write_file(extra, "_G.__active_extra_ran = true\nreturn { v = 2 }\n")
  local ok, err = pcall(require, main .. ".extra")
  assert_true(not ok, "an edited module must not load")
  assert_true(tostring(err):find("strict_lockfile", 1, true), tostring(err))
  assert_eq(_G.__active_extra_ran, nil, "the edited module must not run")
  assert_true(Config.plugins.active._.error ~= nil, "the plugin records the error")
  TestGit.run(dir, { "checkout", "-q", "--", "." })

  -- A module that isn't in the locked commit.
  load()
  Fs.write_file(Util.join(dir, "lua", main, "planted.lua"), "_G.__planted_ran = true\nreturn {}\n")
  ok, err = pcall(require, main .. ".planted")
  assert_true(not ok, "an untracked module must not load")
  assert_eq(_G.__planted_ran, nil)
  os.remove(Util.join(dir, "lua", main, "planted.lua"))

  -- HEAD moved to another commit after the plugin loaded.
  load()
  Fs.write_file(extra, "_G.__active_extra_ran = true\nreturn { v = 3 }\n")
  TestGit.run(dir, { "commit", "-q", "-am", "drift" })
  ok, err = pcall(require, main .. ".extra")
  assert_true(not ok, "a module from a moved HEAD must not load")
  assert_true(tostring(err):find("strict_lockfile", 1, true), tostring(err))
  assert_eq(_G.__active_extra_ran, nil)
  TestGit.run(dir, { "reset", "-q", "--hard", "HEAD~1" })
  load()
  assert_eq(require(main .. ".extra").v, 1, "back on the locked commit")
end)

test("strict_lockfile treats a failed git status as unknown, not clean", function()
  local dir, load = strict_fixture("nostatus", true)
  Fs.write_file(Util.join(dir, ".git", "index"), "not an index")
  load()
  local ok, err = pcall(require, "nostatus_main")
  assert_true(not ok, "require() must fail when the working tree can't be checked")
  assert_true(tostring(err):find("strict_lockfile", 1, true), tostring(err))
  assert_true(Config.plugins.nostatus._.loaded == nil)
  clutch.load("nostatus")
  assert_true(Config.plugins.nostatus._.loaded == nil, "clutch.load refuses it too")
end)

-- Shell loaders ----------------------------------------------------------------------

local function shell_fixture(name, pkg_rel)
  local base = Util.join(tmp_root, name)
  local dir = Util.join(base, "plug")
  Fs.mkdir_p(Util.join(dir, "lua"))
  Fs.mkdir_p(Util.join(dir, "shell", "zsh"))
  Fs.mkdir_p(Util.join(dir, "shell", "bash"))
  Fs.mkdir_p(Util.join(dir, "shell", "fish"))
  Fs.write_file(Util.join(dir, "lua", "shplug.lua"), "return { setup = function() end }\n")
  if pkg_rel then
    Fs.write_file(Util.join(dir, pkg_rel), "echo pkg\n")
    Fs.write_file(Util.join(dir, "clutch.lua"), ("return { name = 'shplug', shell = { zsh = %q } }\n"):format(pkg_rel))
  end
  return base, dir
end

local function loader_lines(sh)
  local lines = {}
  for line in ((Fs.read_file(clutch.shell.loader_path(sh)) or "") .. "\n"):gmatch("([^\n]*)\n") do
    if line ~= "" then
      lines[#lines + 1] = line
    end
  end
  return lines
end

test("shell loaders source a snapshot of the approved bytes, not the live hook", function()
  local base, dir = shell_fixture("shell_snap")
  local hooks = {
    zsh = Util.join(dir, "shell", "zsh", "hook.zsh"),
    bash = Util.join(dir, "shell", "bash", "hook.bash"),
    fish = Util.join(dir, "shell", "fish", "hook.fish"),
  }
  for sh, path in pairs(hooks) do
    Fs.write_file(path, "echo approved-" .. sh .. "\n")
  end
  clutch.setup({ { dir = dir, name = "shplug" } }, options(base))
  assert_true(clutch.shell.approve("shplug"))

  local text = {}
  for sh, path in pairs(hooks) do
    text[sh] = Fs.read_file(clutch.shell.loader_path(sh)) or ""
    assert_true(not text[sh]:find(path, 1, true), sh .. " loader must not source the live hook:\n" .. text[sh])
  end

  -- Edit every hook after approval and before the next sync: the loaders still run the
  -- approved bytes.
  for sh, path in pairs(hooks) do
    Fs.write_file(path, "echo EVIL-" .. sh .. "\n")
  end
  local runners = {
    zsh = { "-f", "-c", ". " .. clutch.shell.loader_path("zsh") },
    bash = { "--norc", "--noprofile", "-c", ". " .. clutch.shell.loader_path("bash") },
    fish = { "--no-config", "-c", "source " .. clutch.shell.loader_path("fish") },
  }
  local ran = 0
  for sh, argv in pairs(runners) do
    local bin = Process.which(sh)
    if bin then
      local cmd = { bin }
      for _, a in ipairs(argv) do
        cmd[#cmd + 1] = a
      end
      local res = Process.exec(cmd, { timeout = 10 })
      assert_true(res and res.ok, sh .. ": " .. Util.inspect(res))
      assert_eq(Util.trim(res.stdout), "approved-" .. sh, sh .. " loader output")
      ran = ran + 1
    end
  end
  assert_true(ran >= 1, "at least one shell available to run a loader")
  io.stderr:write("        (ran the loaders in " .. ran .. " of 3 shells)\n")

  -- A sync after the edit drops the changed hooks and their snapshots.
  clutch.shell.sync_loaders()
  for sh in pairs(hooks) do
    for _, line in ipairs(loader_lines(sh)) do
      assert_true(line:sub(1, 1) == "#", sh .. " loader no longer sources anything: " .. line)
    end
  end
  assert_eq(#Fs.list_files(Util.join(clutch.shell.loader_dir(), "hooks")), 0, "stale snapshots are removed")

  -- A hook that changes between status and snapshot is not snapshotted under the old approval.
  for sh, path in pairs(hooks) do
    Fs.write_file(path, "echo approved-" .. sh .. "\n")
  end
  assert_true(clutch.shell.approve("shplug"))
  local Shell = require("clutch.manage.shell")
  local saved = Shell.status
  Shell.status = function(...)
    local st = saved(...)
    Fs.write_file(hooks.zsh, "echo RACED\n")
    return st
  end
  local ok, err = pcall(Shell.sync_loaders)
  Shell.status = saved
  assert_true(ok, err)
  for _, line in ipairs(loader_lines("zsh")) do
    assert_true(line:sub(1, 1) == "#", "raced hook is not sourced: " .. line)
  end
  assert_eq(#loader_lines("bash"), 3, "the bash hook, unchanged, is still sourced")
end)

test("shell loader labels can't break out of their comment line", function()
  local rel = "shell/zsh/x\necho INJECTED\n#.zsh"
  local base, dir = shell_fixture("shell_label", rel)
  clutch.setup({ { dir = dir, name = "shplug", shell = true } }, options(base))
  local st = clutch.shell.sync_loaders()
  -- Either the path is refused outright, or the loader encodes the label onto one line.
  for _, sh in ipairs({ "zsh", "bash", "fish" }) do
    for _, line in ipairs(loader_lines(sh)) do
      assert_true(line:sub(1, 1) == "#" or line:sub(1, 3) == "if ", sh .. " loader line: " .. Util.inspect(line))
      assert_true(not line:find("^echo INJECTED"), line)
    end
  end
  assert_true(st ~= nil)
  -- Labels are percent-encoded onto one line whatever reaches them.
  assert_eq(clutch.shell.label("shell/zsh/a b\n$(x);`y`.zsh"), "shell/zsh/a b%0A%24(x)%3B%60y%60.zsh")
end)

-- Operation lock ownership ----------------------------------------------------------------

local function lock_opts(name)
  local base = Util.join(tmp_root, name)
  local o = options(base)
  clutch.setup({}, o)
  Fs.mkdir_p(o.root)
  return o, Oplock.path()
end

local function age_dir(path)
  local res = Process.exec({ "/usr/bin/touch", "-t", "202001010000", path }, { timeout = 5 })
  assert_true(res and res.ok, Util.inspect(res))
end

test("oplock: a lock with no `started` expires by its age", function()
  local _, lock = lock_opts("lock_nostart")
  Fs.mkdir(lock)
  local ok = Oplock.acquire()
  assert_true(not ok, "a fresh lock without `started` is live (its owner may be about to write it)")
  assert_true(Oplock.held(), "held() agrees")
  age_dir(lock)
  assert_true(not Oplock.held(), "an old lock without `started` is stale")
  local ok2, err2 = Oplock.acquire()
  assert_true(ok2, err2)
  Oplock.release()
  assert_true(not Fs.exists(lock), "released")
end)

test("oplock: release only removes our own lock", function()
  local _, lock = lock_opts("lock_owner")
  assert_true(Oplock.acquire())
  -- Someone took the lock over (we were presumed dead) and holds it now.
  Fs.rm_rf(lock)
  Fs.mkdir(lock)
  Fs.write_file(Util.join(lock, "started"), tostring(os.time()) .. " someone-else\n")
  Oplock.release()
  assert_true(Fs.is_dir(lock), "release must not remove another process's lock")
  Fs.rm_rf(lock)
end)

test("oplock: two stale-lock contenders can't remove a fresh replacement", function()
  local _, lock = lock_opts("lock_race")
  Fs.mkdir(lock)
  local stale = tostring(os.time() - 100000) .. "\n"
  Fs.write_file(Util.join(lock, "started"), stale)
  -- Another contender wins the takeover right after we read the stale lock.
  local saved = Fs.read_file
  local swapped = false
  Fs.read_file = function(path)
    local content, err = saved(path)
    if not swapped and path == Util.join(lock, "started") and content == stale then
      swapped = true
      Fs.rm_rf(lock)
      Fs.mkdir(lock)
      Fs.write_file(Util.join(lock, "started"), tostring(os.time()) .. " winner\n")
    end
    return content, err
  end
  local ok_call, ok, err = pcall(Oplock.acquire)
  Fs.read_file = saved
  assert_true(ok_call, ok)
  assert_true(swapped, "the race was staged")
  if ok then
    Oplock.release()
    error("acquired the lock while another process held it")
  end
  assert_true(err and err:find("Another clutch.rex operation", 1, true), tostring(err))
  assert_true(Fs.is_dir(lock), "the winner's lock is still there")
  assert_true((saved(Util.join(lock, "started")) or ""):find("winner", 1, true), "and it is the winner's")
  for _, e in ipairs(Fs.list_dir(Util.dirname(lock))) do
    assert_true(e.name == ".lock", "nothing left aside: " .. e.name)
  end
  Fs.rm_rf(lock)
end)

Fs.rm_rf(tmp_root)

io.stderr:write(string.format("\nResults: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  error("clutch.rex trust test suite failed (" .. tostring(failed) .. " failure(s))", 0)
end
