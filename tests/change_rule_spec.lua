-- The reload rule (decision 19, invariant 4): a run reloads when anything a config load reads
-- changed on disk, whether the operation returned or raised, and whether or not the step
-- succeeded. Covers (review 9): an operation abandoned while it held the lock (as Rex leaves a
-- timed-out action) doesn't make later ones look nested; a forced build that saved a pending
-- record before it lost the lock; a Clean that removed part of a directory and returned a
-- failure; and an Update that rewrote a stale pin under strict_lockfile with HEAD unchanged.
-- Each through the API and through bin/clutch.lua (Script.main): changed=true, one reload.
--
--   tests/run.sh rex tests/change_rule_spec.lua
--   luajit tests/change_rule_spec.lua
--   lua5.4 tests/change_rule_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Builds = require("clutch.manage.builds")
local Config = require("clutch.core.config")
local TestLock = require("helpers.oplock")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Job = require("clutch.manage.job")
local Manage = require("clutch.manage")
local Oplock = require("clutch.manage.oplock")
local Process = require("clutch.core.process")
local Script = require("clutch.script")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("change_rule")
local F = require("helpers.force").new(T)

io.stderr:write("Running clutch.rex reload rule tests in " .. _VERSION .. "...\n")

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

--- Set up `spec` with `opts` as a config load would, and write a config file that does the same
--- for Script.main.
local function setup(base, spec, opts, modules)
  local config = Util.join(base, "script-config", "init.lua")
  Fs.write_file(config, 'require("clutch").setup(' .. serialize(spec) .. ", " .. serialize(opts) .. ")\n")
  T.load(spec, opts, modules or {})
  return config
end

--- Run bin/clutch.lua's main for `cmd`; returns its exit code, the reload count, and the status.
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

--- The change noted for `name` in `list` in `changes`, if any.
local function find(changes, name, list)
  for _, c in ipairs(changes or {}) do
    if c.name == name and c.list == list then
      return c
    end
  end
end

T.test("an operation abandoned while it held the lock doesn't make later ones look nested", function()
  local base = Util.join(T.tmp, "abandon")
  local opts = T.options(base)
  setup(base, {}, opts)
  -- An operation that stops inside the lock and is never resumed, as Rex leaves an action it
  -- stopped at its time limit (it doesn't unwind the Lua stack).
  local co, stopped
  F.patched(Builds, "adopt", function(adopt)
    return function(...)
      if coroutine.running() == co then
        coroutine.yield("stopped")
      end
      return adopt(...)
    end
  end, function()
    co = coroutine.create(function()
      return Manage.clean()
    end)
    local ok, what = coroutine.resume(co)
    stopped = ok and what == "stopped"
    -- GopherLua (Rex) can't yield across a pcall; there tests/action_timeout_spec.lua covers
    -- this with a real action timeout.
    T.assert_true(
      stopped or tostring(what):find("yield across", 1, true),
      "stopped inside the lock: " .. tostring(what)
    )
  end)
  if not stopped then
    io.stderr:write("  SKIP  (this runtime can't yield across pcall)\n")
    return
  end
  TestLock.kill_holder(Oplock.path())
  -- Two independent Cleans, each removing a directory and then failing late.
  for i = 1, 2 do
    local stray = Util.join(opts.root, "stray" .. i)
    Fs.write_file(Util.join(stray, "file.txt"), "x\n")
    local ok, err
    F.patched(Builds, "adopt", function(adopt)
      return function(...)
        if not Fs.exists(stray) then
          error("builds.json: injected write failure", 0)
        end
        return adopt(...)
      end
    end, function()
      ok, err = pcall(Manage.clean)
    end)
    T.assert_true(not ok, "clean " .. i .. " raised")
    T.assert_true(not Fs.exists(stray), "clean " .. i .. " removed its directory")
    T.assert_true(
      find(Git.partially_changed(err), "stray" .. i, "removed"),
      "clean " .. i .. " reports its removal: " .. tostring(err)
    )
  end
end)

for _, mode in ipairs({ "api", "script" }) do
  T.test(mode .. ": a forced build that saved a pending record, then lost the lock, reloads", function()
    local base = Util.join(T.tmp, "pend-" .. mode)
    local name = "pd" .. mode
    local repo = T.make_repo(name, name)
    local opts = T.options(base)
    local spec = { { url = repo.url, name = name, opts = {}, build = "true" } }
    local config = setup(base, spec, opts, { name })
    T.assert_eq(#clutch.install().failed, 0)
    T.assert_eq(Builds.needs_build(Config.plugins[name]), nil, "built and loadable before")
    local saved = false
    local ok, err, code, reloads, last
    F.patched(Builds, "pending", function(pending)
      return function(...)
        local a, b = pending(...)
        saved = a == true
        return a, b
      end
    end, function()
      F.patched(Oplock, "ensure", function(ensure)
        return function()
          if saved then
            error(Oplock.LOST .. " (injected)", 0)
          end
          return ensure()
        end
      end, function()
        if mode == "api" then
          ok, err = pcall(Manage.build, { force = true })
        else
          code, reloads, last = script("build", config, { force = true })
        end
      end)
    end)
    T.assert_true(saved, "the pending record was saved")
    if mode == "api" then
      T.assert_true(not ok, "raised")
      T.assert_true(find(Git.partially_changed(err), name, "held_back"), tostring(err))
    else
      T.assert_eq(code, 1, "failed: " .. tostring(last and last.summary))
      T.assert_eq(last.changed, true, "changed: " .. tostring(last.summary))
      T.assert_eq(reloads, 1, "reloaded once")
      T.assert_true(last.summary:find("held back", 1, true), last.summary)
    end
    T.load(spec, opts, { name })
    T.assert_true(Config.plugins[name]._.needs_build, "the next load holds it back")
  end)

  T.test(mode .. ": a clean that removed part of a directory and returned a failure reloads", function()
    local base = Util.join(T.tmp, "part-" .. mode)
    local opts = T.options(base)
    local config = setup(base, {}, opts)
    local stray = Util.join(opts.root, "stray")
    Fs.write_file(Util.join(stray, "a.txt"), "x\n")
    local locked_dir = Util.join(stray, "z-locked")
    Fs.write_file(Util.join(locked_dir, "b.txt"), "x\n")
    local release
    if require("clutch.core.platform").windows then
      -- Hold the file open without delete sharing while Clean removes its sibling.
      local Win = require("clutch.core.win")
      local argv, env = Win.command(Win.HOLD, { A = Util.join(locked_dir, "b.txt") }, { values = { ID = "busy" } })
      assert(argv and type(env) == "table")
      local line, h = Process.hold(argv, 10, { env = env })
      assert(line == "ok 0" and h)
      release = h.close
    else
      assert(Process.exec({ "chmod", "555", locked_dir }, { timeout = 5 }).ok)
      release = function()
        assert(Process.exec({ "chmod", "755", locked_dir }, { timeout = 5 }).ok)
      end
    end
    local res, code, reloads, last
    local ok, err = pcall(function()
      if mode == "api" then
        res = Manage.clean()
      else
        code, reloads, last = script("clean", config)
      end
    end)
    release()
    T.assert_true(ok, tostring(err))
    T.assert_true(Fs.exists(Util.join(locked_dir, "b.txt")), "the protected file stayed")
    T.assert_true(not Fs.exists(Util.join(stray, "a.txt")), "the rest went")
    if mode == "api" then
      T.assert_eq(#res.removed, 0, Util.inspect(res))
      T.assert_true(res.failed[1] and res.failed[1].partly_removed, Util.inspect(res))
      T.assert_true(res.failed[1].error:find("partly removed", 1, true), res.failed[1].error)
      local c = find(res.changes, "stray", "removed")
      T.assert_true(c and c.partial, "the summary carries the removal: " .. Util.inspect(res.changes))
      T.assert_true(find(Manage.changes(), "stray", "removed"), "so does Manage.changes()")
    else
      T.assert_eq(code, 1, "failed: " .. tostring(last and last.summary))
      T.assert_eq(last.changed, true, "changed: " .. tostring(last.summary))
      T.assert_eq(reloads, 1, "reloaded once")
      T.assert_true(last.summary:find("partly removed", 1, true), last.summary)
    end
    Fs.rm_rf(stray)
  end)

  for _, strict in ipairs({ true, false }) do
    local label = strict and "on" or "off"
    T.test(mode .. ": an update that rewrote a stale pin with HEAD unchanged, strict_lockfile " .. label, function()
      local base = Util.join(T.tmp, "pin-" .. mode .. "-" .. label)
      local name = "pn" .. mode .. label
      local repo = T.make_repo(name, name)
      local old = repo.head()
      local opts = T.options(base, { security = { strict_lockfile = strict } })
      local spec = { { url = repo.url, name = name, opts = {} } }
      local config = setup(base, spec, opts, { name })
      local target = repo.commit("lua/" .. name .. "/x.lua", "return 1\n")
      T.assert_eq(#clutch.install().failed, 0)
      T.assert_eq(Git.head_commit(Config.plugins[name].dir), target)
      -- A valid entry that pins an older commit than the checkout (edited by hand, say).
      local lock = assert(Fs.read_file(opts.lockfile))
      Fs.write_file(opts.lockfile, (lock:gsub(target, old)))
      T.load(spec, opts, { name })
      if strict then
        T.assert_true(_G["__" .. name] == nil, "the strict load refuses it before")
      end
      local res, code, reloads, last
      if mode == "api" then
        res = Manage.update()
        T.assert_eq(#res.failed, 0, Util.inspect(res))
      else
        code, reloads, last = script("update", config)
        T.assert_eq(code, 0, tostring(last and last.summary))
      end
      T.assert_true(Fs.read_file(opts.lockfile):find(target, 1, true), "the pin was rewritten")
      T.assert_eq(Git.head_commit(Config.plugins[name].dir), target, "HEAD didn't move")
      if mode == "api" then
        T.assert_eq(find(res.changes, name, "pinned") ~= nil, strict, Util.inspect(res.changes))
      elseif strict then
        T.assert_eq(last.changed, true, "changed: " .. tostring(last.summary))
        T.assert_eq(reloads, 1, "reloaded once")
        T.assert_true(last.summary:find("pinned", 1, true), last.summary)
      else
        -- A non-strict load doesn't read the lockfile: nothing it reads changed.
        T.assert_eq(last.changed, false, tostring(last.summary))
        T.assert_eq(reloads, 0, "no reload")
      end
      if strict then
        T.load(spec, opts, { name })
        T.assert_true(_G["__" .. name], "a fresh strict load admits it")
      end
    end)
  end
end

--- Run `fn` with the removal of `dir`'s submodule mark failing (the mark stays).
local function mark_sticks(dir, fn)
  local mark = Util.join(dir, ".git", Git.SUBMODULE_MARK)
  F.patched(os, "remove", function(remove)
    return function(path)
      if path == mark then
        return nil, path .. ": Operation not permitted"
      end
      return remove(path)
    end
  end, fn)
  return mark
end

for _, mode in ipairs({ "api", "script" }) do
  for _, raised in ipairs({ false, true }) do
    local how = raised and "raised" or "returned"
    T.test(mode .. ": a refused checkout whose submodule mark stays reloads (" .. how .. ")", function()
      local base = Util.join(T.tmp, "mark-" .. mode .. "-" .. how)
      local name = "mk" .. mode .. how
      local repo = T.make_repo(name, name)
      local opts = T.options(base)
      local spec = { { url = repo.url, name = name, opts = {} } }
      local config = setup(base, spec, opts, { name })
      T.assert_eq(#clutch.install().failed, 0)
      local dir = Config.plugins[name].dir
      local before = Git.head_commit(dir)
      -- Upstream adds a file the checkout already has untracked: git refuses the checkout.
      repo.commit("in-the-way.txt", "upstream\n")
      Fs.write_file(Util.join(dir, "in-the-way.txt"), "mine\n")
      T.load(spec, opts, { name })
      local res, ok, err, code, reloads, last
      local mark = mark_sticks(dir, function()
        F.patched(Git, "exec", function(exec)
          return function(args, o)
            if raised and args[1] == "read-tree" and args[2] == "--dry-run" then
              error(Oplock.LOST .. " (injected)", 0)
            end
            return exec(args, o)
          end
        end, function()
          if mode == "api" then
            ok, res = pcall(Manage.update)
            err = res
          else
            code, reloads, last = script("update", config)
          end
        end)
      end)
      T.assert_true(Fs.present(mark), "the mark stayed")
      T.assert_eq(Git.head_commit(dir), before, "HEAD didn't move")
      T.assert_eq(Fs.read_file(Util.join(dir, "in-the-way.txt")), "mine\n", "no file changed")
      if mode == "api" then
        local changes
        if raised then
          T.assert_true(not ok, "raised")
          changes = Git.partially_changed(err)
          T.assert_true(tostring(err):find("submodule mark could not be removed", 1, true), tostring(err))
        else
          T.assert_true(ok, tostring(err))
          changes = res.changes
          T.assert_true(res.failed[1].error:find("submodule mark could not be removed", 1, true), res.failed[1].error)
          T.assert_eq(#res.updated, 0, "not reported as updated: " .. Util.inspect(res))
        end
        local c = find(changes, name, "marked")
        T.assert_true(c and not c.partial, "noted as held back, not as changed files: " .. Util.inspect(changes))
      else
        T.assert_eq(code, 1, "failed: " .. tostring(last and last.summary))
        T.assert_eq(last.changed, true, "changed: " .. tostring(last.summary))
        T.assert_eq(reloads, 1, "reloaded once")
        T.assert_true(last.summary:find("submodule mark", 1, true), last.summary)
        T.assert_true(not last.summary:find("partly changed", 1, true), last.summary)
      end
      T.load(spec, opts, { name })
      T.assert_eq(Config.plugins[name]._.held_back, Git.SUBMODULES_INCOMPLETE, "the next load holds it back")
    end)
  end
end

T.finish()
