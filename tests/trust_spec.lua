-- Trust boundaries: plugin metadata provenance, shell hook loaders that run only approved
-- bytes. (The operation lock is in tests/oplock_spec.lua; strict_lockfile is in
-- tests/strict_load_spec.lua and tests/strict_read_spec.lua.)
--
--   tests/run.sh rex tests/trust_spec.lua
--   luajit tests/trust_spec.lua
--   lua5.4 tests/trust_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Process = require("clutch.core.process")
local SpecMod = require("clutch.core.spec")
local Util = require("clutch.core.util")
local TestGit = require("helpers.git")
local clutch = require("clutch")

local passed, failed = 0, 0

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

  local spec = assert(Config.spec)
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
      assert(res and res.ok, sh .. ": " .. Util.inspect(res))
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

Fs.rm_rf(tmp_root)

io.stderr:write(string.format("\nResults: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  error("clutch.rex trust test suite failed (" .. tostring(failed) .. " failure(s))", 0)
end
