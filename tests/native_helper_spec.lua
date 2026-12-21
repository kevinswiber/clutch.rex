-- A real native helper (docs/native-helper.md) under the library: every operation it has gives
-- what Lua gives without it, the operation lock excludes the system's own helpers in both
-- directions, and nothing the library does with it starts another process.
--
-- Needs Rex and a helper: set CLUTCH_TEST_NATIVE to the program's path, e.g. one built with
-- `go build ./cmd/clutch-native` in native.rex. Skipped otherwise.
--
--   CLUTCH_TEST_NATIVE=/path/to/clutch-native tests/run.sh rex tests/native_helper_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("\\", "/")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Job = require("clutch.manage.job")
local Native = require("clutch.core.native")
local Oplock = require("clutch.manage.oplock")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Sha256 = require("clutch.core.sha256")
local Shell = require("clutch.manage.shell")
local Util = require("clutch.core.util")

io.stderr:write("Running clutch.rex native helper tests in " .. _VERSION .. "...\n")

local helper = os.getenv("CLUTCH_TEST_NATIVE")
if not helper or helper == "" then
  io.stderr:write("  SKIP  native helper: CLUTCH_TEST_NATIVE names none\n")
  return
end
if type(rex) ~= "table" then
  io.stderr:write("  SKIP  native helper: runs only under Rex\n")
  return
end

local T = require("helpers.build").new("native_helper")
-- The helper is used only where a test says so, also when the whole suite runs with one.
require("helpers.native").off()
-- `rex.fs` would answer before the helper and before the system's tools.
Fs._rex_fs = false
local Host = require("helpers.host")
local assert_eq, assert_true = T.assert_eq, T.assert_true

local function with_native(fn)
  Native.setup(helper)
  local ok, err = pcall(fn)
  Native.setup()
  if not ok then
    error(err, 0)
  end
end

--- A link the test needs, made by the system's own tool whatever `both` forbids just now.
local function link(target, path)
  local saved = Process._backend
  Process._backend = nil
  Host.dir_link(target, path)
  Process._backend = saved
end

--- What `fn` gives with the helper and without it, having run nothing else with it.
local function both(fn)
  local with
  with_native(function()
    local saved = Process._backend
    Process._backend = {
      exec = function(argv)
        error("started a process: " .. table.concat(argv, " "), 0)
      end,
    }
    local ok, res = pcall(fn)
    Process._backend = saved
    assert_true(ok, res)
    with = res
    local status = Native.status()
    assert_true(status and not status.problem, Util.inspect(status))
  end)
  return with, fn()
end

local function same(fn, msg)
  local with, without = both(fn)
  assert_eq(Util.inspect(with, 8), Util.inspect(without, 8), msg)
  return with
end

T.test("it speaks the protocol and has every operation this library asks for", function()
  with_native(function()
    for _, op in ipairs({
      "fs.stat",
      "fs.list",
      "fs.mkdir",
      "fs.mkdirs",
      "fs.rmdir",
      "fs.remove",
      "fs.rename",
      "fs.link",
      "hash.sha256",
      "proc.which",
      "proc.parent",
      "proc.alive",
      "lock.held",
      "lock",
      "run",
      "exec",
    }) do
      assert_true(Native.has(op), op .. " is missing")
    end
    assert_eq(Native.call("fs.nonsense"), nil)
  end)
end)

T.test("paths and listings are what Lua says", function()
  local dir = Util.join(T.tmp, "listed")
  assert_true(Fs.mkdir_p(Util.join(dir, "sub dir")))
  assert_true(Fs.write_file(Util.join(dir, "ü & (1).lua"), "x"))
  assert_true(Fs.write_file(Util.join(dir, ".hidden"), ""))
  link(Util.join(dir, "sub dir"), Util.join(dir, "to-dir"))
  link(Util.join(dir, "nothing"), Util.join(dir, "dangling"))
  local entries = same(function()
    return Fs.list_dir(dir)
  end)
  assert_eq(#entries, 5, Util.inspect(entries, 4))
  same(function()
    return Fs.list_files(dir, "*.lua")
  end)
  for _, name in ipairs({ "sub dir", "ü & (1).lua", ".hidden", "to-dir", "dangling", "missing", ".hidden/below" }) do
    same(function()
      local path = Util.join(dir, name)
      return { Fs.exists(path), Fs.is_dir(path), Fs.is_file(path), Fs.is_symlink(path) }
    end, name)
  end
  same(function()
    return { Fs.list_dir(Util.join(dir, "missing")), Fs.list_dir(Util.join(dir, ".hidden")) }
  end)
  -- A link given as the directory itself: `find` doesn't go through it, `dir` does.
  assert_true(Fs.write_file(Util.join(dir, "sub dir", "inside.lua"), ""))
  local through = same(function()
    return { #Fs.list_dir(Util.join(dir, "to-dir")), #Fs.list_files(Util.join(dir, "to-dir") .. "/", "*.lua") }
  end)
  assert_eq(through[1], Platform.windows and 1 or 0)
end)

T.test("directories are made, moved and removed", function()
  local n = 0
  same(function()
    n = n + 1
    local base = Util.join(T.tmp, "changes" .. n)
    local a, b, c = Util.join(base, "x", "a"), Util.join(base, "x", "b"), Util.join(base, "x", "c")
    local said = {}
    local function say(ok)
      said[#said + 1] = ok and "yes" or "no"
    end
    say(Fs.mkdir(a)) -- no parent
    say(Fs.mkdir_p(Util.dirname(a)))
    say(Fs.mkdir_p(Util.dirname(a)))
    say(Fs.mkdir(a))
    say(Fs.mkdir(a))
    say(Fs.write_file(Util.join(a, "file"), "1"))
    say(Fs.mkdir_p(Util.join(a, "file", "below")))
    say(Fs.rmdir(a)) -- not empty
    say(Fs.mkdir(b))
    say(Fs.rename_noreplace(a, b)) -- taken, though empty
    say(Fs.is_file(Util.join(a, "file")))
    say(Fs.rename_noreplace(a, c))
    say(Fs.is_dir(a))
    say(Fs.is_file(Util.join(c, "file")))
    say(Fs.rename_noreplace(a, Util.join(base, "x", "d"))) -- nothing to move
    say(Fs.hardlink(Util.join(c, "file"), Util.join(c, "second")))
    say(Fs.hardlink(Util.join(c, "file"), Util.join(c, "second")))
    say(Fs.hardlink(Util.join(c, "file"), b)) -- a directory has the name
    say(Fs.rmdir(b)) -- and nothing was put in it
    say(Fs.rmdir(b))
    say(Fs.rmdir(Util.join(c, "file")))
    link(c, b)
    say(Fs.rmdir(b)) -- a link isn't an empty directory
    say(Fs.rm_rf(b))
    say(Fs.is_file(Util.join(c, "file"))) -- what the link led to is still there
    say(Fs.rm_rf(Util.join(base, "x")))
    say(Fs.rm_rf(Util.join(base, "x")))
    say(Fs.exists(Util.join(base, "x")))
    return said
  end)
end)

T.test("a digest is of the file's bytes", function()
  for i, bytes in ipairs({ "", "abc", "a\r\nb\0\255" }) do
    local path = Util.join(T.tmp, "digest" .. i)
    assert_true(Fs.write_file(path, bytes))
    local digest = same(function()
      return Shell.sha256(path)
    end)
    assert_eq(digest, Sha256.hex(bytes))
  end
end)

T.test("this process is found, and one that is gone is dead", function()
  with_native(function()
    local parent = assert(Native.call("proc.parent"))[1]
    assert_true(Job.alive(parent))
    local gone = assert(rex.exec.start({ helper, "version" }))
    gone:wait(5)
    assert_eq(Job.alive(gone.pid), false)
  end)
  local own = Util.join(T.tmp, "own-pid")
  Config.setup({ root = Util.join(own, "clutch"), state_dir = own, config_dir = own, native = helper })
  local id = assert(Job.reserve())
  local helper_pid, helper_why = Job.record_own_pid(id)
  assert_true(helper_pid ~= nil, "the helper recorded no pid: " .. tostring(helper_why))
  assert_eq(tonumber((Fs.read_file(Job.pid_path(id)))), helper_pid, "the pid file holds the helper's answer")
  Native.setup()
  assert(Fs.rm_rf(Job.pid_path(id)))
  assert_eq(Fs.read_file(Job.pid_path(id)), nil, "the helper's pid file is gone before the probe")
  -- Without a helper Windows starts Windows PowerShell for this. Say why when it has no answer,
  -- instead of comparing nil with the helper's pid.
  local probe_pid, probe_why = Job.record_own_pid(id)
  assert_true(probe_pid ~= nil, "the probe without a helper recorded no pid: " .. tostring(probe_why))
  assert_eq(tonumber((Fs.read_file(Job.pid_path(id)))), probe_pid, "the pid file holds the probe's answer")
  assert_eq(probe_pid, helper_pid, "the pid the probe without a helper finds")
end)

T.test("the operation lock excludes the system's helpers, both ways", function()
  local root = Util.join(T.tmp, "locked root")
  local function setup(native)
    Config.setup({ root = root, state_dir = T.tmp, config_dir = T.tmp, native = native })
  end
  --- Run `fn` while this process holds the lock through the helper `native` gives.
  local function held_by(native, fn)
    setup(native)
    Oplock.with_lock(function()
      assert_eq(assert(Oplock.helper()).name == "native", native ~= false)
      fn()
      return nil
    end, error)
  end
  for _, holder in ipairs({ false, helper }) do
    held_by(holder, function()
      -- Ask from outside the hold, as another process would: the helpers themselves.
      Native.setup(helper)
      assert_eq(assert(Native.call("lock.held", Oplock.path()))[1], "yes")
      local line, h = Process.hold({ helper, "lock", Oplock.path(), "other" }, 5)
      assert_eq(line, "busy")
      -- It may still be on its way out.
      if h then
        h.close()
      end
      Native.setup(holder)
      assert_true(Oplock.ensure(), "the holder still has it")
    end)
    Native.setup(helper)
    assert_eq(assert(Native.call("lock.held", Oplock.path()))[1], "no")
  end
  -- And a helper's hold refuses the system's.
  local line, h = Process.hold({ helper, "lock", Oplock.path(), "other" }, 5)
  assert_true(line and line:match("^ok %d+$"), tostring(line))
  setup(false)
  local held, _, who = Oplock.held()
  assert_true(held)
  assert_true(who and who:match("^other %d+$"), tostring(who))
  local refused = Oplock.with_lock(function()
    return nil
  end, function(err)
    return err
  end)
  assert_true(refused and refused:find("Another clutch.rex operation is running", 1, true), tostring(refused))
  assert(h).close()
  assert_eq(Oplock.held(), false)
  Native.setup()
end)

T.test("a helper that doesn't start leaves the lock to the system's, and its error is final", function()
  local root = Util.join(T.tmp, "fallback root")
  Config.setup({ root = root, state_dir = T.tmp, config_dir = T.tmp, native = helper })
  local hold = Process.hold
  for _, said in ipairs({ "nothing", "error not a regular file" }) do
    local tried = {}
    rawset(Process, "hold", function(argv, ...)
      tried[#tried + 1] = argv[1]
      if argv[1] == Native.status().path then
        return said ~= "nothing" and said or nil, nil, said == "nothing" and "it ended" or nil
      end
      return hold(argv, ...)
    end)
    local ok, err = pcall(Oplock.with_lock, function()
      return true
    end, error)
    rawset(Process, "hold", hold)
    if said == "nothing" then
      assert_true(ok, err)
      assert_eq(#tried, 2)
    else
      assert_eq(ok, false)
      assert_true(tostring(err):find(Oplock.path() .. ": not a regular file", 1, true), tostring(err))
      assert_eq(#tried, 1, "the others would open what it refused")
    end
  end
  Native.setup()
end)

if Platform.windows then
  T.test("a command behind exec gives what it gives without it", function()
    local git = assert(Process.find_git())
    local function ran(argv, opts)
      local res = assert(Process.exec(argv, opts))
      return { res.code, res.ok, res.stdout, res.stderr, res.timed_out }
    end
    local cases = {
      { { git, "--version" } },
      { { git, "no-such-command" } },
      { { git, "hash-object", "--stdin" }, { stdin = "some text\n" } },
      { { git, "-c", 'a.b=two words "quoted" \\', "config", "--get", "a.b" } },
      { { git, "rev-parse", "--show-toplevel" }, { cwd = T.tmp, env = { GIT_DIR = "x" } } },
    }
    for _, case in ipairs(cases) do
      local with
      with_native(function()
        with = ran(case[1], case[2])
      end)
      assert_eq(Util.inspect(with), Util.inspect(ran(case[1], case[2])), table.concat(case[1], " "))
    end
    with_native(function()
      local res = assert(Process.exec({ "ping", "-n", "20", "127.0.0.1" }, { timeout = 1 }))
      assert_true(res.timed_out and not res.ok, Util.inspect(res))
    end)
  end)

  T.test("a background run records its log, pid and exit without cmd", function()
    Config.setup({ root = Util.join(T.tmp, "run", "clutch"), state_dir = T.tmp, config_dir = T.tmp, native = helper })
    local started
    local start = Process.start
    rawset(Process, "start", function(argv, opts)
      started = argv
      return start(argv, opts)
    end)
    local res = Job.start("status", { config = Util.join(T.tmp, "no-such-config.lua") }, { at_load = true })
    rawset(Process, "start", start)
    assert_true(res.started, res.error)
    assert_eq(started[2], "run")
    local exit
    for _ = 1, 200 do
      exit = Fs.read_file(Job.exit_path(res.id))
      if exit and exit ~= "" then
        break
      end
      rex.sleep(0.1)
    end
    assert_true(exit and tonumber(exit), "an exit status")
    assert_true(tonumber((Fs.read_file(Job.pid_path(res.id)))))
    assert_true(#assert(Fs.read_file(Job.log_path(res.id))) > 0)
    Native.setup()
  end)
end

T.finish()
