-- End-to-end test of the README's first-run bootstrap snippet.
--
--   luajit tests/bootstrap_spec.lua
--   lua5.4 tests/bootstrap_spec.lua
--
-- It runs only under a standalone interpreter, as CI runs it, and refuses to run inside Rex: the
-- config loads it starts are the ones under Rex's 5-second limit, not this orchestration (fixture
-- repos, clones, waiting for the background reload), so it isn't itself a config load or a
-- `rex do` script, and `tests/run.sh` leaves it out.
--
-- The test extracts the bootstrap Lua block (the first ```lua block that clones
-- clutch.rex from GitHub) from README.md verbatim, rewrites only its clone
-- URL to a file:// fixture repo built from this working tree, and runs it as a real
-- ~/.config/rex/init.lua under a fresh temp HOME and XDG_* dirs, with an empty environment
-- (`env -i`) and hermetic git config. A small fixture plugin is declared in plugins/*.lua.
--
-- The first start only launches the snippet's background clone (`rex.exec.start` with
-- `detach = true`) and skips setup. A stand-in `rex` first on PATH records the
-- `rex config reload` the clone runs when it finishes; the test waits for that, then starts the
-- config again, installs the plugin as the quick start says, and finally re-runs it offline.
--
-- It runs the config in up to two ways ("modes"):
--   rex   `rex config check <init.lua>`, when a `rex` binary is found.
--   shim  `<lua> tests/bootstrap/rex_shim.lua <init.lua>`, a plain Lua interpreter with a
--         minimal `rex.exec` global, when a standalone Lua interpreter is found.
-- A mode that can't run prints SKIP. If neither can run, the whole test prints SKIP.
--
-- Environment knobs:
--   CLUTCH_BOOTSTRAP_MODES=rex,shim   modes to try (default: both)
--   CLUTCH_BOOTSTRAP_REQUIRE_REX=1    fail instead of skipping when `rex` isn't found
--   CLUTCH_BOOTSTRAP_NETWORK=1        also run the README snippet unmodified against GitHub,
--                                     installing kevinswiber/session-names.rex (network smoke)
--   CLUTCH_TEST_REX / CLUTCH_TEST_LUA override the rex binary / Lua interpreter used.

if type(rex) == "table" then
  error(
    "tests/bootstrap_spec.lua runs under a standalone Lua interpreter, not inside Rex: luajit tests/bootstrap_spec.lua",
    0
  )
end

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local TestGit = require("helpers.git")

-- Child processes run in other directories, so make root_dir absolute.
if root_dir:sub(1, 1) ~= "/" then
  local res = Process.exec({ "pwd" }, { timeout = 5 })
  assert(res and res.ok, "pwd failed")
  root_dir = Util.trim(res.stdout) .. "/" .. root_dir:gsub("^%./?", "")
  root_dir = root_dir:gsub("/$", "")
end

local README_URL = "https://github.com/kevinswiber/clutch.rex.git"
local PLUGIN_NAME = "hello-fixture.rex"

local passed, failed, skipped = 0, 0, 0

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

local function skip(name, why)
  skipped = skipped + 1
  io.stderr:write("  SKIP  " .. name .. ": " .. why .. "\n")
end

local function note(msg)
  io.stderr:write("  NOTE  " .. msg .. "\n")
end

local function getenv(name)
  local v = os.getenv(name)
  if v == nil or v == "" then
    return nil
  end
  return v
end

math.randomseed(os.time() + math.floor((os.clock() * 1000000) % 1000000))
local tmp_root = (getenv("TMPDIR") or "/tmp"):gsub("/+$", "")
  .. "/clutch_rex_bootstrap_test_"
  .. tostring(os.time())
  .. "_"
  .. tostring(math.random(10000, 99999))
Fs.mkdir_p(tmp_root)
TestGit.setup(tmp_root)

local function sh(argv, opts)
  local res, err = Process.exec(argv, opts or { timeout = 60 })
  if not (res and res.ok) then
    error(table.concat(argv, " ") .. " failed: " .. tostring(err or (res and (res.stderr .. res.stdout))), 2)
  end
  return Util.trim(res.stdout)
end

local function which(name)
  if name:find("/", 1, true) then
    return Fs.is_file(name) and name or nil
  end
  local res = Process.exec({ "/bin/sh", "-c", 'command -v "$0"', name }, { timeout = 5 })
  if res and res.ok then
    local p = Util.trim(res.stdout)
    if p ~= "" then
      return p
    end
  end
  return nil
end

---------------------------------------------------------------------------
-- README extraction
---------------------------------------------------------------------------

--- Return, verbatim, the README's first ```lua block that clones README_URL.
--- Found by content rather than by heading, so README restructuring doesn't break it.
local function readme_bootstrap_snippet()
  local readme = Fs.read_file(Util.join(root_dir, "README.md"))
  assert_true(readme, "README.md not found at " .. root_dir)
  local code
  for block in readme:gmatch("```lua\n(.-\n)```") do
    if block:find(README_URL, 1, true) then
      code = block
      break
    end
  end
  assert_true(code, "README drift: no ```lua block clones " .. README_URL)
  local count, pos = 0, 1
  while true do
    local i, j = code:find(README_URL, pos, true)
    if not i then
      break
    end
    count, pos = count + 1, j + 1
  end
  assert_eq(count, 1, "README drift: bootstrap block should clone " .. README_URL .. " exactly once")
  assert_true(
    code:find("git", 1, true) and code:find('require("clutch").setup', 1, true),
    'README drift: bootstrap block no longer clones with git and calls require("clutch").setup'
  )
  return code
end

local function replace_plain(s, old, new)
  local i, j = s:find(old, 1, true)
  assert_true(i, "replace_plain: not found: " .. old)
  return s:sub(1, i - 1) .. new .. s:sub(j + 1)
end

---------------------------------------------------------------------------
-- Fixtures
---------------------------------------------------------------------------

--- Commit a copy of this working tree's clutch.rex sources into a fresh repo.
--- Uses the files on disk, so uncommitted changes in the worktree are what get tested.
local function make_clutch_fixture(dir)
  Fs.mkdir_p(dir)
  sh({ "cp", "-R", Util.join(root_dir, "lua"), Util.join(dir, "lua") })
  sh({ "cp", "-R", Util.join(root_dir, "bin"), Util.join(dir, "bin") })
  for _, f in ipairs({ "README.md", "LICENSE" }) do
    if Fs.is_file(Util.join(root_dir, f)) then
      sh({ "cp", Util.join(root_dir, f), Util.join(dir, f) })
    end
  end
  TestGit.run(dir, { "init", "-q" })
  -- Let the README's `--filter=blob:none` take effect over file://.
  TestGit.run(dir, { "config", "uploadpack.allowFilter", "true" })
  TestGit.run(dir, { "add", "-A" })
  TestGit.run(dir, { "commit", "-q", "-m", "clutch.rex fixture" })
  return TestGit.run(dir, { "rev-parse", "HEAD" })
end

local function make_plugin_fixture(dir)
  Fs.mkdir_p(Util.join(dir, "lua", "hello_fixture"))
  Fs.write_file(
    Util.join(dir, "lua", "hello_fixture", "init.lua"),
    table.concat({
      "local M = {}",
      "function M.setup(opts)",
      "  _G.__hello_fixture = { greeting = opts and opts.greeting, calls = ((_G.__hello_fixture or {}).calls or 0) + 1 }",
      "end",
      "return M",
      "",
    }, "\n")
  )
  TestGit.run(dir, { "init", "-q" })
  TestGit.run(dir, { "add", "-A" })
  TestGit.run(dir, { "commit", "-q", "-m", "hello fixture" })
  return TestGit.run(dir, { "rev-parse", "HEAD" })
end

-- Appended after the README snippet. Not part of the README: it only observes what the
-- snippet did and writes a report.
local HARNESS_TAIL = [[

-- ---- appended by tests/bootstrap_spec.lua (not part of the README snippet) ----
if not package.loaded["clutch"] then
  -- First start: the snippet only started the background clone.
  local f = assert(io.open(assert(os.getenv("CLUTCH_E2E_REPORT")), "w"))
  f:write("bootstrapped=false\n")
  f:close()
else
  local Config = require("clutch.core.config")
  local name = assert(os.getenv("CLUTCH_E2E_PLUGIN"))
  local lines = {}
  local function put(k, v)
    lines[#lines + 1] = k .. "=" .. tostring(v):gsub("\n", " ")
  end
  put("bootstrapped", true)
  local function state()
    local p = Config.plugins[name]
    return p and p._ or {}
  end
  put("clutch_me", Config.me)
  put("readme_installed", state().installed == true)
  put("readme_loaded", state().loaded ~= nil)
  -- The README snippet doesn't install at config load; do what the quick start says next
  -- (`rex do clutch_sync reload=true`): install, then run setup again.
  if not state().installed then
    local clutch = require("clutch")
    local res = clutch.install()
    put("install_installed", #(res.installed or {}))
    for _, f in ipairs(res.failed or {}) do
      put("install_failed", tostring(f.name) .. ": " .. tostring(f.error))
    end
    clutch.setup({ { import = "plugins" } })
  end
  put("installed", state().installed == true)
  put("loaded", state().loaded ~= nil)
  put("load_error", state().error or "")
  put("greeting", (_G.__hello_fixture or {}).greeting or "")
  local f = assert(io.open(assert(os.getenv("CLUTCH_E2E_REPORT")), "w"))
  f:write(table.concat(lines, "\n"), "\n")
  f:close()
end
]]

local function read_report(path)
  local report = {}
  local content = Fs.read_file(path)
  assert_true(content, "config did not write its report: " .. path)
  for line in content:gmatch("[^\n]+") do
    local k, v = line:match("^([%w_]+)=(.*)$")
    if k then
      if report[k] then
        report[k] = report[k] .. "; " .. v
      else
        report[k] = v
      end
    end
  end
  return report
end

---------------------------------------------------------------------------
-- Sandbox & runners
---------------------------------------------------------------------------

local function make_sandbox(dir)
  local sb = {
    dir = dir,
    home = Util.join(dir, "home"),
    config = Util.join(dir, "xdg", "config"),
    data = Util.join(dir, "xdg", "data"),
    state = Util.join(dir, "xdg", "state"),
    cache = Util.join(dir, "xdg", "cache"),
    tmp = Util.join(dir, "tmp"),
  }
  for _, k in ipairs({ "home", "config", "data", "state", "cache", "tmp" }) do
    Fs.mkdir_p(sb[k])
  end
  sb.rex_dir = Util.join(sb.config, "rex")
  sb.init = Util.join(sb.rex_dir, "init.lua")
  sb.report = Util.join(dir, "report.txt")
  sb.clutchpath = Util.join(sb.data, "rex", "clutch", "clutch.rex")
  sb.plugin_root = Util.join(sb.data, "rex", "clutch")
  Fs.mkdir_p(Util.join(sb.rex_dir, "plugins"))
  -- A stand-in `rex` first on PATH records the `rex config reload` the bootstrap runs after
  -- its background clone, instead of reaching a real server.
  sb.bin = Util.join(dir, "bin")
  sb.reload_marker = Util.join(dir, "reload-called")
  Fs.mkdir_p(sb.bin)
  Fs.write_file(Util.join(sb.bin, "rex"), '#!/bin/sh\nprintf "%s\\n" "$*" >"' .. sb.reload_marker .. '"\n')
  sh({ "chmod", "+x", Util.join(sb.bin, "rex") })
  return sb
end

--- Wait for the bootstrap's background clone to finish and call `rex config reload`.
local function wait_for_reload(sb)
  for _ = 1, 600 do
    if Fs.fast_file_exists(sb.reload_marker) then
      return Util.trim(Fs.read_file(sb.reload_marker) or "")
    end
    Process.exec({ "sleep", "0.05" }, { timeout = 5 })
  end
  error("bootstrap never ran `rex config reload` (clone failed or never started?)", 2)
end

--- argv prefix that runs a command with only the sandbox's environment.
local function sandbox_env(sb, plugin_name, extra)
  local env = {
    "PATH=" .. sb.bin .. ":" .. (os.getenv("PATH") or "/usr/bin:/bin"),
    "HOME=" .. sb.home,
    "USER=" .. (os.getenv("USER") or "clutch"),
    "TMPDIR=" .. sb.tmp,
    "LANG=C",
    "XDG_CONFIG_HOME=" .. sb.config,
    "XDG_DATA_HOME=" .. sb.data,
    "XDG_STATE_HOME=" .. sb.state,
    "XDG_CACHE_HOME=" .. sb.cache,
    "GIT_CONFIG_NOSYSTEM=1",
    "GIT_CONFIG_GLOBAL=/dev/null",
    "GIT_TERMINAL_PROMPT=0",
    "CLUTCH_E2E_REPORT=" .. sb.report,
    "CLUTCH_E2E_PLUGIN=" .. plugin_name,
  }
  for _, kv in ipairs(extra or {}) do
    env[#env + 1] = kv
  end
  local argv = { "/usr/bin/env", "-i" }
  for _, kv in ipairs(env) do
    argv[#argv + 1] = kv
  end
  return argv
end

local function run_config(mode, sb, plugin_name, extra_env)
  local argv = sandbox_env(sb, plugin_name, extra_env)
  if mode.name == "rex" then
    for _, a in ipairs({ mode.bin, "config", "check", sb.init }) do
      argv[#argv + 1] = a
    end
  else
    for _, a in ipairs({ mode.bin, Util.join(root_dir, "tests", "bootstrap", "rex_shim.lua"), sb.init }) do
      argv[#argv + 1] = a
    end
  end
  os.remove(sb.report)
  local res, err = Process.exec(argv, { cwd = sb.dir, timeout = 600 })
  assert_true(res, "failed to run config: " .. tostring(err))
  local output = (res.stdout or "") .. (res.stderr or "")
  assert_true(res.ok, mode.name .. " run of init.lua failed (exit " .. tostring(res.code) .. "):\n" .. output)
  return read_report(sb.report), output
end

local function git_in(dir, args)
  return TestGit.run(dir, args)
end

---------------------------------------------------------------------------
-- Scenarios
---------------------------------------------------------------------------

local function scenario_local(mode)
  local base = Util.join(tmp_root, mode.name)
  local fixtures = Util.join(base, "fixtures")
  local sb = make_sandbox(Util.join(base, "sandbox"))

  local clutch_src = Util.join(fixtures, "clutch.rex")
  local plugin_src = Util.join(fixtures, PLUGIN_NAME)
  local clutch_sha = make_clutch_fixture(clutch_src)
  local plugin_sha = make_plugin_fixture(plugin_src)
  local clutch_url = "file://" .. clutch_src

  local snippet = replace_plain(readme_bootstrap_snippet(), README_URL, clutch_url)
  Fs.write_file(sb.init, snippet .. HARNESS_TAIL)
  Fs.write_file(
    Util.join(sb.rex_dir, "plugins", "fixture.lua"),
    string.format(
      'return {\n  { url = %q, name = %q, main = "hello_fixture", opts = { greeting = "hi" } },\n}\n',
      "file://" .. plugin_src,
      PLUGIN_NAME
    )
  )

  -- First start: the snippet starts a background clone, skips setup, and returns at once.
  local r0 = run_config(mode, sb, PLUGIN_NAME)
  assert_eq(r0.bootstrapped, "false", "first start must not wait for the clone or run setup")
  assert_eq(wait_for_reload(sb), "--autostart=false config reload", "bootstrap reload command")

  -- Second start: clutch.rex is there; the harness installs the plugin as the quick start says.
  local r1 = run_config(mode, sb, PLUGIN_NAME)
  assert_eq(r1.bootstrapped, "true")

  assert_true(
    Fs.is_file(Util.join(sb.clutchpath, "lua", "clutch", "init.lua")),
    "clutch.rex not cloned to " .. sb.clutchpath
  )
  assert_eq(git_in(sb.clutchpath, { "rev-parse", "HEAD" }), clutch_sha, "cloned clutch.rex HEAD")
  assert_eq(git_in(sb.clutchpath, { "remote", "get-url", "origin" }), clutch_url, "cloned clutch.rex origin")
  assert_eq(
    git_in(sb.clutchpath, { "config", "--get", "remote.origin.partialclonefilter" }),
    "blob:none",
    "README clone should be a blob:none partial clone"
  )
  assert_eq(Util.norm(r1.clutch_me), Util.norm(sb.clutchpath), "clutch must be loaded from the cloned copy")

  assert_eq(r1.readme_installed, "false", "config load must not install plugins")
  assert_eq(r1.install_failed, nil, "install failures")
  assert_eq(r1.installed, "true", "fixture plugin installed")
  assert_eq(r1.loaded, "true", "fixture plugin loaded (load_error=" .. tostring(r1.load_error) .. ")")
  assert_eq(r1.greeting, "hi", "fixture plugin setup(opts) received spec opts")
  local plugin_dir = Util.join(sb.plugin_root, PLUGIN_NAME)
  assert_eq(git_in(plugin_dir, { "rev-parse", "HEAD" }), plugin_sha, "installed plugin HEAD")

  -- Sentinels inside both .git dirs prove the second run reuses them instead of re-cloning.
  Fs.write_file(Util.join(sb.clutchpath, ".git", "clutch-e2e-sentinel"), "1\n")
  Fs.write_file(Util.join(plugin_dir, ".git", "clutch-e2e-sentinel"), "1\n")

  -- Second run, offline: remotes gone and every git transport disabled.
  sh({ "mv", fixtures, fixtures .. ".gone" })
  local r2 = run_config(mode, sb, PLUGIN_NAME, { "GIT_ALLOW_PROTOCOL=clutch-e2e-none" })
  assert_eq(r2.readme_installed, "true", "offline run: plugin already installed before harness")
  assert_eq(r2.readme_loaded, "true", "offline run: README setup loads the plugin")
  assert_eq(r2.install_installed, nil, "offline run must not install anything")
  assert_eq(r2.greeting, "hi")
  assert_eq(Util.norm(r2.clutch_me), Util.norm(sb.clutchpath))
  assert_true(Fs.is_file(Util.join(sb.clutchpath, ".git", "clutch-e2e-sentinel")), "clutch.rex was re-cloned")
  assert_true(Fs.is_file(Util.join(plugin_dir, ".git", "clutch-e2e-sentinel")), "plugin was re-cloned")
  assert_eq(git_in(sb.clutchpath, { "rev-parse", "HEAD" }), clutch_sha)
  assert_eq(git_in(plugin_dir, { "rev-parse", "HEAD" }), plugin_sha)
end

-- Network smoke: the README snippet exactly as published (cloning clutch.rex from GitHub)
-- plus a real plugin from GitHub. Tests the published default branch, not this checkout.
local function scenario_network(mode)
  local name = "session-names.rex"
  local sb = make_sandbox(Util.join(tmp_root, mode.name .. "-network", "sandbox"))
  Fs.write_file(sb.init, readme_bootstrap_snippet() .. HARNESS_TAIL)
  Fs.write_file(
    Util.join(sb.rex_dir, "plugins", "session_names.lua"),
    'return {\n  { "kevinswiber/session-names.rex", opts = {} },\n}\n'
  )
  run_config(mode, sb, name)
  wait_for_reload(sb)
  local r = run_config(mode, sb, name)
  assert_true(Fs.is_file(Util.join(sb.clutchpath, "lua", "clutch", "init.lua")), "clutch.rex not cloned from GitHub")
  assert_eq(git_in(sb.clutchpath, { "remote", "get-url", "origin" }), README_URL)
  assert_eq(r.install_failed, nil, "install failures")
  assert_eq(r.installed, "true", name .. " installed")
  local plugin_dir = Util.join(sb.plugin_root, name)
  assert_eq(
    git_in(plugin_dir, { "remote", "get-url", "origin" }),
    "https://github.com/kevinswiber/session-names.rex.git"
  )
  -- Under the shim the plugin's setup() can fail on Rex APIs the shim doesn't provide.
  note(
    mode.name
      .. ": "
      .. name
      .. " loaded="
      .. tostring(r.loaded)
      .. " load_error="
      .. tostring(r.load_error):sub(1, 160)
  )
end

---------------------------------------------------------------------------
-- Main
---------------------------------------------------------------------------

io.stderr:write("Running clutch.rex bootstrap E2E tests in " .. _VERSION .. "...\n")

local wanted = {}
for m in (getenv("CLUTCH_BOOTSTRAP_MODES") or "rex,shim"):gmatch("[%w_]+") do
  wanted[m] = true
end

local modes = {}
if wanted.rex then
  local bin = getenv("CLUTCH_TEST_REX") or which("rex")
  if bin then
    modes[#modes + 1] = { name = "rex", bin = bin }
  elseif getenv("CLUTCH_BOOTSTRAP_REQUIRE_REX") == "1" then
    test("bootstrap [rex]", function()
      error("CLUTCH_BOOTSTRAP_REQUIRE_REX=1 but no `rex` binary was found on PATH")
    end)
  else
    skip("bootstrap [rex]", "no `rex` binary on PATH (set CLUTCH_TEST_REX to use one)")
  end
end
if wanted.shim then
  local candidates = {}
  if getenv("CLUTCH_TEST_LUA") then
    candidates[#candidates + 1] = getenv("CLUTCH_TEST_LUA")
  end
  -- Under a standalone interpreter, arg[-1] is the interpreter itself: prefer it.
  if type(arg) == "table" and type(arg[-1]) == "string" then
    candidates[#candidates + 1] = arg[-1]
  end
  for _, c in ipairs({ "luajit", "lua5.4", "lua5.1", "lua" }) do
    candidates[#candidates + 1] = c
  end
  local bin
  for _, c in ipairs(candidates) do
    bin = which(c)
    if bin then
      break
    end
  end
  if bin then
    modes[#modes + 1] = { name = "shim", bin = bin }
  else
    skip("bootstrap [shim]", "no standalone Lua interpreter (luajit, lua5.4, lua5.1, lua) on PATH")
  end
end

test("README bootstrap block is present and clones " .. README_URL, function()
  readme_bootstrap_snippet()
end)

for _, mode in ipairs(modes) do
  test("bootstrap [" .. mode.name .. " " .. mode.bin .. "]: clone, install, load, offline re-run", function()
    scenario_local(mode)
  end)
  if getenv("CLUTCH_BOOTSTRAP_NETWORK") == "1" then
    test("bootstrap network smoke [" .. mode.name .. "]: GitHub clone + kevinswiber/session-names.rex", function()
      scenario_network(mode)
    end)
  end
end

if #modes == 0 then
  io.stderr:write("SKIP: bootstrap E2E did not run: no requested mode (rex, shim) is available\n")
end

if failed == 0 then
  Fs.rm_rf(tmp_root)
else
  io.stderr:write("Kept fixtures for inspection: " .. tmp_root .. "\n")
end

io.stderr:write(string.format("\nResults: %d passed, %d failed, %d skipped\n", passed, failed, skipped))
if failed > 0 then
  error("clutch.rex bootstrap E2E suite failed (" .. tostring(failed) .. " failure(s))", 0)
end
