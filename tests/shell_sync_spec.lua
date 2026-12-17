-- Shell loader writers: approve, revoke, and every loader regeneration run under the operation
-- lock, and a revoke can't be overwritten by a regeneration that was already running. Loaders are
-- published before snapshots are pruned, a failed loader write keeps the snapshots existing
-- loaders source, a writer never writes into a temp path it didn't reserve, and a snapshot that
-- can't be reserved, written, or renamed fails the approval or sync and leaves the published
-- loaders and snapshots alone.
--
--   tests/run.sh rex tests/shell_sync_spec.lua
--   luajit tests/shell_sync_spec.lua
--   lua5.4 tests/shell_sync_spec.lua
--
-- Another process is played by fresh copies of the shell and lock modules (their own lock
-- token and depth), run from hooks around filesystem calls, so interleavings are deterministic.
-- Snapshot failures are injected by wrapping the filesystem calls a snapshot makes.

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local TestLock = require("helpers.oplock")
local Fs = require("clutch.core.fs")
local Shell = require("clutch.manage.shell")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("shell_sync")

io.stderr:write("Running clutch.rex shell loader tests in " .. _VERSION .. "...\n")

local assert_eq, assert_true = T.assert_eq, T.assert_true

--- A local plugin with one hook per POSIX-style loader, set up and loaded as `shplug`.
local function fixture(name)
  local base = Util.join(T.tmp, name)
  local dir = Util.join(base, "plug")
  Fs.mkdir_p(Util.join(dir, "lua"))
  Fs.write_file(Util.join(dir, "lua", "shplug.lua"), "return { setup = function() end }\n")
  local hooks = {
    zsh = Util.join(dir, "shell", "zsh", "hook.zsh"),
    bash = Util.join(dir, "shell", "bash", "hook.bash"),
    fish = Util.join(dir, "shell", "fish", "hook.fish"),
  }
  for sh, path in pairs(hooks) do
    Fs.write_file(path, "echo v1-" .. sh .. "\n")
  end
  clutch.setup({ { dir = dir, name = "shplug" } }, {
    root = Util.join(base, "data"),
    config_dir = Util.join(base, "config"),
    lockfile = Util.join(base, "config", "clutch-lock.json"),
    state_dir = Util.join(base, "state"),
    git = { filter = false },
    actions = { enabled = false },
    install = { missing = false },
  })
  Fs.mkdir_p(Util.join(base, "data"))
  return hooks
end

--- Another process: copies of the shell and lock modules with their own state.
local function other_process()
  local saved_o, saved_s = package.loaded["clutch.manage.oplock"], package.loaded["clutch.manage.shell"]
  package.loaded["clutch.manage.oplock"], package.loaded["clutch.manage.shell"] = nil, nil
  local O = require("clutch.manage.oplock")
  local S = require("clutch.manage.shell")
  package.loaded["clutch.manage.oplock"], package.loaded["clutch.manage.shell"] = saved_o, saved_s
  return S, O
end

--- Wrap `tbl[key]` with `wrapper(orig, ...)` and return a function that restores it.
local function patch(tbl, key, wrapper)
  local orig = tbl[key]
  tbl[key] = function(...)
    return wrapper(orig, ...)
  end
  return function()
    tbl[key] = orig
  end
end

--- Snapshot paths each loader sources.
local function sourced()
  local out = {}
  for _, sh in ipairs(Shell.SHELLS) do
    for line in (Fs.read_file(Shell.loader_path(sh)) or ""):gmatch("[^\n]+") do
      local path = line:match("^if .-'([^']+)'")
      if path then
        out[#out + 1] = path
      end
    end
  end
  return out
end

local function assert_sourced_exist(what)
  for _, path in ipairs(sourced()) do
    assert_true(Fs.fast_file_exists(path), what .. ": a loader sources a missing snapshot " .. path)
  end
end

T.test("approve, revoke, and sync report busy while another process holds the lock", function()
  fixture("busy")
  assert_true(Shell.approve("shplug"))
  local before = { trust = Fs.read_file(Shell.trust_path()), zsh = Fs.read_file(Shell.loader_path("zsh")) }
  local _, O = other_process()
  assert_true(O.acquire(), "the other process takes the lock")
  local ok, err = Shell.revoke("shplug")
  assert_true(not ok, "revoke must not run concurrently with another operation")
  assert_true(tostring(err):find("Another clutch.rex operation", 1, true), tostring(err))
  local ok2 = Shell.approve("shplug", "zsh")
  assert_true(not ok2, "approve must not either")
  local st = Shell.sync_loaders()
  assert_true(st.busy, "sync reports busy")
  assert_eq(Fs.read_file(Shell.trust_path()), before.trust, "trust unchanged")
  assert_eq(Fs.read_file(Shell.loader_path("zsh")), before.zsh, "loaders unchanged")
  O.release()
  assert_true(Shell.revoke("shplug"), "revoke works once the lock is free")
  assert_eq(#sourced(), 0, "revoked hooks are no longer sourced")
end)

T.test("a revoke can't be overwritten by a regeneration that was already running", function()
  fixture("revoke_race")
  assert_true(Shell.approve("shplug"))
  local S2 = other_process()
  local fired, revoke_ok = false, nil
  -- Process B revokes while process A (an update) is between computing and writing loaders.
  local unpatch = patch(Fs, "write_file", function(orig, path, content)
    if not fired and path == Shell.loader_path("zsh") then
      fired = true
      revoke_ok = S2.revoke("shplug")
    end
    return orig(path, content)
  end)
  local pok, perr = pcall(Shell.sync_loaders)
  unpatch()
  assert_true(pok, tostring(perr))
  assert_true(fired, "the race was staged")
  if revoke_ok then
    assert_eq(#sourced(), 0, "revoke returned, so no loader may source the revoked hooks")
  end
  assert_sourced_exist("after the race")
  assert_true(S2.revoke("shplug"), "revoke runs once A is done")
  assert_eq(#sourced(), 0, "revoked")
end)

T.test("an approval that is gone when the snapshot is made pauses the hook", function()
  fixture("approval_gone")
  assert_true(Shell.approve("shplug"))
  assert_eq(#sourced(), 3, "approved")
  -- The status still sees the approvals. The read after it finds none, as when the file can't be
  -- read. Rex 1.0.1 then kept the hook's own digest, which approved it.
  for what, trust in pairs({
    ["no plugin"] = {},
    ["no shell"] = { shplug = {} },
    ["no hook"] = { shplug = { zsh = {} } },
  }) do
    local reads = 0
    local unpatch = patch(Shell, "load_trust", function(orig)
      reads = reads + 1
      return reads == 1 and orig() or trust
    end)
    local pok, st = pcall(Shell.sync_loaders)
    unpatch()
    assert_true(pok, tostring(st))
    assert_eq(reads, 2, what .. ": the approvals are read twice")
    assert_eq(#sourced(), 0, what .. ": a hook without an approval is sourced")
    assert_eq(#st.changed, 1, what .. ": the plugin is reported as changed")
    Shell.sync_loaders()
    assert_eq(#sourced(), 3, what .. ": the approvals are still there")
  end
end)

T.test("an approval whose hooks end up paused is reported as failed", function()
  local hooks = fixture("approve_paused")
  -- The approval is saved, and the read of it for the snapshots finds nothing.
  local reads = 0
  local unpatch = patch(Shell, "load_trust", function(orig)
    reads = reads + 1
    return reads < 3 and orig() or {}
  end)
  local ok, err, saved = Shell.approve("shplug")
  unpatch()
  assert_eq(reads, 3, "the approvals are read three times")
  assert_eq(ok, false, "an approval that sources nothing succeeded")
  assert_eq(saved, true, "the approval is saved all the same")
  assert_eq(select("#", Shell.approve("no-such-plugin")), 2, "a refused approval saves nothing")
  assert_true(tostring(err):find("the loaders don't source", 1, true) ~= nil, tostring(err))
  assert_true(tostring(err):find("shell/zsh/hook.zsh", 1, true) ~= nil, "the hook is named: " .. tostring(err))
  assert_eq(#sourced(), 0, "nothing is sourced")
  -- A hook that changes between the approval and its snapshot is paused the same way.
  unpatch = patch(Shell, "save_trust", function(orig, trust)
    local saved, serr = orig(trust)
    Fs.write_file(hooks.zsh, "echo v2-zsh\n")
    return saved, serr
  end)
  ok, err = Shell.approve("shplug")
  unpatch()
  assert_eq(ok, false, "an approval of a hook that changed since succeeded")
  assert_true(tostring(err):find("shell/zsh/hook.zsh", 1, true) ~= nil, tostring(err))
  assert_true(tostring(err):find("shell/bash", 1, true) == nil, "only the changed hook is named: " .. tostring(err))
  assert_eq(#sourced(), 2, "the other two are sourced")
  assert_true(Shell.approve("shplug"), "approving what is there now works")
  assert_eq(#sourced(), 3, "all three are sourced")
end)

T.test("one writer can't prune the snapshot another writer just published", function()
  local hooks = fixture("prune_race")
  assert_true(Shell.approve("shplug"))
  local S2 = other_process()
  local fired, approve_ok = false, nil
  -- A (an update) regenerates loaders from the v1 approval. While it writes them, the hooks
  -- change and B approves the new bytes, publishing its own snapshots and pruning A's.
  local unpatch = patch(Fs, "write_file", function(orig, path, content)
    if not fired and path == Shell.loader_path("zsh") then
      fired = true
      for sh, hook in pairs(hooks) do
        orig(hook, "echo v2-" .. sh .. "\n")
      end
      approve_ok = S2.approve("shplug")
    end
    return orig(path, content)
  end)
  local pok, perr = pcall(Shell.sync_loaders)
  unpatch()
  assert_true(pok, tostring(perr))
  assert_true(fired, "the race was staged")
  assert_sourced_exist("after the race")
  if not approve_ok then
    assert_true(S2.approve("shplug"), "B approves once A is done")
  end
  assert_sourced_exist("after B's approval")
  assert_eq(#sourced(), 3, "the v2 hooks are sourced")
end)

T.test("a failed loader write keeps the snapshots existing loaders source", function()
  local hooks = fixture("write_fail")
  assert_true(Shell.approve("shplug"))
  assert_eq(#sourced(), 3)
  for sh, path in pairs(hooks) do
    Fs.write_file(path, "echo v2-" .. sh .. "\n")
  end
  local unpatch = patch(Fs, "write_file", function(orig, path, content)
    if path == Shell.loader_path("bash") then
      return false, "disk full"
    end
    return orig(path, content)
  end)
  local pok, ok, err = pcall(Shell.approve, "shplug")
  unpatch()
  assert_true(pok, tostring(ok))
  assert_true(not ok, "approve reports the failed loader write")
  assert_true(tostring(err):find("disk full", 1, true), tostring(err))
  assert_sourced_exist("after a failed write")
  local st = Shell.sync_loaders()
  assert_eq(st.error, nil, "a later sync succeeds")
  assert_sourced_exist("after the next sync")
  assert_eq(#sourced(), 3)
end)

T.test("a snapshot never writes into a temp path it didn't reserve", function()
  fixture("tmp_reserve")
  local dir = Shell.hooks_dir()
  Fs.mkdir_p(dir)
  -- Someone else's file sits at every temp name the writer could pick this second and the next.
  local unpatch = patch(math, "random", function()
    return 424242
  end)
  local foreign = {}
  for t = os.time(), os.time() + 2 do
    local path = Util.join(dir, (".tmp-%d-%d"):format(t, 424242))
    Fs.write_file(path, "echo FOREIGN\n")
    foreign[#foreign + 1] = path
  end
  -- (Pruning may delete them afterwards: the snapshot directory is clutch.rex's. What matters
  -- is that no writer opens, overwrites, or renames them as its own temp file.)
  local is_foreign = {}
  for _, path in ipairs(foreign) do
    is_foreign[path] = true
  end
  local touched = {}
  local unpatch_open = patch(io, "open", function(orig, path, mode)
    if is_foreign[path] and mode and mode:find("[wa]") then
      touched[#touched + 1] = "open " .. path
    end
    return orig(path, mode)
  end)
  local unpatch_write = patch(Fs, "write_file", function(orig, path, content)
    if is_foreign[path] then
      touched[#touched + 1] = "write " .. path
    end
    return orig(path, content)
  end)
  local unpatch_rename = patch(os, "rename", function(orig, src, dst)
    if is_foreign[src] or is_foreign[dst] then
      touched[#touched + 1] = "rename " .. src .. " " .. dst
    end
    return orig(src, dst)
  end)
  local pok, ok = pcall(Shell.approve, "shplug", "zsh")
  unpatch_open()
  unpatch_write()
  unpatch_rename()
  unpatch()
  assert_true(pok, tostring(ok))
  assert_eq(#touched, 0, "wrote to a temp path it didn't reserve: " .. table.concat(touched, ", "))
  for _, path in ipairs(sourced()) do
    assert_true(not (Fs.read_file(path) or ""):find("FOREIGN", 1, true), "foreign bytes are never sourced")
  end
end)

--- Make one snapshot step fail: reserving its temp directory, writing the copy, or renaming it
--- into place. Returns a function that restores the original.
local function break_snapshot(step)
  local hooks_dir = Shell.hooks_dir()
  local function in_hooks(path)
    return type(path) == "string" and path:sub(1, #hooks_dir + 1) == hooks_dir .. "/"
  end
  if step == "reserve" then
    return patch(Fs, "mkdir", function(orig, path)
      if in_hooks(path) and Util.basename(path):sub(1, 5) == ".tmp-" then
        return false, "no space"
      end
      return orig(path)
    end)
  elseif step == "write" then
    return patch(io, "open", function(orig, path, mode)
      if in_hooks(path) and mode and mode:find("w") and Util.basename(path) == "hook" then
        return nil, "read-only filesystem"
      end
      return orig(path, mode)
    end)
  end
  return patch(os, "rename", function(orig, src, dst)
    if in_hooks(dst) then
      return nil, "permission denied"
    end
    return orig(src, dst)
  end)
end

for _, step in ipairs({ "reserve", "write", "rename" }) do
  T.test("a snapshot whose " .. step .. " fails fails approval and keeps the published loaders", function()
    local hooks = fixture("snap_" .. step)
    -- First approval with nothing published yet: it must not report success while the
    -- loaders source nothing.
    local unpatch = break_snapshot(step)
    local pok, ok, err = pcall(Shell.approve, "shplug")
    unpatch()
    assert_true(pok, tostring(ok))
    assert_true(not ok, "approve must fail when its snapshot can't be published")
    assert_true(tostring(err):find("snapshot", 1, true), tostring(err))
    assert_true(Shell.approve("shplug"), "approve works once snapshots can be written")
    local published = {}
    for _, sh in ipairs(Shell.SHELLS) do
      published[sh] = Fs.read_file(Shell.loader_path(sh))
    end
    assert_eq(#sourced(), 3)
    -- The hooks change and are approved again, but the new snapshots can't be published: the
    -- loaders, and the snapshots they source, stay as they were.
    for sh, path in pairs(hooks) do
      Fs.write_file(path, "echo v2-" .. sh .. "\n")
    end
    unpatch = break_snapshot(step)
    pok, ok = pcall(Shell.approve, "shplug")
    unpatch()
    assert_true(pok, tostring(ok))
    assert_true(not ok, "the second approve fails too")
    for _, sh in ipairs(Shell.SHELLS) do
      assert_eq(Fs.read_file(Shell.loader_path(sh)), published[sh], sh .. " loader unchanged")
    end
    assert_sourced_exist("after a failed snapshot")
    -- A sync (what install and update run) reports the error the same way.
    unpatch = break_snapshot(step)
    local st = Shell.sync_loaders()
    unpatch()
    assert_true(st.error and st.error:find("snapshot", 1, true), tostring(st.error))
    assert_eq(#st.changed, 0, "a failed write is not reported as a changed hook")
  end)
end

--- Kill the helper that holds the operation lock now, as if it were killed from outside.
local function kill_holder()
  TestLock.kill_holder(require("clutch.manage.oplock").path())
end

T.test("an owner that lost the lock after publishing loaders doesn't prune the new owner's snapshots", function()
  -- Review 4: A writes its loaders, then loses its helper and pauses. B takes the lock and
  -- publishes loaders sourcing new snapshots. A resumes pruning with its obsolete keep set and
  -- must stop before deleting anything B's loaders source.
  local hooks = fixture("prune_after_loss")
  assert_true(Shell.approve("shplug"))
  for sh, path in pairs(hooks) do
    Fs.write_file(path, "echo v2-" .. sh .. "\n")
  end
  local S2 = other_process()
  local fired, b_ok, b_err = false, nil, nil
  local unpatch = patch(Fs, "write_file", function(orig, path, content)
    local ok, err = orig(path, content)
    if not fired and path == Shell.loader_path(Shell.SHELLS[#Shell.SHELLS]) then
      fired = true
      kill_holder()
      for sh, hook in pairs(hooks) do
        orig(hook, "echo v3-" .. sh .. "\n")
      end
      b_ok, b_err = S2.approve("shplug")
    end
    return ok, err
  end)
  local pok, perr = pcall(Shell.approve, "shplug")
  unpatch()
  assert_true(fired, "the race was staged")
  assert_true(b_ok, "B approves while A is paused: " .. tostring(b_err))
  assert_true(not pok and tostring(perr):find("lost the operation lock", 1, true), "A stops: " .. tostring(perr))
  assert_eq(#sourced(), 3, "B's loaders source the v3 hooks")
  assert_sourced_exist("after A resumed")
  for _, path in ipairs(sourced()) do
    assert_true((Fs.read_file(path) or ""):find("v3-", 1, true), "B's snapshot " .. path)
  end
end)

--- Make `Shell.sha256` fail for paths `match` accepts. Returns a function that restores it.
local function break_hash(match)
  return patch(Shell, "sha256", function(orig, path)
    if match(path) then
      return nil
    end
    return orig(path)
  end)
end

T.test("a snapshot that can't be hashed is an error, not a changed hook (review 4)", function()
  fixture("hash_snapshot")
  assert_true(Shell.approve("shplug"))
  local published = {}
  for _, sh in ipairs(Shell.SHELLS) do
    published[sh] = Fs.read_file(Shell.loader_path(sh))
  end
  local hooks_dir = Shell.hooks_dir()
  local unpatch = break_hash(function(path)
    return path:sub(1, #hooks_dir + 1) == hooks_dir .. "/"
  end)
  local st = Shell.sync_loaders()
  unpatch()
  assert_true(st.error and st.error:find("SHA-256", 1, true), tostring(st.error))
  assert_eq(#st.changed, 0, "no hook is reported changed")
  for _, sh in ipairs(Shell.SHELLS) do
    assert_eq(Fs.read_file(Shell.loader_path(sh)), published[sh], sh .. " loader unchanged")
  end
  assert_eq(#sourced(), 3, "the approved hooks stay sourced")
  assert_sourced_exist("after a failed hash")
end)

T.test("an approved hook that can't be hashed is an error in status and sync, not drift (review 4)", function()
  local hooks = fixture("hash_hook")
  assert_true(Shell.approve("shplug"))
  local published = Fs.read_file(Shell.loader_path("zsh"))
  local unpatch = break_hash(function(path)
    return path == hooks.zsh
  end)
  local st = Shell.status()
  local _, state = Shell.plugin_state("shplug", "zsh")
  local sync_st = Shell.sync_loaders()
  unpatch()
  assert_eq(#st.changed, 0, "status reports no drift")
  assert_eq(#st.errors, 1, "status reports the hash error")
  assert_eq(state, "error")
  assert_true(sync_st.error and sync_st.error:find(hooks.zsh, 1, true), tostring(sync_st.error))
  assert_eq(#sync_st.changed, 0)
  assert_eq(Fs.read_file(Shell.loader_path("zsh")), published, "zsh loader unchanged")
  assert_eq(#sourced(), 3)
end)

T.finish()
