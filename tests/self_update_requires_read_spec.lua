-- Tests for reading what a new clutch.rex needs (`requires.json`: `Me.parse_requirement`,
-- `Me.requirement`, `Me.check_requirement`) and for asking the Rex server its API revision
-- (`Me.server_api_revision`), without running an update (docs/decisions.md 44). The updates and
-- restores that check it are in tests/self_update_requires_spec.lua.
--
--   tests/run.sh rex tests/self_update_requires_read_spec.lua
--   luajit tests/self_update_requires_read_spec.lua
--   lua5.4 tests/self_update_requires_read_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Me = require("clutch.manage.me")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Script = require("clutch.script")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")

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
local tmp_root = require("helpers.tmp").root("self_update_requires_read")
Fs.mkdir_p(tmp_root)
TestGit.setup(tmp_root)
local real_ask = Me.server_api_revision

--- A new Git repository at `tmp_root/label` with one commit, standing in for a staged checkout.
---@param label string
---@return string dir
local function repository(label)
  local dir = Util.join(tmp_root, label)
  Fs.mkdir_p(dir)
  TestGit.run(dir, { "init", "-q", "-b", "main" })
  assert(Fs.write_file(Util.join(dir, "README"), "fixture\n"))
  TestGit.run(dir, { "add", "-A" })
  TestGit.run(dir, { "commit", "-q", "-m", "initial" })
  return dir
end

--- Commit `files` (path to content, or false to remove it) in `dir`.
---@param dir string
---@param files table<string, string|false>
local function commit(dir, files)
  -- Removals first: a file and a directory may trade places.
  for rel, content in pairs(files) do
    if content == false then
      TestGit.run(dir, { "rm", "-q", "-r", "--", rel })
    end
  end
  for rel, content in pairs(files) do
    if content then
      Fs.mkdir_p(Util.dirname(Util.join(dir, rel)))
      assert(Fs.write_file(Util.join(dir, rel), content))
      TestGit.run(dir, { "add", "--", rel })
    end
  end
  TestGit.run(dir, { "commit", "-q", "--allow-empty", "-m", "change" })
end

--- `requires.json` text.
---@param revision integer
---@param version? string
---@return string
local function requires(revision, version)
  if version then
    return ('{ "rex": { "api_revision": %d, "version": "%s" } }\n'):format(revision, version)
  end
  return ('{ "rex": { "api_revision": %d } }\n'):format(revision)
end

--- The summary's message for a `requires.json` that can't be used.
---@param why string
---@return string
local function cannot(why)
  return ("requires.json in the new version cannot be read (%s), so it is not known which Rex it needs"):format(why)
end

-- How often the server was asked.
local asked = 0

--- Stand in for the server: `server_api_revision` answers `revision`, or nil and `err`.
---@param revision? integer
---@param err? string
local function serve(revision, err)
  ---@diagnostic disable-next-line: duplicate-set-field -- the test's stand-in for the server
  Me.server_api_revision = function()
    asked = asked + 1
    return revision, err
  end
end

io.stderr:write("Running clutch.rex Rex requirement reading tests in " .. _VERSION .. "...\n")

test("only an object with rex, api_revision and version passes", function()
  local bad = {
    "",
    "null",
    "[]",
    "{}",
    '{ "rex": [] }',
    '{ "rex": 50 }',
    '{ "rex": {} }',
    '{ "rex": { "api_revision": 50 }, "lua": "5.1" }',
    '{ "rex": { "api_revision": 50, "api_revision": 51 } }',
    '{ "rex": { "api_revision": 0 } }',
    '{ "rex": { "api_revision": -50 } }',
    '{ "rex": { "api_revision": 50.5 } }',
    '{ "rex": { "api_revision": 1e300 } }',
    '{ "rex": { "api_revision": "50" } }',
    '{ "rex": { "api_revision": 50, "version": "" } }',
    '{ "rex": { "api_revision": 50, "version": 1.1 } }',
    '{ "rex": { "api_revision": 50, "version": "1.1\\n" } }',
    '{ "rex": { "api_revision": 50, "version": "' .. ("1"):rep(33) .. '" } }',
    '{ "rex": { "api_revision": 50 } } {}',
  }
  for _, text in ipairs(bad) do
    local need, err = Me.parse_requirement(text)
    assert_true(need == nil and type(err) == "string", text .. ": " .. Util.inspect(need))
  end
  local need = assert(Me.parse_requirement('{"rex":{"version":"1.1.0-preview.1","api_revision":57}}'))
  assert_eq(need.api_revision, 57)
  assert_eq(need.version, "1.1.0-preview.1")
  need = assert(Me.parse_requirement('\n{ "rex": { "api_revision": 5e1 } }\n'))
  assert_eq(need.api_revision, 50)
  assert_eq(need.version, nil)
end)

test("requires.json must be a small, regular file of the right shape in the commit", function()
  local dir = repository("shape")
  asked = 0
  serve(99)
  local function check()
    local ok, err = Me.check_requirement(dir, "update")
    assert_eq(ok, false)
    return err
  end
  -- No file: nothing is required, and the server isn't asked.
  local need, err = Me.requirement(dir)
  assert_true(need == nil and err == nil, Util.inspect({ need, err }))
  assert_eq(Me.check_requirement(dir, "update"), true)

  commit(dir, { ["requires.json"] = ('{ "rex": { "api_revision": 50 } }' .. (" "):rep(5000)) })
  assert_eq(check(), cannot("it exceeds 4096 bytes"))
  -- A link is refused wherever it points, also on Windows, where git writes it as a file.
  commit(dir, { ["requires.json"] = false, ["rex.json"] = requires(1) })
  TestGit.stage_link(dir, "requires.json", "rex.json")
  commit(dir, {})
  assert_eq(check(), cannot("it is not a regular file"))
  commit(dir, { ["requires.json"] = false, ["requires.json/x"] = "{}" })
  assert_eq(check(), cannot("it is not a regular file"))
  commit(dir, { ["requires.json/x"] = false, ["requires.json"] = "{ rex: 50 }" })
  err = check()
  assert_true(err:find("cannot be read (it is not valid JSON: ", 1, true) ~= nil, err)
  commit(dir, { ["requires.json"] = '{ "rex": { "api_revision": 50, "minimum": 1 } }' })
  assert_eq(check(), cannot("rex may have only api_revision and version"))
  commit(dir, { ["requires.json"] = '{ "rex": { "api_revision": 50 }, "lua": "5.1" }' })
  assert_eq(check(), cannot("its only member must be rex"))
  assert_eq(asked, 0, "a file that can't be used never reaches the server")
end)

test("requires.json is found among the other files of the commit's root, by its exact name", function()
  local dir = repository("among")
  -- Names that sort around it, contain it or hold it in a directory don't count.
  commit(dir, {
    ["a"] = "a\n",
    ["requires.json.bak"] = requires(99),
    ["x requires.json"] = requires(99),
    ["lua/requires.json"] = requires(99),
    ["zzz"] = "z\n",
  })
  local need, err = Me.requirement(dir)
  assert_true(need == nil and err == nil, Util.inspect({ need, err }))
  commit(dir, { ["requires.json"] = requires(57, "1.1") })
  need, err = Me.requirement(dir)
  assert_eq(err, nil)
  assert_eq(need and need.api_revision, 57)
  assert_eq(need and need.version, "1.1")
end)

test("the commit's requires.json decides, never the file in the checkout", function()
  local dir = repository("committed")
  commit(dir, { ["requires.json"] = requires(57) })
  local file = Util.join(dir, "requires.json")
  serve(50)
  local held =
    "needs a Rex with API revision 57 or later; this server has API revision 50. Upgrade Rex, then update again."
  -- A checkout filter or attribute can make the file say less than the commit does.
  assert(Fs.write_file(file, requires(50)))
  local ok, err = Me.check_requirement(dir, "update")
  assert_eq(ok, false)
  assert_eq(err, held)
  -- Or leave it out.
  assert(os.remove(file))
  ok, err = Me.check_requirement(dir, "update")
  assert_eq(ok, false)
  assert_eq(err, held)
  serve(57)
  assert_eq(Me.check_requirement(dir, "update"), true, "the commit's 57 meets 57")
  -- A file only in the checkout requires nothing.
  commit(dir, { ["requires.json"] = false })
  assert(Fs.write_file(file, requires(99)))
  asked = 0
  assert_eq(Me.check_requirement(dir, "update"), true)
  assert_eq(asked, 0, "nothing in the commit, nothing asked")
end)

test("the message names both revisions, or why the server couldn't say", function()
  local dir = repository("message")
  commit(dir, { ["requires.json"] = requires(57) })
  serve(50)
  local ok, err = Me.check_requirement(dir, "update")
  assert_eq(ok, false)
  assert_eq(
    err,
    "needs a Rex with API revision 57 or later; this server has API revision 50. Upgrade Rex, then update again."
  )
  commit(dir, { ["requires.json"] = requires(57, "1.1") })
  ok, err = Me.check_requirement(dir, "restore")
  assert_eq(ok, false)
  assert_eq(
    err,
    "needs Rex 1.1 or later (API revision 57); this server has API revision 50. Upgrade Rex, then restore again."
  )
  -- A stand-in that gives no reason still leaves one in the message.
  serve(nil, "  ")
  ok, err = Me.check_requirement(dir, "update")
  assert_eq(ok, false)
  assert_eq(
    err,
    "needs Rex 1.1 or later (API revision 57), and this Rex server could not be asked for its API revision: no answer"
  )
  serve(57)
  assert_eq(Me.check_requirement(dir, "update"), true, "57 meets 57")
end)

--- Run `body` with git's answers to object reads replaced: `fake(args)` returns the answer as
--- `{ result, err }`, or nil to let real git answer.
---@param fake fun(args: string[]): table?
---@param body fun()
local function faking(fake, body)
  local real_read = Git.read_objects
  ---@diagnostic disable-next-line: duplicate-set-field -- stands in for git's answers
  Git.read_objects = function(dir, args, literal, max)
    local answer = fake(args)
    if answer == nil then
      return real_read(dir, args, literal, max)
    end
    return answer[1], answer[2]
  end
  local ok, err = pcall(body)
  Git.read_objects = real_read
  if not ok then
    error(err, 0)
  end
end

--- A successful git answer with `stdout`.
---@param stdout any
---@param truncated? boolean
---@return table
local function answered(stdout, truncated)
  return { ok = true, code = 0, stdout = stdout, stderr = "", timed_out = false, truncated = truncated == true }
end

test("a git that can't list the commit's files holds it back, with a reason that says something", function()
  asked = 0
  serve(99)
  -- Not a repository: git fails. A bounded read drops its stderr, so the status says it.
  local plain = Util.join(tmp_root, "not-a-repository")
  Fs.mkdir_p(plain)
  local need, err = Me.requirement(plain)
  assert_eq(need, nil)
  err = tostring(err)
  assert_true(err:find("^git could not list the commit's files: %S") ~= nil, err)
  local ok, full = Me.check_requirement(plain, "update")
  assert_eq(ok, false)
  assert_eq(full, cannot(err))

  -- Git that fails without a word still gets a reason.
  local answers = {
    { { ok = false, code = 128, stdout = "", stderr = " \n", timed_out = false }, nil, "git exited with status 128" },
    { { ok = false, code = 1, stdout = "", stderr = "", timed_out = true }, nil, "it timed out" },
    { nil, nil, "no answer" },
    { nil, "", "no answer" },
    { nil, "could not start git", "could not start git" },
  }
  for _, case in ipairs(answers) do
    faking(function()
      return case
    end, function()
      need, err = Me.requirement(plain)
    end)
    assert_eq(need, nil)
    assert_eq(err, "git could not list the commit's files: " .. case[3], Util.inspect(case))
  end
  assert_eq(asked, 0)
end)

test("only a complete, well-formed listing of the commit's root can say requires.json isn't there", function()
  local dir = repository("listing")
  asked = 0
  serve(99)
  local sha = TestGit.run(dir, { "rev-parse", "HEAD:README" })
  local function entry(name, mode, kind, oid)
    return ("%s %s %s\t%s\0"):format(mode or "100644", kind or "blob", oid or sha, name)
  end
  local unreadable = "git listed the commit's files in a form clutch.rex can't read"
  local listings = {
    -- A git that "succeeds" with nothing to show, which a failed read can turn into.
    { answered(""), "git listed no files in the commit" },
    { answered(nil), "git listed no files in the commit" },
    {
      answered(entry("README") .. entry("lua", "040000", "tree"), true),
      "the list of the commit's files exceeds 65536 bytes",
    },
    { answered(entry("README"):sub(1, -2)), unreadable },
    { answered(entry("README") .. "garbage\0"), unreadable },
    { answered(entry("README", nil, nil, sha:sub(1, 12))), unreadable },
    { answered(entry("README", nil, nil, sha:upper())), unreadable },
    { answered(entry("lua/requires.json")), unreadable },
    { answered(entry("README") .. "\0"), unreadable },
    { answered(entry("requires.json") .. entry("requires.json")), unreadable },
  }
  for _, case in ipairs(listings) do
    local need, err
    faking(function(args)
      return args[1] == "ls-tree" and { case[1] } or nil
    end, function()
      need, err = Me.requirement(dir)
    end)
    assert_eq(need, nil, Util.inspect(case))
    assert_eq(err, case[2], Util.inspect(case))
    local ok, full = Me.check_requirement(dir, "update")
    assert_eq(ok, true, "real git lists README alone, which requires nothing")
    assert_eq(full, nil)
  end
  -- A complete listing without it requires nothing; with it among other entries, it's read.
  local loose = Util.join(tmp_root, "listing-requires.json")
  assert(Fs.write_file(loose, requires(57)))
  local blob = TestGit.run(dir, { "hash-object", "-w", "--no-filters", loose })
  local found = {
    { entry("README") .. entry("lua", "040000", "tree"), nil },
    { entry("README") .. entry("requires.json", nil, nil, blob) .. entry("zzz"), 57 },
  }
  for _, case in ipairs(found) do
    local need, err
    faking(function(args)
      return args[1] == "ls-tree" and { answered(case[1]) } or nil
    end, function()
      need, err = Me.requirement(dir)
    end)
    assert_eq(err, nil)
    assert_eq(need and need.api_revision, case[2], Util.inspect(case))
  end
  assert_eq(asked, 0)
end)

test("a blob that can't be read whole or whose size isn't known holds it back", function()
  local dir = repository("blob")
  commit(dir, { ["requires.json"] = requires(50) })
  asked = 0
  serve(99)
  local text = requires(50)
  local size = { answered(tostring(#text) .. "\n") }
  local timed_out = { ok = false, code = 1, stdout = "", stderr = "", timed_out = true }
  -- Git's answers to `cat-file -s` and `cat-file blob`, each `{ result, err }`; nil asks real git.
  local cases = {
    {
      { { ok = false, code = 128, stdout = "", stderr = "", timed_out = false } },
      nil,
      "git could not tell its size: git exited with status 128",
    },
    { { nil, "could not start git" }, nil, "git could not tell its size: could not start git" },
    { { answered("12x\n") }, nil, "git could not tell its size" },
    { { answered("") }, nil, "git could not tell its size" },
    { { answered("1234567890", true) }, nil, "git could not tell its size" },
    { { answered("4097\n") }, nil, "it exceeds 4096 bytes" },
    { size, { nil, "could not start git" }, "git could not read it: could not start git" },
    { size, { timed_out }, "git could not read it: it timed out" },
    { size, { answered(text, true) }, "git could not read all of it" },
    { size, { answered(text:sub(1, -2)) }, "git could not read all of it" },
    { size, { answered(nil) }, "git could not read all of it" },
  }
  for _, case in ipairs(cases) do
    local need, err
    faking(function(args)
      if args[1] == "cat-file" and args[2] == "-s" then
        return case[1]
      elseif args[1] == "cat-file" and args[2] == "blob" then
        return case[2]
      end
      return nil
    end, function()
      need, err = Me.requirement(dir)
    end)
    assert_eq(need, nil, Util.inspect(case))
    assert_eq(err, case[3], Util.inspect(case))
  end
  -- The answers real git gives are read.
  local need = Me.requirement(dir)
  assert_eq(need and need.api_revision, 50)

  -- A blob the repository doesn't have (a partial clone that never fetched it) is not fetched.
  local oid = TestGit.run(dir, { "rev-parse", "HEAD:requires.json" })
  local loose = Util.join(dir, ".git", "objects", oid:sub(1, 2), oid:sub(3))
  if os.remove(loose) then
    local err
    need, err = Me.requirement(dir)
    assert_eq(need, nil)
    assert_eq(err, "git could not tell its size: git exited with status 128")
  elseif Platform.windows then
    io.stderr:write("        (skipped the missing blob: Windows keeps loose objects read-only)\n")
  else
    error("could not remove the loose object " .. loose)
  end
  assert_eq(asked, 0)
end)

test("only a clutch.rex run asks the server, and only a whole API revision counts", function()
  local saved, saved_flag = rawget(_G, "rex"), Me.asks_server
  local calls = 0
  local function ask(fake, flag)
    _G.rex = fake
    Me.asks_server = flag
    local ok, rev, err = pcall(real_ask)
    _G.rex = saved
    Me.asks_server = saved_flag
    assert_true(ok, tostring(rev))
    return rev, err
  end
  local function call(answer, err)
    return function(method, args)
      calls = calls + 1
      assert_eq(method, "server.version")
      assert_eq(type(args), "table")
      return answer, err
    end
  end
  local rev, err = ask(nil, true)
  assert_true(rev == nil and err:find("not running in Rex", 1, true), tostring(err))
  -- Not a clutch.rex run: an action, whose rex.call may go to another server, a config load, or
  -- a script of someone else's. `rex.args`, which a later Rex may give actions too, changes
  -- nothing.
  rev, err = ask({ call = call({ api_revision = 57 }) }, false)
  assert_true(rev == nil and err:find("rex do", 1, true), tostring(err))
  rev, err = ask({ args = {}, call = call({ api_revision = 57 }) }, false)
  assert_true(rev == nil and err:find("rex do", 1, true), tostring(err))
  assert_eq(calls, 0, "nothing asked outside a clutch.rex run")
  rev, err = ask({ call = call({ api_revision = 57 }) }, true)
  assert_eq(rev, 57, tostring(err))
  rev, err = ask({ call = call(nil, "no client in scope") }, true)
  assert_eq(rev, nil)
  assert_eq(err, "no client in scope")
  rev, err = ask({ call = call(nil, "") }, true)
  assert_eq(rev, nil)
  assert_eq(err, "server.version gave no answer")
  for _, raised in ipairs({ { "blocked", "blocked" }, { "", "server.version failed" } }) do
    rev, err = ask({
      call = function()
        error(raised[1], 0)
      end,
    }, true)
    assert_true(rev == nil and err == raised[2], tostring(err))
  end
  for _, answer in ipairs({ {}, { api_revision = "57" }, { api_revision = 56.5 }, { api_revision = -1 } }) do
    rev, err = ask({ call = call(answer) }, true)
    assert_true(rev == nil and err:find("no API revision", 1, true), Util.inspect(answer) .. ": " .. tostring(err))
  end
end)

test("Script.main leaves asking the server to bin/clutch.lua", function()
  -- bin/clutch.lua sets the flag right before it calls Script.main, and only there: a test or
  -- another script that calls Script.main goes on in the same Lua state after it returns. A real
  -- command, an update after it, and bin/clutch.lua itself under `rex do` are in
  -- tests/self_update_requires_ask_spec.lua.
  local console = Process.has_console
  assert_eq(Me.asks_server, false, "nothing in this file's Lua state set it")
  local code = Script.main({}, { print = function() end })
  Process.has_console = console
  assert_eq(code, 2, "no command prints the usage")
  assert_eq(Me.asks_server, false)
  -- A Windows checkout may end its lines with CRLF.
  local bin = assert(Fs.read_file(Util.join(root_dir, "bin", "clutch.lua"))):gsub("\r\n", "\n")
  assert_true(
    bin:find('require("clutch.manage.me").asks_server = true\nlocal code = Script.main(args)\n', 1, true) ~= nil,
    "bin/clutch.lua sets it right before it calls Script.main"
  )
end)

Me.server_api_revision = real_ask
Fs.rm_rf(tmp_root)

io.stderr:write(string.format("\nResults: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  error("clutch.rex Rex requirement reading test suite failed (" .. tostring(failed) .. " failure(s))", 0)
end
