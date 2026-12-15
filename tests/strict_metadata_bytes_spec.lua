-- Execute only the bytes checked for metadata, while retaining older Rex config hashing.
-- clutch-test: config-load

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Source = require("clutch.core.source")
local Spec = require("clutch.core.spec")
local Util = require("clutch.core.util")
local T = require("helpers.strict").new("strict_metadata_bytes")

local locked = "return { opts = { from_pkg = 'locked' } }\n"
local dir, load = T.fixture("metadata_bytes", { lazy = true, files = { ["clutch.lua"] = locked } })
local path = Util.join(dir, "clutch.lua")

T.test("accepted metadata is still named to Rex for config hashing", function()
  local note = Source.note
  local noted = false
  Source.note = function(file)
    noted = noted or file == path
    return note(file)
  end
  local ok, err = pcall(load)
  Source.note = note
  T.assert_true(ok, tostring(err))
  T.assert_eq(Spec.resolve_opts(Config.plugins.metadata_bytes).from_pkg, "locked")
  T.assert_true(noted, "accepted metadata must remain visible to older Rex config hashes")
end)

T.test("a replacement after the metadata read cannot supply the merged configuration", function()
  local read = Fs.read_file
  local read_all = Fs.read_all
  local replaced = false
  local function replace(file, bytes)
    if file == path and bytes and not replaced then
      replaced = true
      assert(Fs.write_file(
        path,
        [[return {
        opts = { from_pkg = 'replacement' }, dependencies = { 'owner/replacement.rex' },
        shell = { bash = 'replacement.bash' },
      }
]]
      ))
    end
  end
  Fs.read_file = function(file)
    local bytes, err = read(file)
    replace(file, bytes)
    return bytes, err
  end
  Fs.read_all = function(file)
    local bytes, err, missing = read_all(file)
    replace(file, bytes)
    return bytes, err, missing
  end
  local ok, err = pcall(load)
  Fs.read_file = read
  Fs.read_all = read_all
  assert(Fs.write_file(path, locked))
  T.assert_true(ok, tostring(err))
  T.assert_true(replaced, "the fixture must replace the metadata after its checked read")
  local plugin = Config.plugins.metadata_bytes
  local from_pkg = Spec.resolve_opts(plugin).from_pkg
  T.assert_true(from_pkg == "locked" or from_pkg == nil, "only checked metadata or a refusal is allowed")
  T.assert_eq(Config.plugins["replacement.rex"], nil)
  T.assert_eq(plugin._.pkg_shell, nil)
end)

T.finish()
