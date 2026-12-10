-- Shell loader writers publish loaders before pruning snapshots, keep the snapshots existing
-- loaders source when a loader write fails, and never write into a temp path they didn't reserve.
-- Split from tests/shell_sync_spec.lua to keep each file well under Rex's config-load limit.
--
--   tests/run.sh rex tests/shell_prune_spec.lua
--   luajit tests/shell_prune_spec.lua
--   lua5.4 tests/shell_prune_spec.lua
--
-- Another process is played by fresh copies of the shell and lock modules (their own lock
-- token and depth), run from hooks around filesystem calls, so interleavings are deterministic.

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Shell = require("clutch.manage.shell")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("shell_prune")

io.stderr:write("Running clutch.rex shell loader concurrency tests in " .. _VERSION .. "...\n")

local assert_eq, assert_true = T.assert_eq, T.assert_true

local Sh = require("helpers.shell").new(T)
local fixture, other_process, patch = Sh.fixture, Sh.other_process, Sh.patch
local sourced, assert_sourced_exist = Sh.sourced, Sh.assert_sourced_exist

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

T.finish()
