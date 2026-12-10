-- Rewriting the lockfile keeps a configured plugin's pin until a replacement commit is read.
--
--   rex config check tests/lock_spec.lua
--   luajit tests/lock_spec.lua
--   lua5.4 tests/lock_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("lock")

io.stderr:write("Running clutch.rex lock tests in " .. _VERSION .. "...\n")

local function lockfile(opts)
  return Util.json_decode(Fs.read_file(opts.lockfile) or "{}") or {}
end

T.test("an empty directory where a plugin belongs doesn't drop its pin", function()
  local repo = T.make_repo("ed", "ed")
  local opts = T.options(Util.join(T.tmp, "ed"))
  local other = T.make_repo("gone", "gone")
  local spec = { { url = repo.url, name = "ed", opts = {} }, { url = other.url, name = "gone", opts = {} } }
  T.load(spec, opts, { "ed", "gone" })
  local locked = repo.head()
  T.assert_eq(#clutch.install().failed, 0)
  T.assert_eq(lockfile(opts).ed.commit, locked)
  T.assert_eq(lockfile(opts).gone.commit, other.head())

  Fs.rm_rf(Config.plugins.ed.dir)
  Fs.mkdir_p(Config.plugins.ed.dir)
  T.load(spec, opts, { "ed", "gone" })
  T.assert_true(Config.plugins.ed._.installed, "the empty directory counts as installed")
  clutch.update()
  T.assert_eq(lockfile(opts).ed and lockfile(opts).ed.commit, locked, "pin kept")

  -- A plugin removed from the spec does lose its entry.
  T.load({ spec[1] }, opts, { "ed" })
  clutch.update()
  T.assert_eq(lockfile(opts).gone, nil)
  T.assert_eq(lockfile(opts).ed.commit, locked)
end)

T.finish()
