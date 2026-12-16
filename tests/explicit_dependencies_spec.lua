-- Opt-in metadata dependencies use only surviving user declarations, with no foreign defaults.
local script = debug.getinfo(1, "S").source:gsub("^@", "")
local root = script:match("^(.*)/tests/[^/]+$") or "."
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. root .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Explicit = require("clutch.core.explicit")
local Fs = require("clutch.core.fs")
local Handlers = require("clutch.core.handlers")
local Report = require("clutch.report")
local Script = require("clutch.script")
local Spec = require("clutch.core.spec")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("explicit_dependencies")
local eq, yes = T.assert_eq, T.assert_true

local function fixture(name, metadata)
  local base = Util.join(T.tmp, name)
  local opts = T.options(base, { security = { explicit_dependencies = true } })
  local dir = Util.join(base, "host")
  Fs.write_file(Util.join(dir, "clutch.lua"), metadata)
  return base, opts, { dir = dir, name = "host", lazy = true }
end

local function helper(base, name, extra)
  local p = { dir = Util.join(base, name), name = name, lazy = true }
  Fs.mkdir_p(p.dir)
  for k, v in pairs(extra or {}) do
    p[k] = v
  end
  return p
end

local function messages()
  local out = {}
  for _, n in ipairs(Config.spec.notifs) do
    out[#out + 1] = n.msg
  end
  return table.concat(out, "\n")
end

local function status_texts()
  local status = clutch.status()
  local function render(args)
    local lines = {}
    for _, item in ipairs(Report.REPORTS.status.view(status, args).items) do
      lines[#lines + 1] = type(item) == "string" and item or item.text
    end
    return table.concat(lines, "\n")
  end
  return { Script.format("status", status), render({}), render({ plugin = "host" }) }
end

T.test("Status lists every pending source and requester, including inline nested helpers", function()
  local _, opts, host = fixture(
    "requests",
    [[return { dependencies = {
    { "owner/helper", dependencies = { "team/child" } }, "other/helper", "owner/third"
  } }]]
  )
  clutch.setup({ host }, opts)
  eq(#Config.spec.pending_dependencies, 4)
  for _, text in ipairs(status_texts()) do
    for _, source in ipairs({ "owner/helper", "other/helper", "team/child", "owner/third" }) do
      yes(text:find(source, 1, true), text)
    end
    yes(text:find("`helper` requests `child`", 1, true), text)
    yes(text:find("lazy = true", 1, true), text)
  end
end)

T.test("source hints distinguish local, file and remote requests without disclosing private data", function()
  local _, opts, host = fixture(
    "hints",
    [[return { dependencies = {
    "~/private_dir/logger", "file:///private_dir/logger",
    "https://name:secret@private.example/path/logger.git?token=secret", "owner/logger",
    "git@private.example:logger.git"
  } }]]
  )
  clutch.setup({ host }, opts)
  for _, text in ipairs(status_texts()) do
    for _, kind in ipairs({ "local directory", "file URL", "remote URL", "owner/logger" }) do
      yes(text:find(kind, 1, true), text)
    end
    for _, private in ipairs({ "private_dir", "private.example", "secret", "token=" }) do
      eq(text:find(private, 1, true), nil, text)
    end
  end
end)

T.test("a chosen fork and explicit options leave information instead of warnings in Health", function()
  local base, opts, host = fixture(
    "resolved",
    [[return { dependencies = {
    { "owner/helper", opts = { color = "blue" } }
  } }]]
  )
  local h = helper(base, "helper", { url = "https://github.com/fork/helper.git" })
  clutch.setup({ host, h }, opts)
  for _, text in ipairs(status_texts()) do
    yes(text:find("opts = {}", 1, true), text)
  end
  h.opts = { color = "blue" }
  clutch.setup({ host, h }, opts)
  local info = 0
  for _, check in ipairs(clutch.health().checks) do
    if check.label == "spec" then
      eq(check.level, "info", check.detail)
      info = info + 1
    end
  end
  eq(info, 2)
  yes(messages():find("different source", 1, true))
  for _, text in ipairs(status_texts()) do
    eq(text:find("opts = {}", 1, true), nil, text)
  end
end)

T.test("declaring a helper can reveal requests in its own metadata on the next load", function()
  local base, opts, host = fixture("staged", [[return {dependencies={"owner/helper"}}]])
  local h = helper(base, "helper")
  assert(Fs.write_file(Util.join(h.dir, "clutch.lua"), [[return {dependencies={"owner/child","owner/other"}}]]))
  clutch.setup({ host }, opts)
  eq(#Config.spec.pending_dependencies, 1)
  eq(Config.spec.pending_dependencies[1].name, "helper")
  clutch.setup({ host, h }, opts)
  eq(#Config.spec.pending_dependencies, 2)
  eq(Config.spec.pending_dependencies[1].supplier, "helper")
  yes(Config.plugins.host._.explicit_dependency_hold)
  local text = Script.format("status", clutch.status())
  yes(text:find("owner/child", 1, true) and text:find("owner/other", 1, true), text)
  clutch.setup({ host, h, helper(base, "child"), helper(base, "other") }, opts)
  eq(#Config.spec.pending_dependencies, 0)
  eq(Config.plugins.host._.explicit_dependency_hold, nil)
end)

T.test("default mode retains implicit dependencies and cross-plugin defaults", function()
  local _, opts, host = fixture(
    "default",
    [[return { name = "host", dependencies = {
    { "owner/helper", opts = { inherited = true } } } }]]
  )
  opts.security.explicit_dependencies = false
  clutch.setup({ host }, opts)
  yes(Config.plugins.helper)
  eq(Spec.resolve_opts(Config.plugins.helper).inherited, true)
  eq(Config.plugins.host._.explicit_dependency_hold, nil)
end)

T.test("explicit helper keeps its source and opts; aliased supplier keeps its own defaults", function()
  local base, opts, host = fixture(
    "declared",
    [[return { name = "upstream-host", main = "own_main",
    opts = { own = true }, dependencies = { { "owner/helper", opts = { foreign = true }, main = "foreign_main", shell = { fish = "hook.fish" } } } }]]
  )
  host.name = "alias"
  local h = helper(base, "helper", { url = "git@example.invalid:fork/helper.git", opts = {} })
  clutch.setup({ host, h }, opts)
  eq(Config.plugins.alias.main, "own_main")
  eq(Spec.resolve_opts(Config.plugins.alias).own, true)
  eq(Config.plugins.alias.dependencies[1], "helper")
  eq(Config.plugins.helper.url, h.url)
  eq(Spec.resolve_opts(Config.plugins.helper).foreign, nil)
  eq(Config.plugins.helper.main, nil)
  local said = messages()
  yes(said:find("`opts`, `main`, `shell`", 1, true))
  yes(said:find("different source", 1, true))
  eq(said:find("example.invalid", 1, true), nil, "source values are not reported")
end)

T.test("local, file and dev-mapped metadata sources never grant declaration authority", function()
  for index, kind in ipairs({ "path", "file", "dev" }) do
    local base, opts, host = fixture("sources_" .. kind, "return {}")
    local local_dir = Util.join(base, "helper")
    Fs.mkdir_p(local_dir)
    local ref = index == 1 and local_dir or (index == 2 and "file://" .. local_dir or "owner/helper")
    opts.dev = { path = base, patterns = { "owner/" }, fallback = false }
    Fs.write_file(Util.join(host.dir, "clutch.lua"), ("return { dependencies = { %q } }"):format(ref))
    clutch.setup({ host }, opts)
    eq(Config.plugins.helper, nil)
    yes(Config.plugins.host._.explicit_dependency_hold)
    yes(Config.spec.incomplete_metadata)
    eq(#Config.spec.pending_dependencies, 1)
  end
end)

T.test("unique source resolves a user alias; name-source conflicts hold the supplier", function()
  local base, opts, host = fixture("aliases", [[return { dependencies = { "owner/helper" } }]])
  local alias = helper(base, "alias", { url = "https://github.com/owner/helper.git" })
  clutch.setup({ host, alias }, opts)
  eq(Config.plugins.host.dependencies[1], "alias")
  eq(Config.plugins.host._.explicit_dependency_hold, nil)
  local named = helper(base, "helper", { url = "https://example.invalid/fork.git" })
  clutch.setup({ host, alias, named }, opts)
  yes(Config.plugins.host._.explicit_dependency_hold)
  yes(messages():find("source identifies another", 1, true))
  for _, text in ipairs(status_texts()) do
    yes(text:find("Resolve", 1, true), text)
    eq(text:find("Declare the helper", 1, true), nil, text)
  end
end)

T.test("nested requests flatten child-first without writing another plugin's graph or defaults", function()
  local base, opts, host = fixture(
    "nested",
    [[return { dependencies = {
    { "helper", opts = { foreign = true }, dependencies = { "child" } } } }]]
  )
  clutch.setup({ host, helper(base, "helper"), helper(base, "child") }, opts)
  eq(table.concat(Config.plugins.host.dependencies, ","), "child,helper")
  eq(#Config.plugins.helper.dependencies, 0)
  eq(Spec.resolve_opts(Config.plugins.helper).foreign, nil)
  clutch.setup({ host, helper(base, "helper") }, opts)
  yes(Config.plugins.host._.explicit_dependency_hold)
  eq(Config.plugins.child, nil)
  eq(Config.spec.pending_dependencies[1].requester, "helper")
  eq(Config.spec.pending_dependencies[1].name, "child")
end)

T.test("ambiguous resolved local paths hold instead of choosing a declaration", function()
  local base, opts, host = fixture("ambiguous", "return {}")
  local shared = Util.join(base, "shared")
  Fs.mkdir_p(shared)
  opts.dev = {
    path = function()
      return shared
    end,
    patterns = {},
    fallback = false,
  }
  Fs.write_file(Util.join(host.dir, "clutch.lua"), ("return { dependencies = { %q } }"):format(shared))
  clutch.setup({ host, { "owner/one", dev = true, lazy = true }, { "owner/two", dev = true, lazy = true } }, opts)
  yes(Config.plugins.host._.explicit_dependency_hold)
  yes(messages():find("matches more than one", 1, true))
end)

T.test("an unnamed list entry supplies the checkout's own defaults and requests", function()
  local base, opts, host =
    fixture("unnamed", [[return { { opts = { own = true }, dependencies = { "owner/helper" } } }]])
  clutch.setup({ host }, opts)
  yes(Spec.resolve_opts(Config.plugins.host).own)
  yes(Config.plugins.host._.explicit_dependency_hold)
  eq(Config.spec.pending_dependencies[1].supplier, "host")
  eq(Config.spec.pending_dependencies[1].name, "helper")
  eq(Config.plugins.helper, nil)
  yes(clutch.clean({ dry_run = true }).deferred)
  clutch.setup({ host, helper(base, "helper") }, opts)
  eq(Config.plugins.host._.explicit_dependency_hold, nil)
  eq(Config.plugins.host.dependencies[1], "helper")
  eq(Spec.resolve_opts(Config.plugins.helper).own, nil)
end)

T.test("list entries cannot target another declaration or supply its defaults", function()
  local base, opts, host = fixture(
    "foreign_list",
    [[return {
    { name = "host", opts = { own = true } },
    { name = "helper", opts = { foreign = true }, dependencies = { "intruder" } }
  }]]
  )
  clutch.setup({ host, helper(base, "helper") }, opts)
  eq(Spec.resolve_opts(Config.plugins.host).own, true)
  eq(Spec.resolve_opts(Config.plugins.helper).foreign, nil)
  eq(Config.plugins.intruder, nil)
  yes(messages():find("targeting another plugin", 1, true))
end)

T.test("disabled and unmatched optional specs do not authorize requests", function()
  for _, field in ipairs({ "enabled", "optional" }) do
    local base, opts, host = fixture("inactive_" .. field, [[return { dependencies = "helper" }]])
    local h = helper(base, "helper")
    h[field] = field == "optional"
    clutch.setup({ host, h }, opts)
    eq(Config.plugins.helper, nil)
    yes(Config.plugins.host._.explicit_dependency_hold)
  end
end)

T.test("policy holds propagate through a user dependency cycle without replacing other holds", function()
  local base, opts, host = fixture("cycle", [[return { dependencies = { "missing" } }]])
  local h = helper(base, "helper", { dependencies = { "host" } })
  host.dependencies = { "helper" }
  clutch.setup({ host, h }, opts)
  yes(Config.plugins.host._.explicit_dependency_hold)
  yes(Config.plugins.helper._.explicit_dependency_hold)
  Config.plugins.helper._.held_back = "existing build hold"
  Explicit.finish(Config.spec)
  eq(Config.plugins.helper._.held_back, "existing build hold")
end)

T.test("a declared helper's own missing dependency holds its requesting parent", function()
  local base, opts, host = fixture("chain", [[return { dependencies = { "helper" } }]])
  local h = helper(base, "helper")
  Fs.write_file(Util.join(h.dir, "clutch.lua"), [[return { dependencies = { "missing_child" } }]])
  local count = 0
  local function ran()
    count = count + 1
  end
  host.lazy, h.lazy = false, false
  host.init, h.init = ran, ran
  host.config, h.config = ran, ran
  clutch.setup({ host, h }, opts)
  eq(Config.plugins.host.dependencies[1], "helper")
  yes(Config.plugins.host._.explicit_dependency_hold)
  yes(Config.plugins.helper._.explicit_dependency_hold)
  eq(Config.plugins.missing_child, nil)
  eq(Config.spec.pending_dependencies[1].supplier, "helper")
  eq(Config.spec.pending_dependencies[1].name, "missing_child")
  local status = clutch.status()
  local text = Script.format("status", status)
  yes(text:find("missing_child", 1, true), text)
  local view = Report.REPORTS.status.view(status, { plugin = "host" })
  eq(view.headline, "Check plugin dependencies")
  eq(count, 0)
end)

T.test("nested user dependencies retain their opts and default to loading on demand", function()
  local base, opts, host = fixture(
    "user_nested",
    [[return { dependencies = {
    { "helper", opts = { foreign = true } } } }]]
  )
  local h = helper(base, "helper", { opts = { chosen = "user" } })
  h.lazy = nil
  host.dependencies = { h }
  Fs.write_file(Util.join(h.dir, "clutch.lua"), [[return { opts = { own = true, chosen = "self" } }]])
  Fs.write_file(
    Util.join(h.dir, "lua", "explicit_user_nested.lua"),
    [[return {
    setup = function(opts) _G.__explicit_user_nested_opts = opts end
  }]]
  )
  h.main = "explicit_user_nested"
  _G.__explicit_user_nested_opts = nil
  package.loaded.explicit_user_nested = nil
  clutch.setup({ host }, opts)
  eq(Config.plugins.helper.lazy, true)
  eq(_G.__explicit_user_nested_opts, nil, "helper has not loaded before its parent")
  eq(Config.plugins.host._.held_back, nil)
  clutch.load("host")
  local loaded = assert(_G.__explicit_user_nested_opts)
  eq(loaded.chosen, "user")
  eq(loaded.own, true)
  eq(loaded.foreign, nil)
  _G.__explicit_user_nested_opts = nil
  package.loaded.explicit_user_nested = nil
end)

T.test("a pending plugin never initializes, registers triggers, loads, reloads or answers require", function()
  local _, opts, host = fixture("activation", [[return { dependencies = { "owner/missing" } }]])
  local count, actions, keys = 0, 0, 0
  host.init = function()
    count = count + 1
  end
  host.config = function()
    count = count + 1
  end
  host.actions = {
    blocked = function()
      count = count + 1
    end,
  }
  host.keys = { { "ctrl+x", "blocked" } }
  Fs.write_file(Util.join(host.dir, "lua", "explicit_blocked.lua"), "error('held module executed')")
  Fs.write_file(Util.join(host.dir, "plugin", "entry.lua"), "error('held auto-entry executed')")
  local register_actions, register_keys = Handlers.register_actions, Handlers.register_keys
  Handlers.register_actions = function()
    actions = actions + 1
  end
  Handlers.register_keys = function()
    keys = keys + 1
  end
  local ok, err = pcall(function()
    for _, lazy in ipairs({ true, false }) do
      host.lazy = lazy
      clutch.setup({ host }, opts)
      clutch.load("host", nil, { force = true })
      clutch.reload("host")
      eq(pcall(require, "explicit_blocked"), false)
      eq(Config.plugins.host._.loaded, nil)
    end
  end)
  Handlers.register_actions, Handlers.register_keys = register_actions, register_keys
  assert(ok, err)
  eq(count, 0)
  eq(actions, 0)
  eq(keys, 0)
end)

T.test("a fresh explicit declaration clears holdback without adding implicit setup defaults", function()
  local base, opts, host = fixture(
    "migration",
    [[return { dependencies = {
    { "helper", opts = { old_default = true } } } }]]
  )
  clutch.setup({ host }, opts)
  yes(Config.plugins.host._.explicit_dependency_hold)
  clutch.setup({ host, helper(base, "helper") }, opts)
  eq(Config.plugins.host._.explicit_dependency_hold, nil)
  eq(Config.plugins.host._.held_back, nil)
  eq(Spec.has_field(Config.plugins.helper, "opts"), false)
  clutch.setup({ host, helper(base, "helper", { opts = {} }) }, opts)
  eq(Spec.has_field(Config.plugins.helper, "opts"), true)
  eq(Spec.resolve_opts(Config.plugins.helper).old_default, nil)
end)

T.test("a metadata request cannot expose URL credentials or option values in a diagnostic", function()
  local _, opts, host = fixture(
    "credentials",
    [[return { dependencies = {
    { "https://user:privatevalue@example.invalid/owner/requested.git?auth=privatevalue",
      opts = { token = "privatevalue" }, main = "privatevalue" } } }]]
  )
  clutch.setup({ host }, opts)
  local text = messages()
  eq(text:find("privatevalue", 1, true), nil, text)
  yes(text:find("requested", 1, true))
  eq(#Config.spec.pending_dependencies, 1)
end)

T.test("a disabled metadata reader skips discovery and sets no hold at setup", function()
  local _, opts, host = fixture("disabled", [[return { dependencies = { "missing" } }]])
  opts.pkg = { enabled = false }
  clutch.setup({ host }, opts)
  eq(Config.spec.incomplete_metadata, nil)
  eq(Config.plugins.host._.explicit_dependency_hold, nil)
  eq(Config.plugins.missing, nil)
end)

T.test("metadata cannot pin Clutch or require the user to declare it as a helper", function()
  local base, opts, host = fixture(
    "self",
    [[return { dependencies = {
    "owner/clutch.rex", { "owner/helper", dependencies = {
      { "fork/clutch.rex", name = "clutch.rex" }, "owner/deeper"
    } }
  } }]]
  )
  clutch.setup({ host, helper(base, "helper"), helper(base, "deeper") }, opts)
  eq(#Config.spec.me_frags, 0)
  eq(#Config.spec.pending_dependencies, 0)
  eq(Config.plugins.host._.explicit_dependency_hold, nil)
  eq(Config.spec.incomplete_metadata, nil)
  local _, count = messages():gsub("only your own spec can pin clutch%.rex", "")
  eq(count, 2)
  eq(Config.plugins.host.dependencies[1], "deeper")
  eq(Config.plugins.host.dependencies[2], "helper")
end)

T.test("a missing declared helper explains why an installed plugin is held", function()
  local _, opts, host = fixture("missing_declared", [[return { dependencies = { "owner/helper" } }]])
  clutch.setup({ host, { "owner/helper", lazy = true } }, opts)
  yes(Config.plugins.host._.explicit_dependency_hold)
  local said = messages()
  yes(said:find("host", 1, true) and said:find("helper", 1, true), said)
  for _, text in ipairs(status_texts()) do
    yes(text:find("more dependencies", 1, true), text)
  end
end)

T.test("a mistyped explicit dependency option cannot silently allow implicit installs", function()
  local _, opts, host = fixture("invalid_option", [[return { dependencies = { "owner/helper" } }]])
  opts.security = { explicit_dependencies = "yes" }
  clutch.setup({ host }, opts)
  eq(Config.plugins.helper, nil)
  yes(Config.plugins.host._.explicit_dependency_hold)
  opts.security = false
  clutch.setup({ host }, opts)
  yes(Config.plugins.helper, "a legacy config without a security table uses the defaults")
end)

T.finish()
