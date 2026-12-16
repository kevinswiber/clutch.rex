-- Finding the system's own `test` and `mkdir`, and the filesystem checks built on them.
-- Alpine has `/usr/bin/test` but no `/bin/test`, so checks that name `/bin/test` outright
-- report that existing paths are missing there. `Process.which("test")` and
-- `Process.which("mkdir")` find whichever of `/bin` and `/usr/bin` holds them, once, and
-- `Fs` asks through them. The fake systems below stand in for each layout; the last test
-- uses this system's real tools and files.
--
--   tests/run.sh rex tests/process_which_spec.lua
--   luajit tests/process_which_spec.lua
--   lua5.4 tests/process_which_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("\\", "/")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")

io.stderr:write("Running clutch.rex process which tests in " .. _VERSION .. "...\n")

if Platform.windows then
  io.stderr:write("  SKIP  process which: tests/win_spec.lua covers Windows\n")
  return
end

local T = require("helpers.build").new("process_which")
-- What is tested here is how the system's `test` is used, which the native helper replaces.
require("helpers.native").off()

--- Run a command for real, whatever stands in for commands just now.
local function real_exec(argv, opts)
  local stub = Process._backend
  Process._backend = nil
  local res, err = Process.exec(argv, opts)
  Process._backend = stub
  return res, err
end

-- What is at each path on a fake system. A link's `target` is what it points at
-- ("directory" or "file"); a dangling link has none.
local PATHS = {
  ["/"] = { kind = "directory" },
  ["/work/dir"] = { kind = "directory" },
  ["/work/file"] = { kind = "file" },
  ["/work/link"] = { kind = "link", target = "file" },
  ["/work/dirlink"] = { kind = "link", target = "directory" },
  ["/work/dangling"] = { kind = "link" },
  ["/work/tool"] = { kind = "file", executable = true },
  ["/opt/rex/bin/rex"] = { kind = "file", executable = true },
  ["/usr/bin/rex"] = { kind = "file", executable = true },
  ["/usr/bin/tool"] = { kind = "file", executable = true },
  ["/bin/mkdir"] = { kind = "file", executable = true },
  ["/usr/bin/mkdir"] = { kind = "file", executable = true },
}

---@param flag string
---@param path string
---@return boolean
local function test_answers(flag, path)
  local entry = PATHS[path]
  if flag == "-L" then
    return entry ~= nil and entry.kind == "link"
  end
  if not entry or (entry.kind == "link" and not entry.target) then
    return false
  end
  local kind = entry.kind == "link" and entry.target or entry.kind
  if flag == "-d" then
    return kind == "directory"
  elseif flag == "-f" then
    return kind == "file"
  elseif flag == "-e" then
    return true
  elseif flag == "-x" then
    return entry.executable == true
  end
  return false
end

---@class WhichWorld
---@field test table<string, boolean> which `test` paths run ("/bin/test", "/usr/bin/test")
---@field broken_test? table<string, boolean> `test` paths that start but answer no to `-d /`
---@field mkdir table<string, boolean> which `mkdir` paths run
---@field missing? string how a command that isn't there fails: "nil" (Rex) or "127" (a shell)

--- Run `fn` on a fake system. `fn` gets the list of commands run, as joined argv strings.
---@param world WhichWorld
---@param fn fun(calls: string[])
local function on_system(world, fn)
  local saved, saved_kind = Process._backend, Platform.kind
  local calls = {}
  -- Without `test`, discovery opens the candidate directly. Keep that lookup
  -- on the fake system too, including when the candidate is missing.
  Platform.kind = function(path)
    return world.mkdir[path] and "file" or nil
  end
  local function missing(argv)
    if world.missing == "127" then
      return { ok = false, code = 127, stdout = "", stderr = argv[1] .. ": not found\n" }, nil
    end
    return nil, "could not start " .. argv[1]
  end
  Process._backend = {
    exec = function(argv)
      calls[#calls + 1] = table.concat(argv, " ")
      if argv[1] == "/bin/test" or argv[1] == "/usr/bin/test" then
        if not world.test[argv[1]] then
          return missing(argv)
        end
        local ok = test_answers(argv[2], argv[3])
        -- The system's own tools are executable only where this world has them.
        if argv[2] == "-x" and (argv[3] == "/bin/mkdir" or argv[3] == "/usr/bin/mkdir") then
          ok = world.mkdir[argv[3]] == true
        elseif argv[2] == "-x" and (argv[3] == "/bin/test" or argv[3] == "/usr/bin/test") then
          ok = world.test[argv[3]] == true
        end
        if world.broken_test and world.broken_test[argv[1]] and argv[2] == "-d" and argv[3] == "/" then
          ok = false
        end
        return { ok = ok, code = ok and 0 or 1, stdout = "", stderr = "" }, nil
      end
      if argv[1] == "/bin/mkdir" or argv[1] == "/usr/bin/mkdir" then
        if not world.mkdir[argv[1]] then
          return missing(argv)
        end
        if argv[2] == "--version" then
          -- BusyBox's answer, as measured on Alpine.
          return {
            ok = false,
            code = 1,
            stdout = "",
            stderr = argv[1]
              .. ": unrecognized option: version\nBusyBox v1.38.0 multi-call binary.\n\n"
              .. "Usage: mkdir [-m MODE] [-p] DIRECTORY...\n",
          },
            nil
        end
        return { ok = true, code = 0, stdout = "", stderr = "" }, nil
      end
      if argv[1] == "/bin/sh" and argv[3] and argv[3]:match("^command %-v ") then
        local name = argv[3]:sub(#"command -v " + 1)
        local found = PATHS["/usr/bin/" .. name] and ("/usr/bin/" .. name) or nil
        if found then
          return { ok = true, code = 0, stdout = found .. "\n", stderr = "" }, nil
        end
        return { ok = false, code = 1, stdout = "", stderr = "" }, nil
      end
      return missing(argv)
    end,
  }
  Process.clear_cache()
  Fs.forget_mkdir()
  local ok, err = pcall(fn, calls)
  Process._backend, Platform.kind = saved, saved_kind
  Process.clear_cache()
  Fs.forget_mkdir()
  if not ok then
    error(err, 0)
  end
end

---@param calls string[]
---@param wanted string
---@return integer
local function count(calls, wanted)
  local n = 0
  for _, call in ipairs(calls) do
    if call == wanted then
      n = n + 1
    end
  end
  return n
end

---@param label string
local function assert_checks(label)
  T.assert_eq(Fs.is_dir("/work/dir"), true, label .. ": a directory")
  T.assert_eq(Fs.is_dir("/work/file"), false, label .. ": a file is not a directory")
  T.assert_eq(Fs.is_dir("/work/dirlink"), true, label .. ": a link to a directory")
  T.assert_eq(Fs.is_file("/work/file"), true, label .. ": a file")
  T.assert_eq(Fs.is_file("/work/link"), true, label .. ": a link to a file")
  T.assert_eq(Fs.is_file("/work/dir"), false, label .. ": a directory is not a file")
  T.assert_eq(Fs.is_symlink("/work/link"), true, label .. ": a link")
  T.assert_eq(Fs.is_symlink("/work/dangling"), true, label .. ": a dangling link is a link")
  T.assert_eq(Fs.is_symlink("/work/file"), false, label .. ": a file is not a link")
  T.assert_eq(Fs.exists("/work/file"), true, label .. ": a file exists")
  T.assert_eq(Fs.exists("/work/dangling"), false, label .. ": a dangling link does not exist")
  T.assert_eq(Fs.exists("/work/missing"), false, label .. ": a missing path")
  T.assert_eq(Fs.is_dir("/work/missing"), false, label .. ": a missing directory")
end

T.test("on Alpine, where only /usr/bin/test runs, the checks answer for real paths", function()
  on_system({ test = { ["/usr/bin/test"] = true }, mkdir = { ["/bin/mkdir"] = true } }, function(calls)
    T.assert_eq(Process.which("test"), "/usr/bin/test")
    T.assert_eq(Process.which("mkdir"), "/bin/mkdir")
    assert_checks("alpine")
    -- Finding `test` cost one failed probe and one that answered, once: the checks above
    -- and asking again run no more probes.
    local probes = count(calls, "/bin/test -d /") + count(calls, "/usr/bin/test -d /")
    T.assert_eq(probes, 2, "probed once each")
    T.assert_eq(Process.which("test"), "/usr/bin/test")
    assert_checks("alpine again")
    probes = count(calls, "/bin/test -d /") + count(calls, "/usr/bin/test -d /")
    T.assert_eq(probes, 2, "and not again")
  end)
end)

T.test("where /bin/test runs it is the one used, as before", function()
  local both = { ["/bin/test"] = true, ["/usr/bin/test"] = true }
  on_system({ test = both, mkdir = { ["/bin/mkdir"] = true, ["/usr/bin/mkdir"] = true } }, function(calls)
    T.assert_eq(Process.which("test"), "/bin/test")
    T.assert_eq(Process.which("mkdir"), "/bin/mkdir")
    assert_checks("both")
    T.assert_eq(count(calls, "/usr/bin/test -d /"), 0, "/usr/bin/test is never probed")
    T.assert_eq(count(calls, "/bin/test -d /"), 1, "probed once")
  end)
end)

T.test("a /bin/test that starts but answers wrongly is passed over", function()
  on_system({
    test = { ["/bin/test"] = true, ["/usr/bin/test"] = true },
    broken_test = { ["/bin/test"] = true },
    mkdir = { ["/bin/mkdir"] = true },
  }, function()
    T.assert_eq(Process.which("test"), "/usr/bin/test")
    assert_checks("broken /bin/test")
  end)
end)

T.test("a missing test that fails as exit 127 is passed over too", function()
  on_system({
    test = { ["/usr/bin/test"] = true },
    mkdir = { ["/bin/mkdir"] = true },
    missing = "127",
  }, function()
    T.assert_eq(Process.which("test"), "/usr/bin/test")
    assert_checks("exit 127")
  end)
end)

T.test("with no test at all the checks say no, mkdir is still found, and test is asked again", function()
  on_system({ test = {}, mkdir = { ["/usr/bin/mkdir"] = true } }, function(calls)
    T.assert_eq(Process.which("test"), nil)
    T.assert_eq(Fs.is_dir("/work/dir"), false)
    T.assert_eq(Fs.exists("/work/file"), false)
    T.assert_eq(Process.which("mkdir"), "/usr/bin/mkdir")
    local probes = count(calls, "/bin/test -d /")
    T.assert_eq(Process.which("test"), nil)
    T.assert_true(count(calls, "/bin/test -d /") > probes, "a failed search is not kept")
  end)
  on_system({ test = {}, mkdir = {} }, function()
    T.assert_eq(Process.which("mkdir"), nil)
  end)
end)

T.test("after test recovers, extra paths take priority over a shell result or a miss", function()
  local test = {}
  on_system({ test = test, mkdir = {} }, function()
    local rex_paths = { "/opt/rex/bin/rex" }
    local custom_paths = { "/work/tool" }
    T.assert_eq(Process.which("rex", rex_paths), "/usr/bin/rex")
    T.assert_eq(Process.which("custom", custom_paths), nil)

    test["/usr/bin/test"] = true
    T.assert_eq(Process.which("rex", rex_paths), rex_paths[1])
    T.assert_eq(Process.which("custom", custom_paths), custom_paths[1])
  end)
end)

T.test("extra paths are checked with the test that runs, before the usual places", function()
  on_system({ test = { ["/usr/bin/test"] = true }, mkdir = { ["/bin/mkdir"] = true } }, function(calls)
    -- The shell would answer /usr/bin/rex; the extra path is the one asked for first.
    T.assert_eq(Process.which("rex", { "/opt/rex/bin/rex" }), "/opt/rex/bin/rex")
    Process.clear_cache()
    -- An extra path that isn't executable is passed over, not taken.
    T.assert_eq(Process.which("tool", { "/work/file" }), "/usr/bin/tool")
    Process.clear_cache()
    T.assert_eq(Process.which("tool", { "/work/tool" }), "/work/tool")
    Process.clear_cache()
    -- The system's own tools are never taken from an extra path, however
    -- executable it is: only /bin and /usr/bin hold them.
    T.assert_eq(Process.which("test", { "/work/tool" }), "/usr/bin/test")
    T.assert_eq(count(calls, "/work/tool -d /"), 0, "the extra path is not even probed")
    T.assert_eq(Process.which("mkdir", { "/work/tool" }), "/bin/mkdir")
  end)
end)

T.test("mkdir is found in /usr/bin where that is where it is, and Fs uses it", function()
  on_system({ test = { ["/usr/bin/test"] = true }, mkdir = { ["/usr/bin/mkdir"] = true } }, function(calls)
    T.assert_eq(Process.which("mkdir"), "/usr/bin/mkdir")
    T.assert_true(Fs.mkdir_p("/work/made"))
    T.assert_eq(count(calls, "/usr/bin/mkdir -p /work/made"), 1)
    local command = assert(Fs.mkdir_command())
    T.assert_eq(table.concat(command, " "), "/usr/bin/mkdir")
    T.assert_eq(count(calls, "/usr/bin/mkdir --version"), 1, "asked what it is, once")
  end)
end)

T.test("this system's own test and mkdir answer for real files", function()
  Process.clear_cache()
  Fs.forget_mkdir()
  local test = Process.which("test")
  T.assert_true(test == "/bin/test" or test == "/usr/bin/test", "test is " .. tostring(test))
  local mkdir = Process.which("mkdir")
  T.assert_true(mkdir == "/bin/mkdir" or mkdir == "/usr/bin/mkdir", "mkdir is " .. tostring(mkdir))

  local dir = Util.join(T.tmp, "real")
  T.assert_true(Fs.mkdir_p(dir))
  local file = Util.join(dir, "file")
  Fs.write_file(file, "x")
  local link = Util.join(dir, "link")
  local dangling = Util.join(dir, "dangling")
  assert(real_exec({ "/bin/ln", "-s", file, link }, { timeout = 5 }))
  assert(real_exec({ "/bin/ln", "-s", Util.join(dir, "nowhere"), dangling }, { timeout = 5 }))

  T.assert_eq(Fs.is_dir(dir), true)
  T.assert_eq(Fs.is_dir("/"), true)
  T.assert_eq(Fs.is_file(file), true)
  T.assert_eq(Fs.is_file(dir), false)
  T.assert_eq(Fs.is_symlink(link), true)
  T.assert_eq(Fs.is_symlink(dangling), true, "a dangling link is a link")
  T.assert_eq(Fs.is_symlink(file), false)
  T.assert_eq(Fs.exists(file), true)
  T.assert_eq(Fs.exists(dangling), false, "a dangling link does not exist")
  T.assert_eq(Fs.exists(Util.join(dir, "missing")), false)

  -- Executable permission, through the extra path `which` is given.
  local tool = Util.join(dir, "fixture-tool")
  Fs.write_file(tool, "#!/bin/sh\n")
  T.assert_eq(Process.which("fixture-tool", { tool }), nil, "not executable yet")
  Process.clear_cache()
  assert(real_exec({ "/bin/chmod", "+x", tool }, { timeout = 5 }))
  T.assert_eq(Process.which("fixture-tool", { tool }), tool, "executable now")
  Process.clear_cache()
end)

T.finish()
