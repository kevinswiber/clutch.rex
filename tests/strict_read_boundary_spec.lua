-- A synchronous read stays in the checkout its Git checks covered.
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
local Source = require("clutch.core.source")
local Util = require("clutch.core.util")
local T = require("helpers.revision").new("strict_read_boundary")
local eq, check = T.assert_eq, T.assert_true

T.test("strict checks stop before compiling an entry across a repository boundary", function()
  local opts = T.options(T.tmp, { security = { strict_lockfile = true } })
  local url, commit = T.checkout(opts, "boundary", {
    ["plugin/entry.lua"] = "return true",
    ["lua/boundary/part.lua"] = "return 42",
  })
  local pin = { boundary = { url = url, commit = commit, branch = "main" } }
  assert(Fs.write_file(opts.lockfile, assert(Util.json_encode(pin))))
  local dir = Util.join(opts.root, "boundary")
  local entry = Util.join(dir, "plugin", "entry.lua")
  local configured, compiled = false, false
  local read_part = false
  local function configure()
    configured = true
    if read_part then
      -- Catching the error cannot turn the refused load into a success.
      pcall(require, "boundary.part")
    end
  end
  local spec = { { name = "boundary", url = url, config = configure } }
  local function load()
    configured, compiled = false, false
    local original = Source.load
    Source.load = function(file)
      if file == entry then
        compiled = true
      end
      return original(file)
    end
    local ok, err = pcall(T.load, spec, opts, { "boundary.part" })
    Source.load = original
    check(ok, tostring(err))
    check(Loader.in_config_load())
    return Config.plugins.boundary._
  end

  -- Both files are ordinary committed files. Only the answer about their parents changes.
  assert(Fs.mkdir_p(Util.join(dir, "vendor", ".git")))
  check(load().loaded, "a directory outside both paths blocked loading")
  check(compiled)
  check(configured)
  local marker = Util.join(dir, "lua", ".git")
  local present = Fs.present
  Fs.present = function(path)
    if path == marker then
      return true, "permission denied"
    end
    return present(path)
  end
  local ok, err = pcall(require, "boundary.part")
  Fs.present = present
  check(not ok, "an unreadable ancestor must stop a module read")
  check(tostring(err):find("strict_lockfile", 1, true), tostring(err))

  read_part = true
  assert(Fs.write_file(marker, ""))
  local refused = load()
  check(configured)
  check(compiled)
  check(refused.lock_rejected)
  eq(refused.loaded, nil)
  eq(Loader._loading.boundary, nil)
  assert(os.remove(marker))

  read_part = false
  assert(Fs.mkdir_p(Util.join(dir, "plugin", ".git")))
  local state = load()
  check(not compiled, "an entry under another .git reached the compiler")
  check(not configured, "configuration ran after the entry was refused")
  check(state.lock_rejected and state.lock_rejected:find("strict_lockfile", 1, true), tostring(state.lock_rejected))
  eq(state.lock_verified, nil)
  eq(state.loaded, nil)
  eq(Loader._loading.boundary, nil)

  -- The initiating module is readable. Its startup entry is still refused.
  spec[1].lazy = true
  local invoked = false
  spec[1].actions = { {
    name = "boundary_test",
    run = function()
      invoked = true
    end,
  } }
  local lazy = load()
  local started, why = pcall(require, "boundary.part")
  check(not started, "the initiating require returned a module after activation stopped")
  check(tostring(why):find("strict_lockfile", 1, true), tostring(why))
  eq(package.loaded["boundary.part"], nil)
  eq(Loader._mod_owners["boundary.part"], nil)
  eq(Loader._loading.boundary, nil)
  eq(lazy.loaded, nil)
  check(not configured)
  check(not pcall(require, "boundary.part"), "a second require reused the refused module")
  check(not pcall(lazy.registered.actions.boundary_test.run, {}, {}))
  check(not invoked)

  spec[1].lazy = false
  spec[1].actions = nil
  opts.security = {}
  check(load().loaded, "ordinary loading changed with both checks off")
  check(compiled)
  check(configured)
end)

T.finish()
