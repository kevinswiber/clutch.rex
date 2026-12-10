-- Shell hook snapshots that can't be published: a failure to reserve, write, or rename a
-- snapshot fails the approval or sync and leaves the published loaders and snapshots alone.
--
--   rex config check tests/shell_snapshot_spec.lua
--   luajit tests/shell_snapshot_spec.lua
--   lua5.4 tests/shell_snapshot_spec.lua
--
-- Failures are injected by wrapping the filesystem calls a snapshot makes.

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Shell = require("clutch.manage.shell")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("shell_snapshot")

io.stderr:write("Running clutch.rex shell snapshot failure tests in " .. _VERSION .. "...\n")

local assert_eq, assert_true = T.assert_eq, T.assert_true

--- A local plugin with one hook per shell, set up and loaded as `shplug`.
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
    pok, ok, err = pcall(Shell.approve, "shplug")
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

T.finish()
