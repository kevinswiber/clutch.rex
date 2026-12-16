-- The strict reader must bound both inputs and supply the exact bytes it verified.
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
local Manifest = require("clutch.core.manifest")
local Source = require("clutch.core.source")
local Spec = require("clutch.core.spec")
local Util = require("clutch.core.util")
local clutch = require("clutch")

local Git = require("clutch.manage.git")
local Script = require("clutch.script")
local T = require("helpers.strict").new("manifest_strict")
local eq, yes = T.assert_eq, T.assert_true
local json = [[{"opts":{"verified":true},"dependencies":["owner/helper"]}]]
local lua = [[return {opts={fallback=true}}]]

local function fixture(name, files, pkg)
  local dir = T.fixture(name, { lazy = true, files = files })
  local base = Util.join(T.tmp, name)
  local opts = T.options(base, { pkg = pkg or { format = "prefer_json" }, security = { strict_lockfile = true } })
  local spec = { { name = name, url = "file://" .. Util.join(base, "remote"), lazy = true } }
  local config = Util.join(opts.config_dir, "init.lua")
  assert(Fs.write_file(config, ("require('clutch').setup(%s, %s)"):format(Util.inspect(spec), Util.inspect(opts))))
  local function load()
    assert(Script.load_config(config))
    return Spec.resolve_opts(Config.plugins[name])
  end
  return Util.join(dir, "clutch.json"), load, opts
end

T.test("the strict worker decodes only the verified copy and refuses edits and deletions", function()
  local path, load, opts = fixture("locked", { ["clutch.json"] = json, ["clutch.lua"] = lua })
  local read, seen = Fs.read_all, 0
  Fs.read_all = function(file, limit)
    local bytes, err, missing = read(file, limit)
    if file == path then
      seen = seen + 1
      eq(limit, Manifest.MAX_BYTES)
      assert(Fs.write_file(path, '{"opts":{"different":true}}'))
    end
    return bytes, err, missing
  end
  local ok, data = pcall(load)
  Fs.read_all = read
  yes(ok, tostring(data))
  eq(seen, 1)
  eq(data.verified, true)
  eq(data.different, nil)
  yes(Config.plugins.helper)
  eq(data.fallback, nil)
  assert(Fs.write_file(Util.join(opts.root, "helper", "local.txt"), "keep"))
  for step = 1, 2 do
    if step == 2 then
      assert(os.remove(path))
    end
    local changed = load()
    eq(changed.verified, nil)
    eq(changed.fallback, nil)
    eq(Config.plugins.helper, nil)
    yes(Config.spec.incomplete_metadata:find("strict_lockfile", 1, true))
    yes(clutch.clean({ dry_run = true }).deferred)
    eq(#Config.to_clean, 0)
  end
end)

T.test("neither ignored nor untracked JSON can shadow verified Lua", function()
  for i, ignore in ipairs({ "other.file\n", "clutch.json\n" }) do
    local path, load = fixture("extra" .. i, { [".gitignore"] = ignore, ["clutch.lua"] = lua })
    eq(load().fallback, true)
    assert(Fs.write_file(path, json))
    local data = load()
    eq(data.fallback, nil)
    eq(data.verified, nil)
    eq(Config.plugins.helper, nil)
    yes(Config.spec.incomplete_metadata:find("not in the locked commit", 1, true))
  end
end)

T.test("a locked Lua-only file still protects cleanup if excluded and missing on disk", function()
  local path, load = fixture("excluded", { ["clutch.lua"] = lua }, { format = "prefer_json", files = {} })
  assert(os.remove(Util.join(Util.dirname(path), "clutch.lua")))
  eq(load().fallback, nil)
  yes(Config.spec.incomplete_metadata and Config.spec.incomplete_metadata:find("clutch.lua", 1, true))
  yes(clutch.clean({ dry_run = true }).deferred)
end)

T.test("a large locked blob is refused before any cat-file blob read", function()
  local _, load = fixture("large", { ["clutch.json"] = json .. (" "):rep(Manifest.MAX_BYTES), ["clutch.lua"] = lua })
  local exec, reads, sizes = Git.exec, 0, 0
  Git.exec = function(args, opts)
    if args[1] == "cat-file" then
      if args[2] == "blob" then
        reads = reads + 1
      end
      if args[2] == "-s" then
        sizes = sizes + 1
      end
    end
    return exec(args, opts)
  end
  local ok, data = pcall(load)
  Git.exec = exec
  yes(ok, tostring(data))
  eq(sizes, 1)
  eq(reads, 0)
  eq(data.fallback, nil)
  yes(Config.spec.incomplete_metadata:find("16384", 1, true))
end)

T.test("the aggregate budget and source record use a stable supplier order", function()
  local opts = T.options(Util.join(T.tmp, "budget"), { pkg = { format = "json" } })
  local specs = {}
  local padded = '{"opts":{"ok":true}}'
  padded = padded .. (" "):rep(Manifest.MAX_BYTES - #padded)
  for i = 9, 1, -1 do
    local name = "entry" .. i
    local dir = Util.join(T.tmp, "budget", name)
    assert(Fs.write_file(Util.join(dir, "clutch.json"), padded))
    specs[#specs + 1] = { name = name, dir = dir, lazy = true }
  end
  clutch.setup(specs, opts)
  yes(Spec.resolve_opts(Config.plugins.entry8).ok)
  eq(Spec.resolve_opts(Config.plugins.entry9).ok, nil)
  yes(Config.spec.incomplete_metadata:find("131072", 1, true))
  eq(#Source._did, 8)
  yes(Source._did[1]:find("entry1", 1, true))
  yes(Source._did[8]:find("entry8", 1, true))
end)

T.finish()
