-- Strict metadata must be trusted before its defaults, dependencies or shell hooks merge.
-- clutch-test: config-load

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Spec = require("clutch.core.spec")
local Util = require("clutch.core.util")
local TestGit = require("helpers.git")
local clutch = require("clutch")
local T = require("helpers.strict").new("strict_metadata")

local dir, load, main = T.fixture("metadata", {
  init = "local M = {}; function M.setup(opts) M.opts = opts end; return M\n",
  files = {
    ["clutch.lua"] = [[return {
      opts = { from_pkg = "locked", override = "metadata" },
      dependencies = { "owner/metadata_dep.rex" },
      shell = { bash = "extra/hook.bash" },
    }
]],
    ["extra/hook.bash"] = "echo locked\n",
    ["other.txt"] = "locked\n",
  },
  extra_specs = { { name = "metadata", opts = { override = "user" } } },
})
local metadata = Util.join(dir, "clutch.lua")
local base = Util.join(T.tmp, "metadata")
local url = "file://" .. Util.join(base, "remote")

local function rejected()
  local plugin = Config.plugins.metadata
  T.assert_eq(Spec.resolve_opts(plugin).from_pkg, nil, "unverified metadata defaults must not merge")
  T.assert_eq(Config.plugins["metadata_dep.rex"], nil, "unverified metadata must not add dependencies")
  T.assert_eq(plugin._.pkg_shell, nil, "unverified metadata must not choose shell hooks")
  T.assert_eq(plugin._.loaded, nil, "an unverified plugin must not load")
  local messages = tostring(plugin._.error)
  for _, n in ipairs(Config.spec.notifs) do
    messages = messages .. "\n" .. n.msg
  end
  T.assert_true(messages:find("strict_lockfile", 1, true), "strict refusal must explain why: " .. messages)
end

T.test("a clean locked metadata file supplies defaults, dependencies and optional shell hooks", function()
  load()
  local plugin = Config.plugins.metadata
  T.assert_eq(Spec.resolve_opts(plugin).from_pkg, "locked")
  T.assert_eq(Spec.resolve_opts(plugin).override, "user", "the user's options override metadata defaults")
  T.assert_eq(plugin.dependencies[1], "metadata_dep.rex")
  T.assert_true(Config.plugins["metadata_dep.rex"], "the metadata dependency becomes a declaration")
  T.assert_eq(plugin._.pkg_shell.bash, "extra/hook.bash")
  T.assert_eq(require(main).opts.from_pkg, "locked", "setup receives the checked defaults")
end)

T.test("strict setup refuses metadata when another tracked file changed", function()
  assert(Fs.write_file(Util.join(dir, "other.txt"), "changed\n"))
  load()
  TestGit.run(dir, { "checkout", "-q", "--", "other.txt" })
  rejected()
end)

T.test("changed metadata cannot alter the strict spec before startup", function()
  assert(Fs.write_file(
    metadata,
    [[return {
    opts = { from_pkg = "changed" }, dependencies = { "owner/metadata_dep.rex" },
    shell = { bash = "extra/changed.bash" },
  }
]]
  ))
  load()
  rejected()
end)

T.test("ordinary managed plugins and explicit local plugins still read metadata", function()
  for _, local_dir in ipairs({ false, true }) do
    package.loaded[main] = nil
    local options = T.options(base, { security = { strict_lockfile = local_dir } })
    if local_dir then
      options.root = Util.join(base, "different-root")
    end
    clutch.setup({
      {
        name = "metadata",
        url = url,
        dir = local_dir and dir or nil,
        main = main,
      },
    }, options)
    T.assert_eq(Spec.resolve_opts(Config.plugins.metadata).from_pkg, "changed")
    T.assert_eq(Config.plugins.metadata.dependencies[1], "metadata_dep.rex")
    T.assert_eq(Config.plugins.metadata._.pkg_shell.bash, "extra/changed.bash")
    T.assert_eq(require(main).opts.from_pkg, "changed")
  end
end)

T.finish()
