-- Lazy plugins need the metadata gate too, including pkg.files without a Lua extension.
-- clutch-test: config-load

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Spec = require("clutch.core.spec")
local Util = require("clutch.core.util")
local Host = require("helpers.host")
local clutch = require("clutch")
local T = require("helpers.strict").new("strict_metadata_lazy")

local content = "return { opts = { from_pkg = 'locked' }, dependencies = { 'owner/lazy_dep.rex' } }\n"
local dir, load, main = T.fixture("metadata_lazy", {
  lazy = true,
  files = {
    ["rex-plugin.lua"] = content,
    ["plugin.meta"] = content,
    [".gitignore"] = "ignored.meta\n",
  },
})
local base = Util.join(T.tmp, "metadata_lazy")
local lockfile = Util.join(base, "config", "clutch-lock.json")

local function custom_load(file)
  clutch.setup({
    {
      name = "metadata_lazy",
      url = "file://" .. Util.join(base, "remote"),
      main = main,
      lazy = true,
    },
  }, T.options(base, { security = { strict_lockfile = true }, pkg = { files = { file } } }))
end

local function rejected()
  local plugin = Config.plugins.metadata_lazy
  T.assert_eq(Spec.resolve_opts(plugin).from_pkg, nil, "unverified lazy metadata must not merge")
  T.assert_eq(Config.plugins["lazy_dep.rex"], nil, "unverified metadata dependencies must not enter the spec")
  T.assert_eq(plugin._.loaded, nil, "metadata checks must not eagerly load a lazy plugin")
  local messages = tostring(plugin._.error)
  for _, n in ipairs(Config.spec.notifs) do
    messages = messages .. "\n" .. n.msg
  end
  T.assert_true(messages:find("strict_lockfile", 1, true), "strict refusal must explain why: " .. messages)
end

T.test("clean lazy metadata uses the second default filename and stays lazy", function()
  load()
  T.assert_eq(Spec.resolve_opts(Config.plugins.metadata_lazy).from_pkg, "locked")
  T.assert_eq(Config.plugins.metadata_lazy.dependencies[1], "lazy_dep.rex")
  T.assert_eq(Config.plugins.metadata_lazy._.loaded, nil)
  T.assert_eq(package.loaded[main], nil)
end)

T.test("a lazy plugin without a locked pin cannot contribute metadata", function()
  local saved = assert(Fs.read_file(lockfile))
  assert(Fs.write_file(lockfile, "{}\n"))
  local ok, err = pcall(load)
  assert(Fs.write_file(lockfile, saved))
  T.assert_true(ok, tostring(err))
  rejected()
end)

T.test("an unreadable lazy metadata file is refused with a strict diagnostic", function()
  local restore = Host.restrict(Util.join(dir, "rex-plugin.lua"), "000", "644")
  local ok, err = pcall(load)
  restore()
  T.assert_true(ok, tostring(err))
  rejected()
end)

T.test("custom metadata filenames without a Lua extension are checked", function()
  custom_load("plugin.meta")
  T.assert_eq(Spec.resolve_opts(Config.plugins.metadata_lazy).from_pkg, "locked")
  assert(Fs.write_file(Util.join(dir, "plugin.meta"), "return { opts = { from_pkg = 'changed' } }\n"))
  custom_load("plugin.meta")
  assert(Fs.write_file(Util.join(dir, "plugin.meta"), content))
  rejected()
end)

for _, file in ipairs({ "untracked.meta", "ignored.meta" }) do
  T.test(file .. " cannot enter the lazy spec without a file in the locked commit", function()
    assert(Fs.write_file(Util.join(dir, file), content))
    custom_load(file)
    assert(os.remove(Util.join(dir, file)))
    rejected()
  end)
end

T.finish()
