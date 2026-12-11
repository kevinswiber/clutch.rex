-- bin/clutch.lua (Script.main) when a forced update raises after files changed (the operation
-- lock was lost partway): the run fails, but its status says the plugin changed, and it reloads
-- the config so the plugin is held back.
--
--   tests/run.sh rex tests/force_script_spec.lua
--   luajit tests/force_script_spec.lua
--   lua5.4 tests/force_script_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Job = require("clutch.manage.job")
local Oplock = require("clutch.manage.oplock")
local Script = require("clutch.script")
local Util = require("clutch.core.util")
local T = require("helpers.build").new("force_script")
local F = require("helpers.force").new(T)

io.stderr:write("Running clutch.rex force script tests in " .. _VERSION .. "...\n")

--- A config that sets clutch.rex up under `base` with one plugin from `url`.
local function make_config(base, url)
  local path = Util.join(base, "config", "init.lua")
  Fs.write_file(
    path,
    table.concat({
      ("require(%q).setup({ { url = %q, name = 'sp', opts = {} } }, {"):format("clutch", url),
      ("  root = %q, lockfile = %q, state_dir = %q,"):format(
        Util.join(base, "data"),
        Util.join(base, "config", "clutch-lock.json"),
        Util.join(base, "state")
      ),
      "  git = { filter = false }, actions = { enabled = false }, install = { missing = false },",
      "})",
      "",
    }, "\n")
  )
  return path
end

T.test("a forced update that loses the operation lock after files changed reloads", function()
  local repo = T.make_repo("sp", "sp")
  local config = make_config(Util.join(T.tmp, "sp"), repo.url)
  local quiet = function() end
  T.assert_eq(Script.main({ cmd = "install", config = config }, {
    print = quiet,
    reload = function()
      return { reloaded = true }
    end,
  }), 0)
  local dir = Config.plugins.sp.dir
  local before = Git.head_commit(dir)
  local target = repo.commit("lua/sp/new.lua", "return 'new'\n")
  Fs.write_file(Util.join(dir, "lua", "sp", "init.lua"), "return 'edit'\n")

  local lost, reloads, code = false, 0, nil
  F.patched(Git, "exec", function(exec)
    return function(args, opts)
      local res = exec(args, opts)
      if args[1] == "checkout" and opts and opts.env and opts.env.GIT_DIR then
        lost = true -- the private checkout wrote the files; the lock is gone before the publish
      end
      return res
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
      code = Script.main({ cmd = "update", force = true, config = config }, {
        print = quiet,
        reload = function()
          reloads = reloads + 1
          return { reloaded = true }
        end,
      })
    end)
  end)
  T.assert_eq(code, 1, "the run failed")
  T.assert_eq(reloads, 1, "and reloaded")
  local last = Job.last()
  T.assert_eq(last.ok, false)
  T.assert_eq(last.changed, true, "the status says files changed")
  T.assert_eq(last.reload, true)
  T.assert_true(last.summary:find("sp", 1, true) and last.summary:find("held back", 1, true), last.summary)
  T.assert_true(last.summary:find(Oplock.LOST, 1, true), last.summary)
  T.assert_eq(Fs.read_file(Util.join(dir, "lua", "sp", "new.lua")), "return 'new'\n", "files changed")
  F.assert_recovers(dir, before, target, "sp")
end)

T.finish()
