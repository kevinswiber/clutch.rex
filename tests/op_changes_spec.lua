-- An operation that raises (here: it loses the operation lock) after it changed checkouts still
-- reports them: the raised error carries every change the operation made before it, for
-- install, update, restore, sync, and clutch.rex's own swap (Git.partially_changed), so the
-- background script can record them and reload.
--
--   tests/run.sh rex tests/op_changes_spec.lua
--   luajit tests/op_changes_spec.lua
--   lua5.4 tests/op_changes_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fixture = require("helpers.me_fixture")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Oplock = require("clutch.manage.oplock")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("op_changes")
local F = require("helpers.force").new(T)

io.stderr:write("Running clutch.rex operation change tests in " .. _VERSION .. "...\n")

--- Run `op(opts)` with the operation lock lost as soon as `tbl[key]` first returns; it must
--- raise. Returns the changes the error carries, by name.
local function lose_after(tbl, key, op, opts)
  local lost = false
  local ok, err
  F.patched(tbl, key, function(orig)
    return function(...)
      local r = { orig(...) }
      lost = true
      ---@diagnostic disable-next-line: deprecated -- Lua 5.1 has only `unpack`
      return (table.unpack or unpack)(r, 1, 4)
    end
  end, function()
    F.patched(Oplock, "ensure", function(ensure)
      return function()
        if lost then
          error(Oplock.LOST .. " (injected)", 0)
        end
        return ensure()
      end
    end, function()
      ok, err = pcall(op, opts)
    end)
  end)
  T.assert_true(lost, "the injection point was reached")
  T.assert_true(not ok, "the operation raised")
  T.assert_true(tostring(err):find(Oplock.LOST, 1, true), tostring(err))
  -- What each checkout became: entries for an attempted step or a state difference (review 10)
  -- come with them, and are left out here.
  local by = {}
  for _, c in ipairs(Git.partially_changed(err) or {}) do
    if c.list ~= "attempted" and c.list ~= "state" then
      by[c.name] = c
    end
  end
  return by, err
end

T.test("an update that loses the lock after a checkout reports that plugin", function()
  local repo, dir = F.installed("ua")
  local target = repo.commit("x.txt", "x\n")
  local by, err = lose_after(Git, "checkout", clutch.update)
  T.assert_eq(Git.head_commit(dir), target, "HEAD moved")
  T.assert_true(by.ua, "reported: " .. tostring(err))
  T.assert_eq(by.ua.list, "updated")
  T.assert_eq(by.ua.partial, false)
end)

T.test("a forced update whose publish failed, then lost the lock, reports a partial change", function()
  local repo, dir, file = F.installed("up")
  repo.commit("x.txt", "x\n")
  Fs.write_file(file, "return 'edit'\n")
  local by
  F.patched(os, "rename", function(rename)
    return function(from, to)
      if F.private_index(dir, from) then
        return nil, "injected failure"
      end
      return rename(from, to)
    end
  end, function()
    by = lose_after(Git, "checkout", clutch.update, { force = true })
  end)
  T.assert_true(by.up and by.up.partial, "reported as partly changed: " .. Util.inspect(by))
  T.assert_eq(Git.incomplete_reason(Config.plugins.up), Git.DISCARD_INCOMPLETE)
end)

T.test("an install that loses the lock after moving a plugin into place reports it", function()
  local repo = T.make_repo("ia", "ia")
  local opts = T.options(Util.join(T.tmp, "ia"))
  T.load({ { url = repo.url, name = "ia", opts = {} } }, opts, { "ia" })
  local by = lose_after(Fs, "rename_noreplace", clutch.install)
  T.assert_true(Fs.exists(Util.join(Config.plugins.ia.dir, ".git")), "installed")
  T.assert_true(by.ia and by.ia.list == "installed", Util.inspect(by))
end)

T.test("a restore that fails to save its results after a checkout reports that plugin", function()
  local repo, dir = F.installed("ra")
  local opts = Config.options
  local locked = assert(Fs.read_file(opts.lockfile))
  local first = Git.head_commit(dir)
  repo.commit("x.txt", "x\n")
  T.assert_eq(#clutch.update().failed, 0)
  Fs.write_file(opts.lockfile, locked)
  -- Nothing after the checkout checks the lock, but saving the results afterwards can fail.
  local Builds = require("clutch.manage.builds")
  local ok, err
  F.patched(Builds, "adopt", function(adopt)
    return function(...)
      if Git.head_commit(dir) == first then
        error("builds.json: injected write failure", 0)
      end
      return adopt(...)
    end
  end, function()
    ok, err = pcall(clutch.restore)
  end)
  T.assert_true(not ok, "raised")
  T.assert_eq(Git.head_commit(dir), first)
  local restored
  for _, c in ipairs(Git.partially_changed(err) or {}) do
    if c.name == "ra" and c.list == "restored" then
      restored = c
    end
  end
  T.assert_true(restored, tostring(err))
end)

T.test("a sync that loses the lock after a checkout reports that plugin", function()
  local repo, dir = F.installed("sa")
  local target = repo.commit("x.txt", "x\n")
  local by = lose_after(Git, "checkout", clutch.sync)
  T.assert_eq(Git.head_commit(dir), target)
  T.assert_true(by.sa and by.sa.list == "updated", Util.inspect(by))
end)

T.test("a self-update that loses the lock after the swap reports clutch.rex", function()
  local fx = Fixture.new(Util.join(T.tmp, "me"))
  local up = fx.upstream("clutch.rex")
  local opts = fx.options(Util.join(T.tmp, "me", "life"))
  local real_me = Config.me
  local me_dir = fx.clone(up.url, Util.join(opts.root, "clutch.rex"))
  Config.me = me_dir
  local ok, err = pcall(function()
    clutch.setup({ { up.url } }, opts)
    local second = up.commit("return 2\n", "second")
    local by = lose_after(Fs, "swap_dir", clutch.update)
    T.assert_eq(fx.head(me_dir), second, "swapped")
    T.assert_true(by["clutch.rex"] and by["clutch.rex"].list == "updated", Util.inspect(by))
  end)
  Config.me = real_me
  if not ok then
    error(err, 0)
  end
end)

T.finish()
