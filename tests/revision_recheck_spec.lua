-- A spec callback and an init hook can each change a checkout after a successful check.
-- clutch-test: config-load
local script_path = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("\\", "/")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir
  .. "/lua/?.lua;"
  .. root_dir
  .. "/lua/?/init.lua;"
  .. root_dir
  .. "/tests/?.lua;"
  .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Util = require("clutch.core.util")
local T = require("helpers.revision").new("rev_recheck")
local eq, check = T.assert_eq, T.assert_true

T.test("approval checks again after rebuilding the spec and after init", function()
  local opts = T.options(T.tmp, { security = { require_revision_approval = true } })
  local url, commit = T.checkout(opts, "again", {
    ["clutch.lua"] = "return {}",
    ["lua/again/init.lua"] = "return { setup = function() _G.__again = true end }",
    ["README.md"] = "original",
  })
  local path = Util.join(opts.root, "again", "README.md")
  local calls, started = 0, 0
  local spec = {
    {
      name = "again",
      url = url,
      opts = {},
      cond = function()
        calls = calls + 1
        if calls == 2 then
          assert(Fs.write_file(path, "changed after metadata"))
        end
        return true
      end,
      init = function()
        started = started + 1
        assert(Fs.write_file(path, "changed during init"))
      end,
    },
  }
  Config.setup(opts)
  T.approve_at(spec[1], commit)
  local function refused(count)
    T.count_git(function(git)
      T.load(spec, opts, { "again" })
      eq(git.origins, 1)
      eq(git.calls, count)
    end)
    local state = Config.plugins.again._
    check(state.lock_rejected and state.lock_rejected:find("uncommitted modifications"))
    eq(state.lock_verified, nil)
    eq(state.loaded, nil)
    eq(rawget(_G, "__again"), nil)
  end

  refused(9) -- origin, tree, three before the metadata blob, three before init
  eq(calls, 2)
  eq(started, 0)
  assert(Fs.write_file(path, "original"))
  opts.pkg = { enabled = false }
  refused(7) -- origin and three before init, then three more before activation
  eq(started, 1)
end)

T.finish()
