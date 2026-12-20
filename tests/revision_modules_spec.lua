-- Read the grant on every module but check the origin once in this config load.
-- tests/revision_dependency_spec.lua does the same for a plugin's dependency.
-- clutch-test: config-load
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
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
local Loader = require("clutch.core.loader")
local Util = require("clutch.core.util")
local T = require("helpers.revision").new("rev_modules")
local eq, check = T.assert_eq, T.assert_true

T.test("loading more modules of an approved plugin starts no Git and checks its origin once", function()
  local opts = T.options(T.tmp, { security = { require_revision_approval = true } })
  local modules = { ["lua/many/init.lua"] = "return { setup = function() _G.__many = true end }" }
  for i = 1, 4 do
    modules["lua/many/part" .. i .. ".lua"] = "return " .. i
  end
  modules["lua/many/more/part.lua"] = "return 5"
  local url, commit = T.checkout(opts, "many", modules)
  local spec = { { name = "many", url = url, opts = {} } }
  -- Prepare the grant before the one config load we measure.
  Config.setup(opts)
  T.approve_at(spec[1], commit)
  T.count_git(function(git)
    T.load(spec, opts, { "many" })
    check(Loader.in_config_load())
    eq(rawget(_G, "__many"), true)
    local startup = require("clutch").stats()
    check(startup.checkout_checks_ms > 0 and startup.checkout_checks_ms <= startup.setup_ms)
    local initial = git.calls
    for i = 1, 4 do
      eq(require("many.part" .. i), i)
    end
    -- A later read checks every parent again, including one that was clear above.
    local plugin = Config.plugins.many
    assert(Fs.write_file(Util.join(plugin.dir, "lua", "many", ".git"), ""))
    local ok, err = pcall(require, "many.more.part")
    check(not ok, "read a module below a new Git boundary")
    check(tostring(err):find("Revision approval", 1, true), tostring(err))
    check(plugin._.lock_rejected)
    eq(plugin._.lock_verified, nil)
    eq(git.calls, initial, "additional module reads started Git")
    eq(require("clutch").stats().checkout_checks_ms, startup.checkout_checks_ms, "setup finished before these reads")
    -- The metadata read, the activation and the module reads share it.
    eq(git.origins, 1, "one origin check for the load")
  end)
end)

T.finish()
