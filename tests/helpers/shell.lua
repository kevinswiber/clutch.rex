-- Shared fixtures for the shell loader suites (tests/shell_*_spec.lua).
--
-- Usage (after the suite has put `<root>/lua` and `<root>/tests` on package.path):
--
--   local T = require("helpers.build").new("shell_sync")
--   local Sh = require("helpers.shell").new(T)
--   local hooks = Sh.fixture("busy")           -- plugin `shplug` with one hook per shell
--   local S2, O2 = Sh.other_process()          -- fresh shell and lock modules
--   local unpatch = Sh.patch(Fs, "write_file", function(orig, ...) ... end)

local Fs = require("clutch.core.fs")
local Shell = require("clutch.manage.shell")
local Util = require("clutch.core.util")
local clutch = require("clutch")

local M = {}

function M.new(T)
  local Sh = {}

  --- A local plugin with one hook per shell, set up and loaded as `shplug`.
  function Sh.fixture(name)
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
  function Sh.other_process()
    local saved_o, saved_s = package.loaded["clutch.manage.oplock"], package.loaded["clutch.manage.shell"]
    package.loaded["clutch.manage.oplock"], package.loaded["clutch.manage.shell"] = nil, nil
    local O = require("clutch.manage.oplock")
    local S = require("clutch.manage.shell")
    package.loaded["clutch.manage.oplock"], package.loaded["clutch.manage.shell"] = saved_o, saved_s
    return S, O
  end

  --- Wrap `tbl[key]` with `wrapper(orig, ...)` and return a function that restores it.
  function Sh.patch(tbl, key, wrapper)
    local orig = tbl[key]
    tbl[key] = function(...)
      return wrapper(orig, ...)
    end
    return function()
      tbl[key] = orig
    end
  end

  --- Snapshot paths each loader sources.
  function Sh.sourced()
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

  function Sh.assert_sourced_exist(what)
    for _, path in ipairs(Sh.sourced()) do
      T.assert_true(Fs.fast_file_exists(path), what .. ": a loader sources a missing snapshot " .. path)
    end
  end

  return Sh
end

return M
