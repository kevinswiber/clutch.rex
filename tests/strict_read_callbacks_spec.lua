-- A callback can catch a failed require while the plugin is still loading.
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
local Loader = require("clutch.core.loader")
local Util = require("clutch.core.util")
local T = require("helpers.revision").new("strict_read_callbacks")
local eq, check = T.assert_eq, T.assert_true

local opts = T.options(T.tmp, { security = { strict_lockfile = true } })
local url, commit = T.checkout(opts, "callbacks", {
  ["lua/callbacks_start.lua"] = "return true",
  ["lua/callbacks/part.lua"] = "return 42",
  ["lua/callbacks.lua"] = [[
    pcall(require, "callbacks.part")
    return { setup = function() _G.__callbacks = true end }
  ]],
})
local pin = { callbacks = { url = url, commit = commit, branch = "main" } }
assert(Fs.write_file(opts.lockfile, assert(Util.json_encode(pin))))
assert(Fs.write_file(Util.join(opts.root, "callbacks", "lua", "callbacks", ".git"), ""))

local function load(plugin, extra)
  plugin.name, plugin.url, plugin.lazy = "callbacks", url, false
  T.load({ plugin, extra }, opts, { "callbacks", "callbacks.part" })
  local state = Config.plugins.callbacks._
  check(state.lock_rejected, "the callback did not reach the path check")
  eq(state.loaded, nil)
  eq(Loader._loading.callbacks, nil)
  return state
end

T.test("a refused read in opts stops later fragments and config", function()
  local called = false
  local function later()
    called = true
  end
  load({
    opts = function()
      pcall(require, "callbacks.part")
    end,
    config = later,
  }, { name = "callbacks", opts = later })
  check(not called, "activation continued after opts caught a refusal")
end)

T.test("a refused read discards the returned actions and stops keys and opts", function()
  local called = false
  local function later()
    called = true
  end
  local state = load({
    actions = function()
      pcall(require, "callbacks.part")
      return { { name = "callbacks_test", run = later } }
    end,
    keys = later,
    opts = later,
  })
  check(not state.registered.actions.callbacks_test)
  check(not called)
end)

T.test("a main module that caught a refusal cannot start setup", function()
  load({ config = true })
  eq(rawget(_G, "__callbacks"), nil)
  eq(package.loaded.callbacks, nil)
  eq(Loader._mod_owners.callbacks, nil)
end)

T.test("a refused read while resolving modes stops settings", function()
  local called = false
  load({
    modes = function()
      pcall(require, "callbacks.part")
    end,
    settings = function()
      called = true
    end,
  })
  check(not called)
end)

T.test("a lazy require also unwinds when opts lets a refused read raise", function()
  local plugin = {
    name = "callbacks",
    url = url,
    lazy = true,
    opts = function()
      require("callbacks.part")
    end,
  }
  T.load({ plugin }, opts, { "callbacks_start", "callbacks.part" })
  local ok, err = pcall(require, "callbacks_start")
  check(not ok and tostring(err):find("strict_lockfile", 1, true), tostring(err))
  check(Config.plugins.callbacks._.lock_rejected)
  eq(Config.plugins.callbacks._.loaded, nil)
  eq(package.loaded.callbacks_start, nil)
  eq(Loader._mod_owners.callbacks_start, nil)
  eq(Loader._loading.callbacks, nil)
  check(not pcall(require, "callbacks_start"))
end)

T.finish()
