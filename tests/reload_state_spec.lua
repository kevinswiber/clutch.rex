-- The reload decision is structural (review 10, decision 19 invariant 4): the state a config
-- load reads is compared from disk before and after each operation, and steps that can write a
-- plugin's files are noted before they start. So a cleanup that fails, a write with no note, or
-- a stale in-memory cache can't make a run skip the reload, and a run that changes nothing still
-- doesn't reload. Each case through the API and through bin/clutch.lua (Script.main).
--
--   tests/run.sh rex tests/reload_state_spec.lua
--   luajit tests/reload_state_spec.lua
--   lua5.4 tests/reload_state_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Builds = require("clutch.manage.builds")
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Job = require("clutch.manage.job")
local Manage = require("clutch.manage")
local Script = require("clutch.script")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("reload_state")
local F = require("helpers.force").new(T)

io.stderr:write("Running clutch.rex structural reload tests in " .. _VERSION .. "...\n")

local function serialize(v)
  if type(v) == "table" then
    local keys = {}
    for k in pairs(v) do
      keys[#keys + 1] = k
    end
    table.sort(keys, function(a, b)
      return tostring(a) < tostring(b)
    end)
    local parts = {}
    for _, k in ipairs(keys) do
      parts[#parts + 1] = "[" .. serialize(k) .. "] = " .. serialize(v[k])
    end
    return "{ " .. table.concat(parts, ", ") .. " }"
  elseif type(v) == "string" then
    return ("%q"):format(v)
  end
  return tostring(v)
end

local function setup(base, spec, opts, modules)
  local config = Util.join(base, "script-config", "init.lua")
  Fs.write_file(config, 'require("clutch").setup(' .. serialize(spec) .. ", " .. serialize(opts) .. ")\n")
  T.load(spec, opts, modules or {})
  return config
end

local function script(cmd, config, args)
  local script_args = { cmd = cmd, config = config }
  for k, v in pairs(args or {}) do
    script_args[k] = v
  end
  local reloads = 0
  local code = Script.main(script_args, {
    print = function() end,
    reload = function()
      reloads = reloads + 1
      return { reloaded = true }
    end,
  })
  return code, reloads, Job.last()
end

--- The first change for `name` (in `list`, when given).
local function find(changes, name, list)
  for _, c in ipairs(changes or {}) do
    if c.name == name and (list == nil or c.list == list) then
      return c
    end
  end
end

--- Assert a Script.main run reloaded exactly once and says it changed something.
local function assert_reloaded(_, reloads, last, label)
  T.assert_eq(last.changed, true, label .. ": changed: " .. tostring(last.summary))
  T.assert_eq(reloads, 1, label .. ": reloaded once")
end

for _, mode in ipairs({ "api", "script" }) do
  T.test(mode .. ": a forced checkout refused on an untracked file whose journal stays reloads (a)", function()
    local base = Util.join(T.tmp, "journal-" .. mode)
    local name = "jr" .. mode
    local repo = T.make_repo(name, name)
    local opts = T.options(base)
    local spec = { { url = repo.url, name = name, opts = {} } }
    local config = setup(base, spec, opts, { name })
    T.assert_eq(#clutch.install().failed, 0)
    local dir = Config.plugins[name].dir
    local head = Git.head_commit(dir)
    -- A tracked edit (so the update must discard) and an untracked file the target adds.
    Fs.write_file(Util.join(dir, "lua", name, "init.lua"), "return { setup = function() end, edited = true }\n")
    repo.commit("collide.txt", "upstream\n")
    Fs.write_file(Util.join(dir, "collide.txt"), "mine\n")
    T.load(spec, opts, { name })
    local record = Util.join(dir, ".git", Git.DISCARD_RECORD)
    local res, code, reloads, last
    F.patched(os, "remove", function(remove)
      return function(path)
        if path == record then
          return nil, path .. ": Operation not permitted"
        end
        return remove(path)
      end
    end, function()
      if mode == "api" then
        res = Manage.update({ force = true })
      else
        code, reloads, last = script("update", config, { force = true })
      end
    end)
    T.assert_eq(Fs.read_file(Util.join(dir, "collide.txt")), "mine\n", "the user's file survived")
    T.assert_eq(Git.head_commit(dir), head, "HEAD didn't move")
    T.assert_true(Fs.present(record), "the journal stayed")
    if mode == "api" then
      T.assert_true(#res.failed > 0, Util.inspect(res))
      T.assert_true(find(res.changes, name, "state"), "a state difference: " .. Util.inspect(res.changes))
    else
      T.assert_eq(code, 1)
      assert_reloaded(code, reloads, last, "journal")
    end
    T.load(spec, opts, { name })
    T.assert_eq(Config.plugins[name]._.held_back, Git.DISCARD_INCOMPLETE, "the next load holds it back")
  end)

  T.test(mode .. ": a strict pin write that failed, then a retry, reloads (b)", function()
    local base = Util.join(T.tmp, "pinretry-" .. mode)
    local name = "pr" .. mode
    local repo = T.make_repo(name, name)
    local old = repo.head()
    local opts = T.options(base, { security = { strict_lockfile = true } })
    local spec = { { url = repo.url, name = name, opts = {} } }
    local config = setup(base, spec, opts, { name })
    local target = repo.commit("lua/" .. name .. "/x.lua", "return 1\n")
    T.assert_eq(#clutch.install().failed, 0)
    local stale = (Fs.read_file(opts.lockfile):gsub(target, old))
    Fs.write_file(opts.lockfile, stale)
    T.load(spec, opts, { name })
    -- The first attempt can't write the lockfile.
    local write_file = Fs.write_file
    local first, reloads1, last1
    F.patched(Fs, "write_file", function()
      return function(path, ...)
        if path == opts.lockfile then
          return false, "injected write failure"
        end
        return write_file(path, ...)
      end
    end, function()
      if mode == "api" then
        first = Manage.update()
      else
        reloads1, last1 = select(2, script("update", config))
      end
    end)
    T.assert_eq(Fs.read_file(opts.lockfile), stale, "nothing written")
    if mode == "api" then
      T.assert_true(first.lock_error, Util.inspect(first))
      T.assert_eq(#first.changes, 0, "nothing changed on disk: " .. Util.inspect(first.changes))
      -- The cache matches the file after the failed write (lock.lua's own fix).
      T.assert_eq(require("clutch.manage.lock").get(name).commit, old, "the cached pin is the file's")
    else
      T.assert_eq(last1.changed, false, tostring(last1.summary))
      T.assert_eq(reloads1, 0)
    end
    -- The retry, in the same Lua state.
    local res, code, reloads, last
    if mode == "api" then
      res = Manage.update()
      T.assert_eq(res.lock_error, nil, Util.inspect(res))
      T.assert_true(find(res.changes, name), "the retry reports the pin: " .. Util.inspect(res.changes))
    else
      code, reloads, last = script("update", config)
      T.assert_eq(code, 0, tostring(last.summary))
      assert_reloaded(code, reloads, last, "retry")
    end
    T.assert_true(Fs.read_file(opts.lockfile):find(target, 1, true), "the pin was repaired")
  end)

  T.test(mode .. ": a failed build of a local plugin without .git that wrote a module reloads (c)", function()
    local base = Util.join(T.tmp, "local-" .. mode)
    local name = "lp" .. mode
    local dir = Util.join(base, "src", name)
    Fs.write_file(Util.join(dir, "lua", name, "init.lua"), "return { setup = function() end }\n")
    local opts = T.options(base)
    local spec =
      { { dir = dir, name = name, opts = {}, build = "echo 'return 2' > lua/" .. name .. "/gen.lua; exit 3" } }
    local config = setup(base, spec, opts, { name })
    local res, code, reloads, last
    if mode == "api" then
      res = Manage.build({ plugins = { name } })
      T.assert_true(#res.failed > 0, Util.inspect(res))
      T.assert_true(find(res.changes, name, "attempted"), "the build was noted: " .. Util.inspect(res.changes))
    else
      code, reloads, last = script("build", config, { plugin = name })
      T.assert_eq(code, 1, tostring(last.summary))
      assert_reloaded(code, reloads, last, "local build")
      T.assert_true(last.summary:find("files may have changed", 1, true), last.summary)
    end
    T.assert_eq(Fs.read_file(Util.join(dir, "lua", name, "gen.lua")), "return 2\n", "the module was written")
  end)

  T.test(mode .. ": a hold-back change on disk with no note still reloads (structural)", function()
    local base = Util.join(T.tmp, "unnoted-" .. mode)
    local name = "un" .. mode
    local repo = T.make_repo(name, name)
    local opts = T.options(base)
    local spec = { { url = repo.url, name = name, opts = {} } }
    local config = setup(base, spec, opts, { name })
    T.assert_eq(#clutch.install().failed, 0)
    local dir = Config.plugins[name].dir
    T.load(spec, opts, { name })
    -- A step that writes the submodule mark and notes nothing (a test hook inside the operation).
    local res, code, reloads, last
    F.patched(Builds, "adopt", function(adopt)
      return function(...)
        Fs.write_file(Util.join(dir, ".git", Git.SUBMODULE_MARK), "hook\n")
        return adopt(...)
      end
    end, function()
      -- A Clean with nothing to remove: no step of it looks at the mark, or notes anything.
      if mode == "api" then
        res = Manage.clean()
      else
        code, reloads, last = script("clean", config)
      end
    end)
    if mode == "api" then
      local c = find(res.changes, name, "state")
      T.assert_true(c and c.what:find("held back", 1, true), Util.inspect(res.changes))
    else
      assert_reloaded(code, reloads, last, "unnoted")
    end
    T.load(spec, opts, { name })
    T.assert_eq(Config.plugins[name]._.held_back, Git.SUBMODULES_INCOMPLETE)
  end)

  T.test(mode .. ": an update, a clean, and a build with nothing to do don't reload", function()
    local base = Util.join(T.tmp, "noop-" .. mode)
    local name = "no" .. mode
    local repo = T.make_repo(name, name)
    local opts = T.options(base, { security = { strict_lockfile = true } })
    local spec = { { url = repo.url, name = name, opts = {}, build = "true" } }
    local config = setup(base, spec, opts, { name })
    T.assert_eq(#clutch.install().failed, 0)
    T.load(spec, opts, { name })
    for _, cmd in ipairs({ "update", "clean", "build" }) do
      if mode == "api" then
        local res = Manage[cmd]()
        T.assert_eq(#(res.failed or {}), 0, cmd .. ": " .. Util.inspect(res))
        T.assert_eq(#res.changes, 0, cmd .. " reports no change: " .. Util.inspect(res.changes))
      else
        local code, reloads, last = script(cmd, config)
        T.assert_eq(code, 0, cmd .. ": " .. tostring(last.summary))
        T.assert_eq(last.changed, false, cmd .. ": " .. tostring(last.summary))
        T.assert_eq(reloads, 0, cmd .. " doesn't reload")
      end
    end
  end)
end

T.test("a rejected selection cannot trigger a reload on an unreadable build record", function()
  local base = Util.join(T.tmp, "rejected")
  local config = setup(base, { { name = "known", virtual = true } }, T.options(base))
  local guard = Util.join(Job.dir(), "install-missing")
  local previous = "0\nprevious\n"
  assert(Fs.write_file(guard, previous))
  assert(Fs.write_file(Builds.path(), ""))

  local code, reloads, last = script("sync", config, { plugin = "known,typo" })
  T.assert_eq(code, 1)
  T.assert_true(last.summary:find("typo", 1, true), last.summary)
  T.assert_eq(reloads, 0, "no operation started")
  T.assert_eq(last.changed, false)
  T.assert_eq(#Manage.changes(), 0)
  T.assert_eq(Fs.read_file(guard), previous, "the failed selection was not an install attempt")
  T.assert_eq(Fs.read_file(Builds.path()), "")
end)

T.test("an unreadable build record survives Clean and a fresh config load", function()
  local base, name = Util.join(T.tmp, "record-read"), "records"
  local repo = T.make_repo(name, name)
  local opts = T.options(base)
  local spec = { { url = repo.url, name = name, opts = {}, build = "true" } }
  local config = setup(base, spec, opts, { name })
  T.assert_eq(#clutch.install().failed, 0)
  local plugin = Config.plugins[name]
  assert(Builds.pending(plugin, Git.head_commit(plugin.dir)))
  local path = Builds.path()
  local before = assert(Fs.read_file(path))
  F.patched(Fs, "read_all", function(read)
    return function(file)
      if file == path then
        return nil, "injected read failure", false
      end
      return read(file)
    end
  end, function()
    T.load(spec, opts, { name })
    T.assert_true(Config.plugins[name]._.held_back)
    local code, reloads, last = script("clean", config)
    T.assert_eq(code, 1)
    T.assert_true(last.summary:find("build records", 1, true), last.summary)
    assert_reloaded(code, reloads, last, "unreadable records")
  end)
  T.assert_eq(Fs.read_file(path), before)
  Fs.write_file(path, "")
  local code, reloads, last = script("clean", config)
  T.assert_eq(code, 1, "a truncated file is a read error")
  local _, mentions = last.summary:gsub("Could not read build records", "")
  T.assert_eq(mentions, 1, last.summary)
  T.assert_true(last.summary:find("Restore read access or a valid backup", 1, true), last.summary)
  T.assert_true(not last.summary:find("state.lua:", 1, true), last.summary)
  T.assert_true(not last.summary:find("could not read the state", 1, true), last.summary)
  assert_reloaded(code, reloads, last, "truncated records")
  T.assert_eq(Fs.read_file(path), "", "the failed operation preserved the file")
  Fs.write_file(path, before)
  T.load(spec, opts, { name })
  T.assert_true(Config.plugins[name]._.held_back, "the pending record survived")
end)

T.test("a strict update replacing an empty lockfile reloads for the new pin", function()
  local base, name = Util.join(T.tmp, "empty-pins"), "emptypins"
  local repo = T.make_repo(name, name)
  local opts = T.options(base, { security = { strict_lockfile = true } })
  local spec = { { name = name, url = repo.url } }
  local config = setup(base, spec, opts, { name })
  T.assert_eq(#clutch.install().failed, 0)
  Fs.write_file(opts.lockfile, "  \n")
  local code, reloads, last = script("update", config)
  T.assert_eq(code, 0, last.summary)
  assert_reloaded(code, reloads, last, "new pin")
  T.assert_true(last.summary:find("pin", 1, true), last.summary)
  T.assert_true(not last.summary:find("could not read the state", 1, true), last.summary)
end)

T.finish()
