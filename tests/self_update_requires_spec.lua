-- Tests for holding back a clutch.rex update or restore whose new version needs a newer Rex
-- (`requires.json`, `Me.check_requirement`, docs/decisions.md 44).
--
--   tests/run.sh rex tests/self_update_requires_spec.lua
--   luajit tests/self_update_requires_spec.lua
--   lua5.4 tests/self_update_requires_spec.lua
--
-- A fake clutch.rex checkout stands in for the real one (tests/helpers/me_fixture.lua). The
-- server's API revision comes from a stand-in for `Me.server_api_revision`. Reading
-- `requires.json` and asking the server, without an update, are in
-- tests/self_update_requires_read_spec.lua. Which runs ask the server, with the real
-- `Me.server_api_revision`, is in tests/self_update_requires_ask_spec.lua.

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fixture = require("helpers.me_fixture")
local Fs = require("clutch.core.fs")
local Lock = require("clutch.manage.lock")
local Me = require("clutch.manage.me")
local Oplock = require("clutch.manage.oplock")
local Script = require("clutch.script")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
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

local function names(list)
  local out = {}
  for _, item in ipairs(list or {}) do
    out[#out + 1] = type(item) == "table" and item.name or item
  end
  return table.concat(out, ",")
end

math.randomseed(os.time() + math.floor((os.clock() * 1000000) % 1000000))
local tmp_root = require("helpers.tmp").root("self_update_requires")
Fs.mkdir_p(tmp_root)
local fx = Fixture.new(tmp_root)
local real_me = Config.me
local real_ask = Me.server_api_revision
local real_requirement = Me.requirement

-- The fake clutch.rex upstream; its repo name makes `{ url }` a spec for clutch.rex itself.
local up = fx.upstream("clutch.rex")
local seq = 0

--- Commit `files` (path to content, or false to remove it) to the upstream, with a change to
--- lua/marker.lua so every commit has one. Returns the new commit.
---@param files table<string, string|false>
---@return string
local function commit(files)
  seq = seq + 1
  files["lua/marker.lua"] = ("return 'change %d'\n"):format(seq)
  -- Removals first: a file and a directory may trade places.
  for rel, content in pairs(files) do
    if content == false then
      TestGit.run(up.work, { "rm", "-q", "-r", "--", rel })
    end
  end
  for rel, content in pairs(files) do
    if content then
      Fs.mkdir_p(Util.dirname(Util.join(up.work, rel)))
      assert(Fs.write_file(Util.join(up.work, rel), content))
      TestGit.run(up.work, { "add", "--", rel })
    end
  end
  TestGit.run(up.work, { "commit", "-q", "-m", "change " .. seq })
  return TestGit.run(up.work, { "rev-parse", "HEAD" })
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

-- How often the server was asked, and how often a checkout's requirement was read.
local asked, read = 0, 0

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

-- Runs on the staged checkout before its requirement is read, when a test sets it.
---@type fun(dir: string)?
local before_read = nil

-- Count the reads of a checkout's requirement, so a test can tell that the check ran at all.
---@diagnostic disable-next-line: duplicate-set-field -- counts calls, then does the real read
Me.requirement = function(dir)
  read = read + 1
  if before_read then
    before_read(dir)
  end
  return real_requirement(dir)
end

--- Staging and swap directories left in the plugin root.
local function leftovers(root)
  local out = {}
  for _, e in ipairs(Fs.list_dir(root)) do
    if e.name:sub(1, 9) == ".staging-" or e.name:sub(1, 5) == ".old-" then
      out[#out + 1] = e.name
    end
  end
  return out
end

--- A clutch.rex installation at the upstream's tip, with a lockfile that pins it there. Leaves
--- the server stand-in refusing to answer and both counters at 0.
---@param label string
---@return table opts
---@return string me_dir
local function install(label)
  local opts = fx.options(Util.join(tmp_root, label))
  local me_dir = fx.clone(up.url, Util.join(opts.root, "clutch.rex"))
  Config.me = me_dir
  clutch.setup({ { up.url } }, opts)
  assert(Lock.update())
  assert_eq(fx.read_lock(opts)["clutch.rex"].commit, fx.head(me_dir))
  serve(nil, "the server must not be asked here")
  asked, read = 0, 0
  return opts, me_dir
end

--- Run `op` and check that it held clutch.rex back with `message`: the live checkout and the
--- lockfile are as they were and no staging directory is left.
---@param op fun(): table
---@param opts table
---@param me_dir string
---@param message string the whole message, or the part of it after `prefix:`
---@return table summary
local function assert_held(op, opts, me_dir, message)
  local head, lock = fx.head(me_dir), Fs.read_file(opts.lockfile)
  local res = op()
  assert_eq(names(res.failed), "clutch.rex", Util.inspect(res))
  assert_eq(#(res.updated or res.restored), 0, Util.inspect(res))
  local err = res.failed[1].error
  if message:sub(1, 7) == "prefix:" then
    assert_eq(err:sub(1, #message - 7), message:sub(8))
  else
    assert_eq(err, message)
  end
  assert_eq(fx.head(me_dir), head, "the live checkout stays where it was")
  assert_eq(Fs.read_file(opts.lockfile), lock, "the lockfile is unchanged")
  assert_eq(#leftovers(opts.root), 0, Util.inspect(leftovers(opts.root)))
  return res
end

io.stderr:write("Running clutch.rex Rex requirement tests in " .. _VERSION .. "...\n")

test("an update without requires.json goes through and asks the server nothing", function()
  local opts, me_dir = install("plain")
  local tip = commit({})
  serve(nil, "the server must not be asked without requires.json")
  local res = clutch.update()
  assert_eq(#res.failed, 0, Util.inspect(res.failed))
  assert_eq(names(res.updated), "clutch.rex")
  assert_eq(fx.head(me_dir), tip)
  assert_eq(fx.read_lock(opts)["clutch.rex"].commit, tip)
  assert_eq(read, 1, "the staged checkout's requirement was read")
  assert_eq(asked, 0, "nothing declared, nothing asked")
end)

test("an unmet or unknown requirement is held back until a later commit lowers or drops it", function()
  local opts, me_dir = install("unmet")
  local met = commit({ ["requires.json"] = requires(50, "1.1") })
  serve(50)
  local res = clutch.update()
  assert_eq(#res.failed, 0, Util.inspect(res.failed))
  assert_eq(fx.head(me_dir), met, "API revision 50 meets 50")
  assert_eq(asked, 1)

  commit({ ["requires.json"] = requires(57, "1.1") })
  asked = 0
  res = assert_held(
    clutch.update,
    opts,
    me_dir,
    "needs Rex 1.1 or later (API revision 57); this server has API revision 50. Upgrade Rex, then update again."
  )
  assert_eq(asked, 1)
  assert_true(Script.failed("update", res), "a held-back update fails the run")
  local text = Script.format("update", res)
  assert_true(text:find("FAILED     clutch.rex: needs Rex 1.1 or later", 1, true), text)

  -- A server that can't say its API revision holds the update back too.
  serve(nil, "no answer")
  assert_held(
    clutch.update,
    opts,
    me_dir,
    "needs Rex 1.1 or later (API revision 57), and this Rex server could not be asked for its API revision: no answer"
  )

  -- A later commit that lowers the requirement to what the server has goes through, and so does
  -- one that drops it, without asking the server.
  serve(50)
  local lowered = commit({ ["requires.json"] = requires(50, "1.0.2") })
  asked = 0
  res = clutch.update()
  assert_eq(#res.failed, 0, Util.inspect(res.failed))
  assert_eq(fx.head(me_dir), lowered)
  assert_eq(fx.read_lock(opts)["clutch.rex"].commit, lowered)
  assert_eq(asked, 1)
  local dropped = commit({ ["requires.json"] = false })
  serve(nil, "the server must not be asked without requires.json")
  asked = 0
  res = clutch.update()
  assert_eq(#res.failed, 0, Util.inspect(res.failed))
  assert_eq(fx.head(me_dir), dropped)
  assert_eq(asked, 0)

  -- Pinning clutch.rex stops the update, and with it the message, before anything is staged.
  commit({ ["requires.json"] = requires(57, "1.1") })
  clutch.setup({ { up.url, pin = true } }, opts)
  asked, read = 0, 0
  res = clutch.update()
  assert_eq(#res.failed, 0, Util.inspect(res.failed))
  assert_eq(names(res.pinned), "clutch.rex")
  assert_eq(fx.head(me_dir), dropped)
  assert_eq(asked + read, 0)
  commit({ ["requires.json"] = false })
end)

test("an update whose requires.json can't be used is held back", function()
  local opts, me_dir = install("bad")
  serve(99)
  commit({ ["requires.json"] = ('{ "rex": { "api_revision": 50 } }' .. (" "):rep(5000)) })
  assert_held(
    clutch.update,
    opts,
    me_dir,
    "requires.json in the new version cannot be read (it exceeds 4096 bytes), so it is not known which Rex it needs"
  )
  assert_eq(asked, 0, "a file that can't be used never reaches the server")
  commit({ ["requires.json"] = false })
end)

test("the staged commit's requires.json holds an update back, whatever the staged files say", function()
  local opts, me_dir = install("committed")
  commit({ ["requires.json"] = requires(57, "1.1") })
  serve(50)
  local held =
    "needs Rex 1.1 or later (API revision 57); this server has API revision 50. Upgrade Rex, then update again."
  -- What a checkout filter or attribute can do to the staged file: say less than the commit, or
  -- leave it out.
  local changes = {
    function(dir)
      assert(Fs.write_file(Util.join(dir, "requires.json"), requires(50, "1.0.2")))
    end,
    function(dir)
      assert(os.remove(Util.join(dir, "requires.json")))
    end,
  }
  for _, change in ipairs(changes) do
    local changed = false
    before_read = function(dir)
      change(dir)
      changed = true
    end
    asked = 0
    local ok, err = pcall(assert_held, clutch.update, opts, me_dir, held)
    before_read = nil
    assert_true(ok, tostring(err))
    assert_true(changed, "the staged checkout was changed before the read")
    assert_eq(asked, 1, "the commit's requirement was compared with the server's")
  end
  commit({ ["requires.json"] = false })
end)

test("a restore to a commit whose requirement isn't met is held back, pinned or not", function()
  local opts, me_dir = install("restore")
  local first = fx.head(me_dir)
  local needs = commit({ ["requires.json"] = requires(57, "1.1") })
  -- The lockfile pins the later commit, which needs API revision 57, on a server with 50.
  local text = assert(Fs.read_file(opts.lockfile))
  local at, to = text:find(first, 1, true)
  assert(Fs.write_file(opts.lockfile, text:sub(1, at - 1) .. needs .. text:sub(to + 1)))
  serve(50)
  local held =
    "needs Rex 1.1 or later (API revision 57); this server has API revision 50. Upgrade Rex, then restore again."
  local res = assert_held(clutch.restore, opts, me_dir, held)
  assert_true(Script.failed("restore", res))
  assert_eq(fx.head(me_dir), first)
  assert_eq(asked, 1)
  -- Restore puts clutch.rex at the lockfile's commit whatever `pin` says, so pinning it doesn't
  -- stop the message there (docs/operations.md, Updating clutch.rex).
  clutch.setup({ { up.url, pin = true } }, opts)
  assert_held(clutch.restore, opts, me_dir, held)
  clutch.setup({ { up.url } }, opts)
  serve(57)
  res = clutch.restore()
  assert_eq(#res.failed, 0, Util.inspect(res.failed))
  assert_eq(names(res.restored), "clutch.rex")
  assert_eq(fx.head(me_dir), needs)
  commit({ ["requires.json"] = false })
end)

test("a run that lost the lock stops before it removes a held-back staging directory", function()
  local opts, me_dir = install("lost")
  commit({ ["requires.json"] = requires(57, "1.1") })
  -- The lock is lost while the server is asked, after staging and before the removal.
  local lost = false
  ---@diagnostic disable-next-line: duplicate-set-field -- loses the lock, then answers
  Me.server_api_revision = function()
    lost = true
    return 50, nil
  end
  local real_ensure = Oplock.ensure
  ---@diagnostic disable-next-line: duplicate-set-field -- the lock is lost once `lost` is set
  Oplock.ensure = function()
    if lost then
      error(Oplock.LOST .. " (injected)", 0)
    end
    return real_ensure()
  end
  local head = fx.head(me_dir)
  local ok, err = pcall(clutch.update)
  Oplock.ensure = real_ensure
  assert_true(lost, "the server was asked")
  assert_true(not ok, "the update raised")
  assert_true(tostring(err):find(Oplock.LOST, 1, true), tostring(err))
  assert_eq(fx.head(me_dir), head, "the live checkout stays where it was")
  local left = leftovers(opts.root)
  assert_eq(#left, 1, Util.inspect(left))
  assert_eq(left[1]:sub(1, 9), ".staging-", "the staging directory is left for the next run's sweep")
  commit({ ["requires.json"] = false })
end)

test("a held-back update says when its staged copy could not be removed", function()
  local opts, me_dir = install("stuck")
  commit({ ["requires.json"] = requires(57, "1.1") })
  serve(50)
  -- Every held-back update stages a clone, so one that stays behind has to show.
  local real_rm = Fs.rm_rf
  local refused
  ---@diagnostic disable-next-line: duplicate-set-field -- refuses to remove a staging directory
  Fs.rm_rf = function(path)
    if path:match("[/\\]%.staging%-[^/\\]*$") then
      refused = path
      return false, "injected removal failure"
    end
    return real_rm(path)
  end
  local head = fx.head(me_dir)
  local ok, res = pcall(clutch.update)
  Fs.rm_rf = real_rm
  assert_true(ok, tostring(res))
  assert_eq(names(res.failed), "clutch.rex", Util.inspect(res))
  assert_true(refused, "the removal was tried")
  assert_eq(
    res.failed[1].error,
    "needs Rex 1.1 or later (API revision 57); this server has API revision 50. Upgrade Rex, then update again."
      .. " (the staged copy "
      .. tostring(refused)
      .. " could not be removed: injected removal failure)"
  )
  assert_eq(fx.head(me_dir), head, "the live checkout stays where it was")
  assert_eq(#leftovers(opts.root), 1, Util.inspect(leftovers(opts.root)))
  -- The next run sweeps it before it stages again.
  commit({ ["requires.json"] = false })
  res = clutch.update()
  assert_eq(#res.failed, 0, Util.inspect(res.failed))
  assert_eq(#leftovers(opts.root), 0, Util.inspect(leftovers(opts.root)))
end)

Me.server_api_revision = real_ask
Me.requirement = real_requirement
Config.me = real_me
Fs.rm_rf(tmp_root)

io.stderr:write(string.format("\nResults: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  error("clutch.rex Rex requirement test suite failed (" .. tostring(failed) .. " failure(s))", 0)
end
