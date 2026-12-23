-- The client side of the native helper (docs/native-helper.md): the messages, how a helper is
-- chosen, what happens when it is missing, old, slow or broken, and which work goes to it. The
-- helper here is a stand-in written in Lua; tests/native_helper_spec.lua runs a real one.
--
--   tests/run.sh rex tests/native_spec.lua
--   luajit tests/native_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("\\", "/")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Job = require("clutch.manage.job")
local Manage = require("clutch.manage")
local Native = require("clutch.core.native")
local Oplock = require("clutch.manage.oplock")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Shell = require("clutch.manage.shell")
local Util = require("clutch.core.util")
local Win = require("clutch.core.win")
local clutch = require("clutch")

io.stderr:write("Running clutch.rex native helper client tests in " .. _VERSION .. "...\n")

local T = require("helpers.build").new("native")
-- The helpers here are the tests' own, not the one the suite may run with.
require("helpers.native").off()
-- And `rex.fs`, which is asked before the helper, isn't there.
Fs._rex_fs = false
local assert_eq, assert_true = T.assert_eq, T.assert_true

-- Any file will do for the helper's path: the stand-in is started in its place.
local HELPER = Util.join(T.tmp, "clutch-native")
assert(Fs.write_file(HELPER, "stand-in\n"))

---@class FakeHelper
---@field ops table<string, fun(...: string): ...> what each operation answers
---@field hello? string[]|false the answer to `hello` (false: none)
---@field started integer
---@field asked string[] the operations asked for
---@field handles table[]
---@field argv? string[] what the last one was started with
---@field opts? table

--- Run `fn` with a stand-in helper that answers `ops`. An operation returns its answer's
--- fields; `false` for no answer, or `nil, code` to end the helper there.
---@param ops table
---@param fn fun(fake: FakeHelper, logged: string[])
---@param opts? {hello?: string[]|false, start_error?: string, chunk?: integer}
local function with_fake(ops, fn, opts)
  opts = opts or {}
  ---@type FakeHelper
  local fake = { ops = ops, started = 0, asked = {}, handles = {} }
  local logged = {}
  local saved = { start = Native._start, log = Util.log }
  local timeouts = { Native.HELLO_TIMEOUT, Native.QUESTION_TIMEOUT, Native.TIMEOUT }
  rawset(Util, "log", function(level, msg)
    logged[#logged + 1] = level .. ": " .. msg
  end)
  Native.HELLO_TIMEOUT, Native.QUESTION_TIMEOUT, Native.TIMEOUT = 0.05, 0.05, 0.05
  Native._start = function(argv, start_opts)
    fake.started = fake.started + 1
    fake.argv, fake.opts = argv, start_opts
    if opts.start_error then
      return nil, opts.start_error
    end
    local handle = { alive = true, unread = "", waiting = "" }
    fake.handles[#fake.handles + 1] = handle
    function handle:write(data)
      if not self.alive then
        return nil, "h:write: stdin is closed"
      end
      self.unread = self.unread .. data
      while true do
        local fields, rest = Native.decode(self.unread)
        if not fields then
          return true
        end
        self.unread = rest
        local op = table.remove(fields, 1)
        local answer
        if op == "hello" then
          answer = opts.hello
          if answer == nil then
            answer = { "ok", "clutch-native", "1", "9.9" }
            for name in pairs(ops) do
              answer[#answer + 1] = name
            end
          end
        else
          fake.asked[#fake.asked + 1] = op
          local result = { ops[op](unpack(fields)) }
          answer = result[1] ~= false and result
          if result[1] == nil then
            self.alive, self.code = false, result[2]
            return true
          end
        end
        if answer then
          self.waiting = self.waiting .. Native.encode(unpack(answer))
        end
      end
    end
    function handle:wait()
      -- A few bytes at a time, as a pipe may deliver them.
      if self.waiting ~= "" then
        local size = opts.chunk or 7
        start_opts.stdout(self.waiting:sub(1, size))
        self.waiting = self.waiting:sub(size + 1)
      end
      if not self.alive then
        return { code = self.code, ok = false }
      end
      return nil, "timeout"
    end
    function handle:running()
      return self.alive
    end
    function handle:kill()
      self.alive, self.killed = false, true
    end
    function handle:close_stdin()
      self.alive, self.closed = false, true
    end
    return handle
  end
  Native.setup(HELPER)
  local ok, err = pcall(fn, fake, logged)
  Native._start = saved.start
  Native.HELLO_TIMEOUT, Native.QUESTION_TIMEOUT, Native.TIMEOUT = timeouts[1], timeouts[2], timeouts[3]
  rawset(Util, "log", saved.log)
  Native.setup()
  if not ok then
    error(err, 0)
  end
end

--- Run `fn` where starting any command is an error.
---@param fn fun(): any, any
---@return any
---@return any
local function without_processes(fn)
  local saved = Process._backend
  Process._backend = {
    exec = function(argv)
      error("started a process: " .. table.concat(argv, " "), 0)
    end,
  }
  local ok, res, err = pcall(fn)
  Process._backend = saved
  if not ok then
    error(res, 0)
  end
  return res, err
end

local function with_env(value, fn)
  local getenv = os.getenv
  rawset(os, "getenv", function(name)
    if name == "REX_CLUTCH_NATIVE" then
      return value
    end
    return getenv(name)
  end)
  local ok, err = pcall(fn)
  rawset(os, "getenv", getenv)
  Native.setup()
  if not ok then
    error(err, 0)
  end
end

T.test("a message carries any bytes, in pieces or several at once", function()
  assert_eq(Native.encode("fs.list", "/srv/my plugins", "nofollow"), "37\n7:fs.list15:/srv/my plugins8:nofollow")
  local odd = { "", "a\nb", "\0\255", "3:abc", ("x"):rep(5000) }
  local message = Native.encode(unpack(odd))
  for cut = 1, #message - 1, 97 do
    local fields, rest = Native.decode(message:sub(1, cut))
    assert_eq(fields, nil, "not whole yet")
    assert_eq(rest, message:sub(1, cut))
  end
  local fields, rest = Native.decode(message .. "5\n2:o")
  assert_eq(rest, "5\n2:o")
  assert(fields, "a whole message")
  assert_eq(#fields, #odd)
  for i, field in ipairs(odd) do
    assert_eq(fields[i], field)
  end
  assert_eq(#Native.decode("0\n"), 0)
  for _, junk in ipairs({ "hello\n", "-1\n", "4\n9:ab", "3\nabc", "2\n1:", ("x"):rep(30) }) do
    assert_eq(Native.decode(junk), false, "not a message: " .. junk)
  end
end)

T.test("no helper unless one is asked for", function()
  with_env(nil, function()
    for _, option in ipairs({ false, "missing" }) do
      Native.setup(option ~= "missing" and option or nil, T.tmp)
      assert_eq(Native.status(), nil)
      assert_eq(Native.call("fs.list", T.tmp), nil)
    end
    for _, option in ipairs({ "relative/path", 1, "/with\0nul", {} }) do
      Native.setup(option, T.tmp)
      assert_true(Native.status().problem:find("absolute path", 1, true))
    end
    Native.setup(true, Util.join(T.tmp, "data", "clutch"))
    local expected = Util.join(T.tmp, "data", "clutch-native", "v1", "clutch-native")
    assert_true(Native.status().problem:find(expected, 1, true), Native.status().problem)
    Native.setup(HELPER, T.tmp)
    assert_eq(Native.status().path, HELPER)
  end)
  with_env("0", function()
    Native.setup(HELPER, T.tmp)
    assert_eq(Native.status(), nil, "REX_CLUTCH_NATIVE=0 wins over the config")
  end)
  with_env(HELPER, function()
    Native.setup(false, T.tmp)
    assert_eq(Native.status().path, HELPER, "and so does a path")
  end)
end)

T.test("setup() takes the native option before it looks at the plugins", function()
  with_fake({
    ["fs.list"] = function()
      return "ok", "demo.rex", "directory", "", "gone.rex", "link", "missing"
    end,
  }, function(fake)
    clutch.setup({
      { "someone/demo.rex", lazy = true },
      { "someone/gone.rex", lazy = true },
    }, {
      native = HELPER,
      root = Util.join(T.tmp, "unreal"),
      state_dir = Util.join(T.tmp, "state"),
      config_dir = T.tmp,
      lockfile = Util.join(T.tmp, "clutch-lock.json"),
    })
    local Config = require("clutch.core.config")
    assert_true(Config.plugins["demo.rex"]._.installed, "installed, says the helper")
    assert_true(Config.plugins["gone.rex"]._.broken)
    assert_true(fake.started == 1, "one helper for the whole load, not " .. fake.started)
    assert_eq(fake.argv[1] .. " " .. fake.argv[2], HELPER .. " serve")
    assert_eq(fake.opts.text, false)
  end)
end)

T.test("a helper that fails is named once, and Lua does the work", function()
  local cases = {
    { { start_error = "no such file" }, "no such file" },
    { { hello = { "error", "unsupported", "I speak 2" } }, "I speak 2" },
    { { hello = { "ok", "clutch-native", "2", "1.0", "fs.list" } }, "speak protocol 1" },
    { { hello = false }, "no answer" },
  }
  for _, case in ipairs(cases) do
    with_fake({}, function(fake, logged)
      local dir = Util.join(T.tmp, "lua-does-it")
      assert_true(Fs.mkdir_p(dir))
      assert_true(Fs.is_dir(dir))
      assert_true(#Fs.list_dir(T.tmp) > 0)
      assert_eq(fake.started, 1, "not started again")
      assert_eq(#logged, 1)
      assert_true(logged[1]:find(case[2], 1, true), logged[1])
      assert_true(Native.status().problem:find(case[2], 1, true))
    end, case[1])
  end
end)

T.test("Lua does what the helper can't, or not here", function()
  with_fake({
    ["fs.rename"] = function()
      return "error", "unsupported", "not on this filesystem"
    end,
  }, function(fake, logged)
    local from, to = Util.join(T.tmp, "move-from"), Util.join(T.tmp, "move-to")
    assert_true(Fs.mkdir(from), "fs.mkdir isn't one of its operations")
    assert_true(Fs.rename_noreplace(from, to))
    assert_true(Fs.is_dir(to) and not Fs.exists(from))
    assert_eq(table.concat(fake.asked, " "), "fs.rename")
    assert_eq(#logged, 0)
  end)
end)

T.test("what is longer than a helper takes isn't sent", function()
  with_fake({
    ["hash.sha256"] = function()
      return "ok", ("0"):rep(64)
    end,
  }, function(fake)
    local limit = Native.MAX_REQUEST
    Native.MAX_REQUEST = 10
    local long, short = Native.call("hash.sha256", ("x"):rep(11)), Native.call("hash.sha256", ("x"):rep(10))
    Native.MAX_REQUEST = limit
    assert_eq(long, nil)
    assert(short, "up to the limit it is")
    assert_eq(#fake.asked, 1, "only the short one was asked")
    -- Nor is a file that long read to find out.
    local read_all = Fs.read_all
    rawset(Fs, "read_all", function()
      error("read whole", 0)
    end)
    Native.MAX_REQUEST = 3
    local ok, hash = pcall(Shell.sha256, HELPER)
    Native.MAX_REQUEST = limit
    rawset(Fs, "read_all", read_all)
    assert_true(ok, tostring(hash))
    assert_true(hash and hash ~= ("0"):rep(64), "the system's tool did it")
  end)
end)

T.test("a failure is the answer, and nothing is tried another way", function()
  with_fake({
    ["fs.mkdir"] = function()
      return "error", "exists", "taken"
    end,
    ["fs.mkdirs"] = function()
      return "error", "permission", "denied"
    end,
    ["fs.remove"] = function()
      return "error", "other", "disk on fire"
    end,
    ["fs.rmdir"] = function()
      return "error", "not_empty", "not empty"
    end,
    ["fs.rename"] = function()
      return "error", "exists", "taken"
    end,
    ["fs.link"] = function()
      return "error", "exists", "taken"
    end,
    ["fs.list"] = function()
      return "error", "permission", "denied"
    end,
    ["fs.stat"] = function()
      return "error", "not_found", "nothing"
    end,
  }, function()
    without_processes(function()
      local path = Util.join(T.tmp, "refused")
      local function refused(ok, err, says)
        assert_eq(ok, false)
        assert_true(err and err:find(says, 1, true), tostring(err))
      end
      local ok, err = Fs.mkdir(path)
      refused(ok, err, "Failed to create directory: taken")
      ok, err = Fs.mkdir_p(path)
      refused(ok, err, "Failed to create directory: denied")
      ok, err = Fs.rm_rf(path)
      refused(ok, err, "Failed to remove: disk on fire")
      ok, err = Fs.rmdir(path)
      refused(ok, err, "Failed to remove directory: not empty")
      ok, err = Fs.rename_noreplace(path, path .. "2")
      refused(ok, err, "already exists; not replacing it")
      assert_eq(Fs.hardlink(path, path .. "2"), false)
      assert_eq(#Fs.list_dir(path), 0)
      assert_eq(#Fs.list_files(path, "*.lua"), 0)
      if not Platform.windows then
        assert_eq(Fs.exists(path) or Fs.is_dir(path) or Fs.is_file(path) or Fs.is_symlink(path), false)
      end
      ok, err = Fs.rm_rf("/")
      refused(ok, err, "Refusing to delete unsafe path")
    end)
  end)
end)

T.test("a helper that stops halfway: a question goes to Lua, a change has failed", function()
  for _, how in ipairs({ { nil, 3 }, { false } }) do
    local function stop()
      return how[1], how[2]
    end
    with_fake({ ["fs.list"] = stop }, function(fake, logged)
      assert_true(#Fs.list_dir(T.tmp) > 0, "listed by Lua")
      assert_eq(#logged, 1)
      assert_true(#Fs.list_dir(T.tmp) > 0)
      assert_eq(#fake.asked, 1, "a helper that failed isn't asked again")
    end)
    with_fake({ ["fs.mkdir"] = stop }, function()
      local path = Util.join(T.tmp, "half-made")
      local ok, err = Fs.mkdir(path)
      assert_eq(ok, false, "it may have been made; nobody may take it for their own")
      assert_true(err and err:find("stopped during fs.mkdir", 1, true), tostring(err))
      assert_eq(Fs.exists(path), false)
    end)
  end
end)

T.test("a helper that hangs leaves a config load the time to do it in Lua", function()
  -- Rex stops a load after 5 seconds. The helper is dropped after the first answer it misses.
  assert_true(Native.HELLO_TIMEOUT + Native.QUESTION_TIMEOUT <= 2)
  with_fake({
    ["fs.list"] = function()
      return false
    end,
  }, function(fake, logged)
    Native.TIMEOUT = 3600
    assert_true(#Fs.list_dir(T.tmp) > 0, "listed by Lua")
    assert_true(logged[1]:find("no answer in 0.05 seconds", 1, true), logged[1])
    assert_true(#Fs.list_dir(T.tmp) > 0)
    assert_eq(#fake.asked, 1, "and the helper isn't asked again")
  end)
end)

T.test("a listing that can't be one is not used, and the helper is dropped", function()
  local fine = { "sub", "directory", "" }
  for _, bad in ipairs({
    -- A backslash is part of a name everywhere but on Windows.
    { Platform.windows and "a\\b" or "a/b/c", "directory", "" },
    { "", "directory", "" },
    { ".", "directory", "" },
    { "..", "directory", "" },
    { "a/b", "directory", "" },
    { "/", "directory", "" },
    { "nul\0", "file", "" },
    { "name", "folder", "" },
    { "name", "directory", "missing" },
    { "name", "file", "file" },
    { "name", "link", "" },
    { "name", "link", "nowhere" },
    { "name", "directory" },
    { "name" },
  }) do
    with_fake({
      ["fs.list"] = function()
        return "ok", fine[1], fine[2], fine[3], unpack(bad)
      end,
    }, function(fake, logged)
      local dir = Util.join(T.tmp, "really")
      assert_true(Fs.mkdir_p(Util.join(dir, "there")))
      for _ = 1, 2 do
        local entries = Fs.list_dir(dir)
        assert_eq(#entries, 1, Util.inspect(bad))
        assert_eq(entries[1].name, "there", "what Lua finds")
      end
      assert_eq(#fake.asked, 1)
      assert_true(fake.handles[1].killed)
      assert_eq(#logged, 1)
    end)
  end
end)

T.test("what is at a path must be a type, or the helper is dropped and Lua looks", function()
  local windows, stat = Platform.windows, Win.stat
  for _, bad in ipairs({ {}, { "" }, { "symlink", "0", "0" } }) do
    -- What Lua finds then: a link, nothing, or that it can't be told.
    for _, lua in ipairs({ { { type = "link" } }, {}, { nil, "can't be read" } }) do
      with_fake({
        ["fs.stat"] = function()
          return "ok", unpack(bad)
        end,
      }, function(fake, logged)
        Platform.windows = true
        rawset(Win, "stat", function()
          return lua[1], lua[2]
        end)
        local called, link, err = pcall(Fs.is_symlink, "C:/x/.oplock")
        Platform.windows = windows
        rawset(Win, "stat", stat)
        assert_true(called, tostring(link))
        assert_eq(link, lua[1] ~= nil, Util.inspect(bad))
        assert_eq(err, lua[2], Util.inspect(bad))
        assert_eq(#fake.asked, 1)
        assert_true(fake.handles[1].killed)
        assert_eq(#logged, 1)
      end)
    end
    -- Everywhere else the helper is asked too, and `test` when it can't say.
    if not windows then
      with_fake({
        ["fs.stat"] = function()
          return "ok", unpack(bad)
        end,
      }, function(fake)
        assert_eq(Fs.exists(Util.join(T.tmp, "nothing here")), false, Util.inspect(bad))
        assert_eq(Fs.is_dir(T.tmp), true, Util.inspect(bad))
        assert_eq(#fake.asked, 1)
      end)
    end
  end
end)

T.test("on Windows only a refusal that may pass is tried again", function()
  local windows, pause, rename = Platform.windows, Win.pause, os.rename
  for _, case in ipairs({
    { { "error", "busy", "in use" }, Fs.RENAME_TRIES + 1 },
    { { "error", "permission", "denied" }, Fs.RENAME_TRIES + 1 },
    { { "error", "not_found", "nothing there" }, 1 },
    { { "error", "other", "what?" }, 1 },
    -- It ended, or never answered: the move may have been made.
    { { nil, 1 }, 1 },
    { { false }, 1 },
  }) do
    with_fake({
      ["fs.rename"] = function()
        return case[1][1], case[1][2], case[1][3]
      end,
    }, function(fake)
      Platform.windows = true
      rawset(Win, "pause", function() end)
      rawset(os, "rename", function()
        error("moved another way", 0)
      end)
      local called, ok, err = pcall(without_processes, function()
        return Fs.rename_noreplace("C:/x/from", "C:/x/to")
      end)
      Platform.windows = windows
      rawset(Win, "pause", pause)
      rawset(os, "rename", rename)
      assert_true(called, tostring(ok))
      assert_eq(ok, false)
      assert_true(err and err:find("Could not move", 1, true), tostring(err))
      assert_eq(#fake.asked, case[2], Util.inspect(case[1]))
    end)
  end
end)

T.test("a helper that stops during a move or a link, before it says so: what it did is unknown", function()
  local rename = os.rename
  local from, to = Util.join(T.tmp, ".staging-lost"), Util.join(T.tmp, "lost.rex")
  local claim, lock = Util.join(T.tmp, "lost.claim"), Util.join(T.tmp, "lost.lock")
  for _, how in ipairs({ { nil, 1 }, { false } }) do
    for _, done in ipairs({ true, false }) do
      with_fake({
        ["fs.rename"] = function(src, dest)
          if done then
            assert(rename(src, dest))
          end
          return how[1], how[2]
        end,
      }, function()
        assert_true(Fs.mkdir_p(from))
        local ok, err, unknown = Fs.rename_noreplace(from, to)
        assert_eq(ok, false)
        assert_true(err and err:find("stopped during fs.rename", 1, true), tostring(err))
        assert_eq(unknown, true)
        assert_true(Fs.is_dir(done and to or from), "what is there is left alone")
      end)
      assert_true(Fs.rm_rf(from) and Fs.rm_rf(to))
      assert_true(Fs.write_file(claim, "same\n"))
      with_fake({
        ["fs.link"] = function(_, dest)
          if done then
            assert(Fs.write_file(dest, "same\n"))
          end
          return how[1], how[2]
        end,
      }, function()
        assert_eq(Fs.hardlink(claim, lock), false, "two files may hold the same")
      end)
      os.remove(lock)
    end
  end
  with_fake({
    ["fs.rename"] = function()
      return "error", "exists", "taken"
    end,
  }, function()
    local ok, _, unknown = Fs.rename_noreplace(from, to)
    assert_eq(ok, false)
    assert_true(not unknown, "an answer is an answer")
  end)
end)

T.test("a hard link is made under that name or not at all", function()
  local file, dir = Util.join(T.tmp, "claim"), Util.join(T.tmp, "index.lock")
  assert_true(Fs.write_file(file, "mine"))
  assert_true(Fs.mkdir_p(dir))
  assert_eq(Fs.hardlink(file, dir), false)
  assert_eq(#Fs.list_dir(dir), 0, "nor inside a directory that has the name")
  assert_true(Fs.hardlink(file, dir .. "2"))
  assert_eq(Fs.read_file(dir .. "2"), "mine")
end)

T.test("every coroutine has a helper of its own, and a new one once that has ended", function()
  with_fake({
    ["fs.stat"] = function()
      return "ok", "directory", "0", "0"
    end,
  }, function(fake, logged)
    Native.call("fs.stat", "/", "follow")
    Native.call("fs.stat", "/", "follow")
    assert_eq(fake.started, 1)
    local other = coroutine.create(function()
      for _ = 1, 3 do
        assert(Native.call("fs.stat", "/", "follow"))
        coroutine.yield()
      end
    end)
    assert_true(coroutine.resume(other))
    assert_true(coroutine.resume(other))
    assert_eq(fake.started, 2)
    -- Rex stops what an action started when it returns, and runs the next in the same coroutine.
    fake.handles[2].alive = false
    assert_true(coroutine.resume(other))
    assert_eq(fake.started, 3)
    assert_true(Native.call("fs.stat", "/", "follow"))
    assert_eq(fake.started, 3, "the first is still running")
    assert_eq(#logged, 0, "none of that is a failure")
  end)
end)

T.test("listings: names as they are, links, and what the library can't name", function()
  with_fake({
    ["fs.list"] = function(path)
      if path == "/linked" then
        return "error", "not_dir", "a link"
      end
      return "ok",
        "z.lua",
        "file",
        "",
        "a (1)+.lua",
        "file",
        "",
        "new\nline",
        "directory",
        "",
        "here",
        "link",
        "directory",
        "gone.lua",
        "link",
        "missing",
        -- A name no Windows listing has: one there isn't believed at all (tested on its own).
        Platform.windows and "ordinary" or "back\\slash",
        Platform.windows and "other" or "directory",
        "",
        "pipe",
        "other",
        "",
        "axlua",
        "file",
        "",
        "Z.LUA",
        "file",
        ""
    end,
  }, function()
    without_processes(function()
      local names = {}
      for _, entry in ipairs(Fs.list_dir("/plugins/")) do
        names[#names + 1] = entry.name .. "=" .. entry.type .. (entry.broken and "!" or "")
        assert_eq(entry.path, "/plugins/" .. entry.name)
      end
      assert_eq(
        table.concat(names, "|"),
        "Z.LUA=file|a (1)+.lua=file|axlua=file|gone.lua=link!|here=link|new\nline=directory|z.lua=file"
      )
      local files = Platform.windows and "/plugins/Z.LUA|/plugins/a (1)+.lua|/plugins/z.lua"
        or "/plugins/a (1)+.lua|/plugins/z.lua"
      assert_eq(table.concat(Fs.list_files("/plugins", "*.lua"), "|"), files)
      assert_eq(table.concat(Fs.list_files("/plugins", "a?lua"), "|"), "/plugins/axlua")
      assert_eq(#Fs.list_files("/plugins"), 4)
      -- As with `find`: what a link leads to isn't in it.
      assert_eq(#Fs.list_dir("/linked"), 0)
      assert_eq(#Fs.list_files("/linked"), 0)
    end)
  end, { chunk = 11 })
end)

T.test("a listing goes through a link it is given only on Windows, as `dir` does and `find` doesn't", function()
  local follows
  with_fake({
    ["fs.list"] = function(_, how)
      follows = how
      return "ok"
    end,
  }, function()
    local windows = Platform.windows
    for _, case in ipairs({ { true, "follow" }, { false, "nofollow" } }) do
      Platform.windows = case[1]
      local ok, err = pcall(Fs.list_dir, "C:/plugins")
      Platform.windows = windows
      assert_true(ok, tostring(err))
      assert_eq(follows, case[2])
    end
  end)
end)

T.test("digests, tools, processes and the lock probe come from the helper", function()
  local digest = ("ab"):rep(32)
  with_fake({
    ["hash.sha256"] = function(bytes)
      assert(bytes == "stand-in\n", "the file's bytes are hashed, not its name")
      return "ok", digest
    end,
    ["proc.which"] = function(...)
      return "ok", (select(select("#", ...) - 1, ...))
    end,
    ["proc.parent"] = function()
      return "ok", "4321"
    end,
    ["proc.alive"] = function(pid)
      return "ok", pid == "77" and "dead" or "unknown"
    end,
    ["lock.held"] = function()
      return "ok", "yes"
    end,
    lock = function() end,
  }, function()
    without_processes(function()
      assert_eq(Shell.sha256(HELPER), digest)
      assert_eq(Job.alive(77), false)
      assert_eq(Job.alive(78), true, "only `dead` is dead")
      assert_eq(assert(Oplock.helper()).name, "native")
      assert_eq(Oplock.held(), true)
      if not Platform.windows then
        Process.clear_cache()
        assert_eq(Process.which("sometool"), Platform.home() .. "/.local/bin/sometool")
        Process.clear_cache()
      end
    end)
  end)
end)

T.test("a helper that can't tell whether the lock is held leaves it to the system's probe", function()
  local windows = Platform.windows
  assert_true(Fs.write_file(Oplock.path(), ""))
  local answers = {
    { "error", "denied", "permission denied" },
    { "ok", "perhaps" },
    { "ok" },
  }
  for _, answer in ipairs(answers) do
    with_fake({
      ["lock.held"] = function()
        return unpack(answer)
      end,
      lock = function() end,
    }, function(fake)
      assert_eq(Oplock.held(), false, "the system's probe found it free")
      assert_eq(table.concat(fake.asked, " "), "lock.held")
      assert_eq(Native.has("lock.held"), answer[1] == "error", "an answer that can't be right ends the helper")
      if not windows then
        local saved = Process._backend
        Process._backend = {
          exec = function()
            return nil, "no such program"
          end,
        }
        local ok, held, _, _, err = pcall(Oplock.held)
        Process._backend = saved
        assert_true(ok, tostring(held))
        assert_eq(held, nil, "neither could tell")
        assert_true(tostring(err):find("no such program", 1, true), tostring(err))
      end
    end)
  end
end)

T.test("a file is hashed as long as it was when it was opened, or by the system's tool", function()
  local digest = ("cd"):rep(32)
  local path = Util.join(T.tmp, "hashed")
  local sent = {}
  with_fake({
    ["hash.sha256"] = function(bytes)
      sent[#sent + 1] = bytes
      return "ok", digest
    end,
  }, function()
    for _, content in ipairs({ "", "one", ("x"):rep(100000) }) do
      assert_true(Fs.write_file(path, content))
      assert_eq(Shell.sha256(path), digest)
      assert_eq(#sent[#sent], #content)
    end
    -- One that grows in between: no more than a byte of what came is read. And one that was
    -- empty and can't be read isn't an empty file.
    for _, case in ipairs({ { 3, 4 }, { 0, 1, "input/output error" }, { 0, 1, "input/output error", true } }) do
      local size, want, failure, raises = case[1], case[2], case[3], case[4]
      local open = io.open
      local asked
      rawset(io, "open", function(name, mode)
        local f, err = open(name, mode)
        if name ~= path or not f then
          return f, err
        end
        return {
          seek = function(_, whence)
            return whence == "end" and size or f:seek(whence)
          end,
          read = function(_, what)
            asked = what
            if raises then
              error(failure, 0)
            elseif failure then
              return nil, failure
            end
            return f:read(what)
          end,
          close = function()
            return f:close()
          end,
        }
      end)
      local before = #sent
      local ok, hash = pcall(Shell.sha256, path)
      rawset(io, "open", open)
      assert_true(ok, hash)
      assert_eq(asked, want)
      assert_eq(#sent, before, "the tool hashes it")
      assert_true(hash ~= digest and #tostring(hash) == 64, tostring(hash))
    end
  end)
end)

T.test("on Windows the delayed reload goes through it, and touches no run's files", function()
  with_fake({ run = function() end }, function()
    local windows, backend, find = Platform.windows, Process._backend, Process.find_rex_cli
    local started
    Platform.windows = true
    rawset(Process, "find_rex_cli", function()
      return "C:/rex.exe"
    end)
    Process._backend = {
      start = function(argv, opts)
        started = { argv = argv, opts = opts }
        return { pid = 1 }, nil
      end,
    }
    local ok, res = pcall(Manage.reload_config, { check = false, delay = 0.15, server = "npipe:////./pipe/x" })
    Platform.windows, Process._backend = windows, backend
    rawset(Process, "find_rex_cli", find)
    assert_true(ok, tostring(res))
    assert_true(res.scheduled, tostring(res.error))
    assert_eq(
      table.concat(started.argv, " "),
      HELPER .. " run --delay-ms 150 -- C:/rex.exe --autostart=false config reload"
    )
    assert_eq(started.opts.detach, true)
    assert_eq(started.opts.env.REX_SERVER, "npipe:////./pipe/x")
    for _, name in ipairs({ "CLUTCH_JOB_LOG", "CLUTCH_JOB_PID", "CLUTCH_JOB_EXIT" }) do
      assert_eq(started.opts.env[name], false, name .. " is a background run's own")
    end
  end)
end)

T.test("on Windows what a server starts goes through it, so no window opens", function()
  local function started(ops, windows, console, opts)
    local ran = {}
    with_fake(ops, function()
      local saved = { Platform.windows, Process._backend, Process.has_console }
      Platform.windows, Process.has_console = windows, console
      local function note(argv)
        ran[#ran + 1] = table.concat(argv, " ")
        return nil, "not run"
      end
      Process._backend = { exec = note, start = note }
      local argv = { "C:/git.exe", "status" }
      local ok, err = pcall(function()
        Process.exec(argv)
        Process.start(argv, opts)
      end)
      Platform.windows, Process._backend, Process.has_console = saved[1], saved[2], saved[3]
      assert_true(ok, tostring(err))
      assert_eq(#argv, 2, "the caller's argv is left alone")
    end)
    return table.concat(ran, "\n")
  end
  local exec = { exec = function() end }
  local plain = "C:/git.exe status"
  local wrapped = HELPER .. " exec -- " .. plain
  assert_eq(started(exec, true, false), wrapped .. "\n" .. wrapped)
  assert_eq(started(exec, true, false, { detach = true }), wrapped .. "\n" .. plain, "it would end with the helper")
  assert_eq(started(exec, true, true), plain .. "\n" .. plain, "a script has a console")
  assert_eq(started(exec, false, false), plain .. "\n" .. plain, "only Windows opens windows")
  assert_eq(started({}, true, false), plain .. "\n" .. plain, "an older helper has no exec")
end)

T.test("Health names the helper, or why there is none", function()
  local function row()
    for _, check in ipairs(Manage.health().checks) do
      if check.label == "native helper" then
        return check
      end
    end
  end
  with_fake({}, function()
    local found = row()
    assert_eq(found.level, "ok")
    assert_true(Util.inspect(found):find("9.9", 1, true))
  end)
  with_fake({}, function()
    assert_true(Util.inspect(row()):find("no such file", 1, true))
  end, { start_error = "no such file" })
  assert_eq(row(), nil, "nothing to say when none is configured")
end)

T.finish()
