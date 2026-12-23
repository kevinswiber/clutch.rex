-- Fs.mkdir creates a directory for exactly one caller, also where the system's own `mkdir`
-- doesn't promise that (the uutils one, Ubuntu 25.10 and later): which command it picks, what
-- that command does, and that of several processes racing for one name exactly one wins.
-- The same race for `rex.fs.mkdir`, on a Rex that has it, through `Fs.mkdir` in scripts of its own.
--
--   tests/run.sh rex tests/fs_mkdir_spec.lua
--   luajit tests/fs_mkdir_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("\\", "/")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Job = require("clutch.manage.job")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local Server = require("helpers.server")
local clutch = require("clutch")

io.stderr:write("Running clutch.rex exclusive mkdir tests in " .. _VERSION .. "...\n")

if Platform.windows then
  io.stderr:write("  SKIP  exclusive mkdir: tests/win_fs_spec.lua covers Windows\n")
  return
end

local T = require("helpers.build").new("fs_mkdir")
-- What is tested first is how the system's `mkdir` is used, which the native helper and Rex's own
-- `mkdir` replace.
require("helpers.native").off()
Fs._rex_fs = false

--- Run a command for real, whatever stands in for commands just now.
local function real_exec(argv, opts)
  local stub = Process._backend
  Process._backend = nil
  local res, err = Process.exec(argv, opts)
  Process._backend = stub
  return res, err
end

---@class MkdirWorld
---@field version table|false|fun(n: integer): table|false what `/bin/mkdir --version` answers, or what the nth asking does (false: it can't be run)
---@field gnu? string[] where GNU's mkdir is looked for (default: nowhere)
---@field perl? string|false perl's path (default: the real one; false: none)

--- Run `fn` on a system whose `/bin/mkdir --version` answers `world.version`. `fn` gets a
--- function that says how often the question was asked.
---@param world MkdirWorld
---@param fn fun(asked: fun(): integer)
local function on_system(world, fn)
  local saved = { backend = Process._backend, gnu = Fs.GNU_MKDIR, which = Process.which }
  local asked = 0
  Process._backend = {
    exec = function(argv, opts)
      if argv[1] == "/bin/mkdir" and argv[2] == "--version" then
        asked = asked + 1
        local version = world.version
        if type(version) == "function" then
          version = version(asked)
        end
        if version == false then
          return nil, "could not start /bin/mkdir"
        end
        return version, nil
      end
      return real_exec(argv, opts)
    end,
  }
  Fs.GNU_MKDIR = world.gnu or {}
  if world.perl ~= nil then
    local perl = world.perl
    Process.which = function(name, ...)
      if name == "perl" then
        return perl or nil
      end
      return saved.which(name, ...)
    end
  end
  Fs.forget_mkdir()
  local ok, err = pcall(fn, function()
    return asked
  end)
  Process._backend, Fs.GNU_MKDIR, Process.which = saved.backend, saved.gnu, saved.which
  Fs.forget_mkdir()
  if not ok then
    error(err, 0)
  end
end

-- What each `mkdir` answers to `--version`, as measured (Debian, Ubuntu 26.04, macOS, Alpine).
local GNU = { ok = true, code = 0, stdout = "mkdir (GNU coreutils) 9.7\nCopyright (C) 2026\n", stderr = "" }
local UUTILS = { ok = true, code = 0, stdout = "mkdir (uutils coreutils) 0.10.0\n", stderr = "" }
local BSD = {
  ok = false,
  code = 64,
  stdout = "",
  stderr = "/bin/mkdir: illegal option -- -\nusage: mkdir [-pv] [-m mode] directory_name ...\n",
}
local OTHER_BSD = {
  ok = false,
  code = 1,
  stdout = "",
  stderr = "mkdir: unknown option -- -\nusage: mkdir [-p] [-m mode] directory ...\n",
}
local BUSYBOX = {
  ok = false,
  code = 1,
  stdout = "",
  stderr = "/bin/mkdir: unrecognized option: version\n"
    .. "BusyBox v1.38.0 (2026-12-01 09:52:13 UTC) multi-call binary.\n\n"
    .. "Usage: mkdir [-m MODE] [-p] DIRECTORY...\n\nCreate DIRECTORY\n",
}

--- How many of six processes that run `command <path>` at the same moment succeed.
---@param command string[]
---@param path string
---@return integer
local function winners(command, path)
  local argv = { "/bin/sh", "-c", 'for n in 1 2 3 4 5 6; do ( "$@" 2>/dev/null && echo ok ) & done; wait', "sh" }
  for _, word in ipairs(command) do
    argv[#argv + 1] = word
  end
  argv[#argv + 1] = path
  local res = assert(real_exec(argv, { timeout = 30 }))
  local _, count = res.stdout:gsub("ok", "")
  return count
end

--- Fail unless exactly one of six racing processes creates each of `rounds` directories.
---@param command string[]
---@param label string
---@param rounds integer
local function assert_exclusive(command, label, rounds)
  local dir = Util.join(T.tmp, "race-" .. label)
  T.assert_true(Fs.mkdir_p(dir))
  for round = 1, rounds do
    local path = Util.join(dir, "r" .. round)
    T.assert_eq(winners(command, path), 1, label .. ": winners of round " .. round)
    T.assert_eq(Fs.is_dir(path), true)
  end
end

--- What `Fs.mkdir` promises, checked with whatever command it has picked.
---@param label string
local function assert_semantics(label)
  local dir = Util.join(T.tmp, "one-" .. label)
  T.assert_true(Fs.mkdir_p(dir))
  local path = Util.join(dir, "made")
  local ok, err = Fs.mkdir(path)
  T.assert_true(ok, err)
  T.assert_eq(Fs.is_dir(path), true)

  ok, err = Fs.mkdir(path)
  T.assert_eq(ok, false, "a directory has the name")
  T.assert_true(type(err) == "string" and err ~= "", "and it says why")

  Fs.write_file(Util.join(dir, "file"), "x")
  T.assert_eq((Fs.mkdir(Util.join(dir, "file"))), false, "a file has the name")
  T.assert_eq(Fs.read_file(Util.join(dir, "file")), "x")

  local link = Util.join(dir, "dangling")
  assert(real_exec({ "/bin/ln", "-s", Util.join(dir, "nowhere"), link }, { timeout = 5 }))
  T.assert_eq((Fs.mkdir(link)), false, "a symlink to nothing has the name")
  T.assert_eq(Fs.exists(Util.join(dir, "nowhere")), false, "and nothing was made through it")

  T.assert_eq((Fs.mkdir(Util.join(dir, "no", "parent"))), false, "no parent, and none is made")
  T.assert_eq(Fs.exists(Util.join(dir, "no")), false)
end

T.test("mkdir creates one directory, and only where nothing is", function()
  Fs.forget_mkdir()
  assert_semantics("system")
end)

T.test("of six processes creating one directory at once, exactly one succeeds", function()
  Fs.forget_mkdir()
  local command = assert(Fs.mkdir_command())
  io.stderr:write("        (this system: " .. command[1] .. ")\n")
  assert_exclusive(command, "system", 40)
end)

T.test("the system's mkdir is used wherever it isn't the uutils one", function()
  for label, version in pairs({ gnu = GNU, bsd = BSD, ["another bsd"] = OTHER_BSD, busybox = BUSYBOX }) do
    on_system({ version = version, gnu = { "/bin/sh" }, perl = "/usr/bin/perl" }, function(asked)
      local command = assert(Fs.mkdir_command())
      T.assert_eq(table.concat(command, " "), "/bin/mkdir", label)
      Fs.mkdir_command()
      Fs.mkdir(Util.join(T.tmp, "asked-" .. label))
      T.assert_eq(asked(), 1, label .. ": asked once")
    end)
  end
end)

T.test("a mkdir that didn't say what it is isn't trusted, and is asked again", function()
  local silent = {
    ["not started"] = false,
    ["out of time"] = { ok = false, code = -1, stdout = "", stderr = "", timed_out = true },
    ["ended without a word"] = { ok = false, code = 1, stdout = "", stderr = "\n" },
    -- Words, but not the ones a known mkdir answers with. Taking any answer without "uutils"
    -- in it for a safe mkdir would trust the uutils one whenever it failed to start properly.
    ["the loader's complaint"] = {
      ok = false,
      code = 127,
      stdout = "",
      stderr = "/bin/mkdir: error while loading shared libraries: libselinux.so.1: "
        .. "cannot open shared object file: No such file or directory\n",
    },
    ["a version with no name"] = { ok = true, code = 0, stdout = "mkdir 0.0.27\n", stderr = "" },
    ["GNU's words from a command that failed"] = { ok = false, code = 1, stdout = GNU.stdout, stderr = "" },
    ["a refusal that names no mkdir"] = {
      ok = false,
      code = 1,
      stdout = "",
      stderr = "error: unexpected argument '--version' found\n\nUsage: mkdir [OPTION]... DIRECTORY...\n",
    },
    ["a refusal with no usage line"] = { ok = false, code = 2, stdout = "", stderr = "mkdir: illegal option -- -\n" },
  }
  for label, version in pairs(silent) do
    on_system({ version = version, perl = "/opt/perl/bin/perl" }, function(asked)
      local command = assert(Fs.mkdir_command())
      T.assert_eq(command[1], "/opt/perl/bin/perl", label .. ": perl's, never /bin/mkdir")
      Fs.mkdir_command()
      T.assert_eq(asked(), 2, label .. ": asked again, since nothing is known yet")
    end)
    local gnu = Util.join(T.tmp, "gnumkdir for the unknown")
    Fs.write_file(gnu, "#!/bin/sh\n")
    on_system({ version = version, gnu = { gnu }, perl = false }, function()
      T.assert_eq(assert(Fs.mkdir_command())[1], gnu, label .. ": GNU's under its other name")
    end)
    on_system({ version = version, perl = false }, function(asked)
      local command, why = Fs.mkdir_command()
      T.assert_eq(command, nil, label)
      T.assert_eq(why, Fs.UNKNOWN_MKDIR, label)
      local path = Util.join(T.tmp, "never made " .. label)
      local ok, err = Fs.mkdir(path)
      T.assert_eq(ok, false, label)
      T.assert_eq(err, Fs.UNKNOWN_MKDIR, label)
      T.assert_eq(Fs.exists(path), false, label .. ": nothing was created")
      T.assert_eq(asked(), 2, label .. ": each call asked")
    end)
  end

  -- Once it answers, the answer is kept.
  on_system({
    version = function(n)
      if n == 1 then
        return false
      end
      return GNU
    end,
    perl = "/opt/perl/bin/perl",
  }, function(asked)
    T.assert_eq(assert(Fs.mkdir_command())[1], "/opt/perl/bin/perl", "no answer yet")
    T.assert_eq(table.concat(assert(Fs.mkdir_command()), " "), "/bin/mkdir", "it said it is GNU's")
    Fs.mkdir_command()
    T.assert_eq(asked(), 2, "and isn't asked again")
  end)
end)

T.test("where mkdir is the uutils one, GNU's is used, and perl's when GNU's isn't there", function()
  local gnu = Util.join(T.tmp, "gnumkdir")
  Fs.write_file(gnu, "#!/bin/sh\n")
  on_system({ version = UUTILS, gnu = { Util.join(T.tmp, "absent"), gnu }, perl = "/usr/bin/perl" }, function(asked)
    T.assert_eq(table.concat(assert(Fs.mkdir_command()), " "), gnu, "the first that exists")
    Fs.mkdir_command()
    T.assert_eq(asked(), 1, "asked once")
  end)
  on_system({ version = UUTILS, gnu = { Util.join(T.tmp, "absent") }, perl = "/opt/perl/bin/perl" }, function()
    local command = assert(Fs.mkdir_command())
    T.assert_eq(command[1], "/opt/perl/bin/perl")
    T.assert_eq(command[2], "-e")
    T.assert_true(command[3]:find("mkdir($ARGV[0])", 1, true), command[3])
    T.assert_eq(#command, 3)
  end)
end)

T.test("where mkdir is the uutils one and nothing else can do it, nothing is created", function()
  on_system({ version = UUTILS, perl = false }, function()
    local command, why = Fs.mkdir_command()
    T.assert_eq(command, nil)
    T.assert_eq(why, Fs.NO_MKDIR)
    T.assert_true(Fs.NO_MKDIR:find("gnumkdir", 1, true) and Fs.NO_MKDIR:find("perl", 1, true), "names what to install")

    local path = Util.join(T.tmp, "never made")
    local ok, err = Fs.mkdir(path)
    T.assert_eq(ok, false)
    T.assert_eq(err, Fs.NO_MKDIR)
    T.assert_eq(Fs.exists(path), false)

    -- What rests on it fails the same way, with the reason, and moves nothing.
    local src = Util.join(T.tmp, "staged")
    Fs.mkdir_p(src)
    ok, err = Fs.rename_noreplace(src, Util.join(T.tmp, "promoted"))
    T.assert_eq(ok, false)
    T.assert_true(err and err:find("uutils", 1, true), err)
    T.assert_eq(Fs.is_dir(src), true)
    T.assert_eq(Fs.exists(Util.join(T.tmp, "promoted")), false)
  end)
end)

T.test("what reserves a directory fails with the reason, and removes only a directory it made", function()
  local base = Util.join(T.tmp, "callers")
  clutch.setup({}, {
    root = Util.join(base, "data"),
    config_dir = Util.join(base, "config"),
    lockfile = Util.join(base, "config", "clutch-lock.json"),
    state_dir = Util.join(base, "state"),
    git = { filter = false },
    actions = { enabled = false },
    install = { missing = false },
  })
  -- As much of a checkout as a forced update reads before it reserves its private directory.
  local checkout = Util.join(base, "checkout")
  Fs.write_file(Util.join(checkout, ".git", "HEAD"), ("a"):rep(40) .. "\n")

  on_system({ version = UUTILS, perl = false }, function()
    local id, err = Job.reserve()
    T.assert_eq(id, nil, "no run is reserved")
    T.assert_true(err and err:find("uutils", 1, true), tostring(err))

    local ok, derr = Git.discard_changes(checkout)
    T.assert_eq(ok, false)
    T.assert_true(derr and derr:find("Can't discard local changes", 1, true), tostring(derr))
    T.assert_true(derr and derr:find("uutils", 1, true), tostring(derr))
  end)

  -- Another run's private directory has the name: `mkdir` refuses it, and it stays, with
  -- what is in it.
  local mkdir, theirs = Fs.mkdir, ""
  Fs.mkdir = function(path)
    theirs = Util.join(path, "theirs")
    assert(Fs.write_file(theirs, "theirs"))
    return false, "mkdir: " .. path .. ": File exists"
  end
  local called, ok, derr = pcall(Git.discard_changes, checkout)
  Fs.mkdir = mkdir
  T.assert_true(called, tostring(ok))
  T.assert_eq(ok, false)
  T.assert_true(derr and derr:find("File exists", 1, true), tostring(derr))
  T.assert_true(theirs:find(Git.DISCARD_DIR, 1, true), "the private directory was what it reserved")
  T.assert_eq(Fs.read_file(theirs), "theirs", "a directory this run didn't make is not this run's to remove")
end)

T.test("perl's mkdir creates one directory for one caller", function()
  local perl = Process.which("perl")
  if not perl then
    io.stderr:write("  SKIP  (no perl here)\n")
    return
  end
  on_system({ version = UUTILS }, function()
    local command = assert(Fs.mkdir_command())
    T.assert_eq(command[1], perl)
    assert_semantics("perl")
    assert_exclusive(command, "perl", 40)
  end)
end)

T.test("GNU's mkdir under its other name creates one directory for one caller", function()
  local gnu
  for _, path in ipairs(Fs.GNU_MKDIR) do
    gnu = gnu or (Fs.fast_file_exists(path) and path or nil)
  end
  if not gnu then
    io.stderr:write("  SKIP  (no gnumkdir here: it comes with Ubuntu 25.10 and later)\n")
    return
  end
  on_system({ version = UUTILS, gnu = Fs.GNU_MKDIR }, function()
    local command = assert(Fs.mkdir_command())
    T.assert_eq(command[1], gnu)
    assert_semantics("gnu")
    assert_exclusive(command, "gnu", 40)
  end)
end)

--- Four scripts that call `Fs.mkdir` for the same directories at the same moment. Fails unless
--- each directory went to exactly one of them.
---@param label string
---@param rounds integer
---@param more? string[] further arguments for the scripts
---@return integer processes how many they started between them
local function race_scripts(label, rounds, more)
  local rex_bin = assert(Server.find_rex({ inside = true }))
  local dir = Util.join(T.tmp, "scripts-" .. label)
  T.assert_true(Fs.mkdir_p(dir))
  local script = Util.join(root_dir, "tests", "helpers", "mkdir_race.lua")
  local racers = {}
  for id = 1, 4 do
    local argv = { rex_bin, "--autostart=false", "do", script, "dir=" .. dir, "id=" .. id, "of=4", "rounds=" .. rounds }
    for _, arg in ipairs(more or {}) do
      argv[#argv + 1] = arg
    end
    racers[id] = assert(Process.start(argv, { timeout = 120 }))
  end
  local won, processes, wins = {}, 0, {}
  for id, racer in ipairs(racers) do
    local res = racer:wait()
    T.assert_true(res and res.ok, label .. ", script " .. id .. ": " .. tostring(res and res.stderr))
    local count = 0
    for i in res.stdout:gmatch("won (%d+)\n") do
      won[tonumber(i)] = (won[tonumber(i)] or 0) + 1
      count = count + 1
    end
    wins[id] = count
    processes = processes + assert(tonumber(res.stdout:match("processes (%d+)")))
  end
  io.stderr:write(("        (%s: they won %s, with %d processes)\n"):format(label, table.concat(wins, ", "), processes))
  for i = 1, rounds do
    T.assert_eq(won[i], 1, label .. ": winners of directory " .. i)
    T.assert_eq(Fs.is_dir(Util.join(dir, "d" .. i)), true)
  end
  return processes
end

---@type table?
local rex_fs = type(rex) == "table" and rex.fs or nil
if not rex_fs then
  io.stderr:write("  SKIP  racing with rex.fs.mkdir: there is no rex.fs here\n")
  T.finish()
  return
end

Fs._rex_fs = nil
-- Asked here and not through `Fs`, so that a Rex that can do it has to be the one that does.
local exclusive = rex_fs.mkdir(T.tmp, { exclusive = true }) == nil

T.test("mkdir creates one directory for one caller with rex.fs too", function()
  Fs.forget_mkdir()
  assert_semantics("rex")
end)

T.test("of four scripts creating the same directories at once, one gets each", function()
  if exclusive then
    T.assert_eq(race_scripts("rex", 1000), 0, "Rex created them, so nothing was started")
  else
    io.stderr:write("        (this Rex's mkdir isn't exclusive, so the system's is used)\n")
    T.assert_true(race_scripts("system", 40) >= 160, "each script starts a mkdir for each")
  end
end)

T.test("and so with a Rex whose mkdir ignores that it should be exclusive", function()
  T.assert_true(race_scripts("older", 40, { "older=1" }) >= 160, "each script starts a mkdir for each")
end)

T.finish()
