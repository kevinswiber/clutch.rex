-- Shared fixtures for the bin/clutch.lua reload suites (tests/script_reload*_spec.lua).
--
-- Usage (after the suite has put `<root>/lua` and `<root>/tests` on package.path):
--
--   local Reload = require("helpers.reload").new(root_dir)
--   local config, paths = Reload.make_config(base, specs_lua, after_lua)
--   Reload.with_fake_start(function(started) ... end)

local Fs = require("clutch.core.fs")
local Process = require("clutch.core.process")
local UI = require("clutch.ui")
local Util = require("clutch.core.util")

local M = {}

---@param root_dir string the clutch.rex checkout, as the suite found it
function M.new(root_dir)
  local R = {}

  -- Child processes run elsewhere, so make root_dir absolute.
  if root_dir:sub(1, 1) ~= "/" then
    local res = Process.exec({ "pwd" }, { timeout = 5 })
    root_dir = Util.trim(res.stdout) .. "/" .. root_dir:gsub("^%./?", "")
    root_dir = root_dir:gsub("/$", "")
  end
  R.root_dir = root_dir

  --- A Rex config that sets clutch.rex up under `base` with `specs_lua`, then runs `after_lua`.
  function R.make_config(base, specs_lua, after_lua)
    local paths = {
      config = Util.join(base, "config", "init.lua"),
      root = Util.join(base, "data"),
      lockfile = Util.join(base, "config", "clutch-lock.json"),
      state = Util.join(base, "state"),
    }
    Fs.write_file(
      paths.config,
      table.concat({
        -- A server's config load finds clutch.rex only through package.path.
        ("package.path = %q .. package.path"):format(root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;"),
        ("require(%q).setup(%s, {"):format("clutch", specs_lua),
        ("  root = %q, lockfile = %q, state_dir = %q,"):format(paths.root, paths.lockfile, paths.state),
        "  git = { filter = false },",
        "})",
        after_lua or "",
        "",
      }, "\n")
    )
    return paths.config, paths
  end

  --- Run `fn` with background starts faked: Job.start records the argv instead of running it.
  function R.with_fake_start(fn)
    local started = {}
    local saved_backend, saved_find = Process._backend, Process.find_rex_cli
    Process._backend = {
      start = function(argv, o)
        started[#started + 1] = { argv = argv, opts = o }
        return { pid = 1 }, nil
      end,
    }
    Process.find_rex_cli = function()
      return "/fake/rex"
    end
    local ok, err = pcall(fn, started)
    Process._backend, Process.find_rex_cli = saved_backend, saved_find
    if not ok then
      error(err, 0)
    end
  end

  --- The titles of the Last Background Run lines for `last`, one per line.
  function R.titles(last)
    local shown = {}
    for _, l in ipairs(UI.job_lines(last)) do
      shown[#shown + 1] = l.title
    end
    return table.concat(shown, "\n")
  end

  return R
end

return M
