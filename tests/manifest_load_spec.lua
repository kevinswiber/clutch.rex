-- clutch-test: config-load
-- Selection, graph authority, shell discovery and the load record in a real config chunk.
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

local T = require("helpers.build").new("manifest_load")
local eq, yes = T.assert_eq, T.assert_true
local function fixture(name)
  local base = Util.join(T.tmp, name)
  local dir = Util.join(base, "host")
  local opts = T.options(base, { pkg = { format = "prefer_json" } })
  local spec = { { name = "host", dir = dir, lazy = true, opts = { user = "chosen" } } }
  local function load()
    clutch.setup(spec, opts)
    return Spec.resolve_opts(Config.plugins.host)
  end
  return dir, opts, spec, load
end

T.test("both bundled scratchpad manifests supply the same default", function()
  local base = Util.join(T.tmp, "example")
  local dir = Util.join(base, "scratchpad.rex")
  for _, file in ipairs({ "clutch.lua", "clutch.json" }) do
    local bytes = assert(Fs.read_file(Util.join(root_dir, "examples", "structured-plugin", file)))
    assert(Fs.write_file(Util.join(dir, file), bytes))
  end
  for _, format in ipairs({ "lua", "json" }) do
    clutch.setup({ { dir = dir, lazy = true } }, T.options(base, { pkg = { format = format } }))
    eq(Spec.resolve_opts(Config.plugins["scratchpad.rex"]).window_label, "Scratchpad", format)
    eq(Config.spec.incomplete_metadata, nil)
  end
end)

T.test("Lua stays the default and JSON wins only when requested", function()
  local dir, opts, _, load = fixture("both")
  local path = Util.join(dir, "clutch.json")
  assert(Fs.write_file(Util.join(dir, "clutch.lua"), "return { opts = { legacy = true } }"))
  assert(Fs.write_file(path, [[{"opts":{"data":true,"user":"default"},"shell":{"zsh":"hooks/x.zsh","bash":"../bad"}}]]))
  opts.pkg = {}
  eq(load().legacy, true)
  eq(Config.plugins.host._.pkg_shell, nil)
  opts.pkg = { format = "prefer_json" }
  local data = load()
  eq(data.legacy, nil)
  eq(data.data, true)
  eq(data.user, "chosen")
  eq(Config.plugins.host._.pkg_shell.zsh, "hooks/x.zsh")
  eq(Config.plugins.host._.pkg_shell.bash, nil)
  eq(Config.plugins.host.shell, nil, "a path is not a grant")
  local digest = Source.digest()
  load()
  eq(Source.digest(), digest, "stable record")
  assert(Fs.write_file(path, '{"opts":{"data":false}}'))
  eq(load().data, false)
  yes(Source.digest() ~= digest, "different accepted JSON bytes must affect the record")
  opts.pkg.enabled = false
  eq(load().data, nil)
  eq(Config.spec.incomplete_metadata, nil)
end)

T.test("only absence permits fallback, including for a custom Lua filename", function()
  local dir, opts, _, load = fixture("fallback")
  opts.pkg.files = { "custom.meta" }
  assert(Fs.write_file(Util.join(dir, "custom.meta"), "return { opts = { fallback = true } }"))
  eq(load().fallback, true)
  opts.pkg.format = "json"
  eq(load().fallback, nil)
  yes(Config.spec.incomplete_metadata:find("Lua metadata is disabled", 1, true))
  opts.pkg.format = "prefer_json"
  local path = Util.join(dir, "clutch.json")
  for _, bytes in ipairs({ "", "return {}", "[]", '{"build":"no"}', (" "):rep(Manifest.MAX_BYTES + 1) }) do
    assert(Fs.write_file(path, bytes))
    eq(load().fallback, nil)
    yes(Config.spec.incomplete_metadata:find("clutch.json", 1, true))
  end
  assert(os.remove(path))
  Fs.mkdir_p(path)
  eq(load().fallback, nil)
  yes(Config.spec.incomplete_metadata, "an unreadable first choice stops discovery")
  opts.pkg.format = "misspelled"
  local ok, why = pcall(load)
  eq(ok, false)
  yes(tostring(why):find("pkg.format", 1, true))
end)

T.test("excluded standard Lua filenames signal incomplete discovery without supplying defaults", function()
  local dir, opts, _, load = fixture("excluded")
  assert(Fs.write_file(Util.join(dir, "rex-plugin.lua"), "return { opts = { legacy = true } }"))
  for _, format in ipairs({ "prefer_json", "json" }) do
    opts.pkg = { format = format, files = {} }
    eq(load().legacy, nil)
    yes(Config.spec.incomplete_metadata and Config.spec.incomplete_metadata:find("rex-plugin.lua", 1, true))
  end
  opts.pkg = { format = "prefer_json", files = { "custom.meta" } }
  eq(load().legacy, nil)
  yes(Config.spec.incomplete_metadata and Config.spec.incomplete_metadata:find("pkg.files", 1, true))
  assert(Fs.write_file(Util.join(dir, "custom.meta"), "return { opts = { custom = true } }"))
  eq(load().custom, true)
  eq(Config.spec.incomplete_metadata, nil)
  assert(Fs.write_file(Util.join(dir, "clutch.json"), '{"opts":{"data":true}}'))
  for _, format in ipairs({ "prefer_json", "json" }) do
    opts.pkg = { format = format, files = {} }
    local data = load()
    eq(data.data, true)
    eq(data.legacy, nil)
    eq(data.custom, nil)
    eq(Config.spec.incomplete_metadata, nil)
  end
end)

T.test("Status lists nested JSON requests until their user declarations resolve them", function()
  local dir, opts, spec, load = fixture("nested")
  local json = '{"dependencies":[{"source":"owner/ink","dependencies":["paper/palette"]}]}'
  assert(Fs.write_file(Util.join(dir, "clutch.json"), json))
  opts.security = { explicit_dependencies = true }
  load()
  eq(#Config.spec.pending_dependencies, 2)
  yes(Config.plugins.host._.explicit_dependency_hold)
  local summary = require("clutch.script").format("status", clutch.status())
  yes(summary:find("owner/ink", 1, true))
  yes(summary:find("paper/palette", 1, true))
  for _, name in ipairs({ "ink", "palette" }) do
    local path = Util.join(T.tmp, "local-" .. name)
    Fs.mkdir_p(path)
    spec[#spec + 1] = { name = name, dir = path, lazy = true }
  end
  load()
  eq(#Config.spec.pending_dependencies, 0)
  eq(Config.plugins.host._.explicit_dependency_hold, nil)
end)

T.test("JSON uses the existing dependency policy and user overrides", function()
  local dir, opts, spec, load = fixture("dependencies")
  local path = Util.join(dir, "clutch.json")
  assert(Fs.write_file(path, [[{"main":"own","dependencies":[{"source":"owner/helper","opts":{"other":true}}]}]]))
  load()
  yes(Config.plugins.helper)
  eq(Spec.resolve_opts(Config.plugins.helper).other, true)
  opts.security = { explicit_dependencies = true }
  load()
  eq(Config.plugins.helper, nil)
  yes(Config.plugins.host._.explicit_dependency_hold)
  eq(Config.spec.pending_dependencies[1].name, "helper")
  local helper = Util.join(T.tmp, "local-helper")
  Fs.mkdir_p(helper)
  spec[2] = { name = "helper", dir = helper, lazy = true, opts = { chosen = 1 } }
  load()
  eq(Config.plugins.host._.held_back, nil)
  eq(Config.plugins.host.main, "own")
  eq(Config.plugins.host.dependencies[1], "helper")
  eq(Config.plugins.helper.dir, helper)
  eq(Spec.resolve_opts(Config.plugins.helper).other, nil)
  eq(Spec.resolve_opts(Config.plugins.helper).chosen, 1)
end)

T.test("a JSON manifest belongs to its checkout even when the user chooses an alias", function()
  local dir, opts, spec, load = fixture("alias")
  local path = Util.join(dir, "clutch.json")
  local other = Util.join(T.tmp, "second-local")
  Fs.mkdir_p(other)
  spec[2] = { name = "other", dir = other, lazy = true }
  assert(Fs.write_file(
    path,
    [[{
    "name":"other", "source":"owner/other", "main":"own",
    "opts":{"label":"default", "user":"override"},
    "shell":{"fish":"hooks/start.fish"}, "dependencies":["owner/helper"]
  }]]
  ))
  local data = load()
  eq(data.label, "default")
  eq(data.user, "chosen")
  eq(Config.plugins.host.main, "own")
  eq(Config.plugins.host._.pkg_shell.fish, "hooks/start.fish")
  eq(Config.plugins.host.dependencies[1], "helper")
  eq(Spec.resolve_opts(Config.plugins.other).label, nil)
  eq(Config.plugins.other._.pkg_shell, nil)
  eq(Config.plugins.other.main, nil)
  eq(#Config.plugins.other.dependencies, 0)
  opts.pkg.format = "json"
  assert(Fs.write_file(path, [[{"name":"canonical","opts":{"label":"own"}}]]))
  eq(load().label, "own")
  eq(Config.plugins.canonical, nil)
end)

T.finish()
