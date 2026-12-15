-- A management worker must be able to repair the parent without losing an unknown helper.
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
local Git = require("clutch.manage.git")
local Report = require("clutch.report")
local Script = require("clutch.script")
local Shell = require("clutch.manage.shell")
local Spec = require("clutch.core.spec")
local Util = require("clutch.core.util")
local TestGit = require("helpers.git")
local clutch = require("clutch")
local T = require("helpers.strict").new("metadata_preservation")

local function fixture(name, files)
  local dir = T.fixture(name, { lazy = true, files = files })
  local base = Util.join(T.tmp, name)
  local opts = T.options(base, { security = { strict_lockfile = true } })
  local spec = { { name = name, url = "file://" .. Util.join(base, "remote"), lazy = true } }
  local helper = Util.join(opts.root, "helper", "local.txt")
  local config = Util.join(opts.config_dir, "init.lua")
  assert(Fs.write_file(config, ("require('clutch').setup(%s, %s)"):format(Util.inspect(spec), Util.inspect(opts))))
  local function pins()
    return assert(Util.json_decode(assert(Fs.read_file(opts.lockfile))))
  end
  local entries = pins()
  local pin = ("d"):rep(40)
  entries.helper = { commit = pin }
  assert(Fs.write_file(opts.lockfile, assert(Util.json_encode(entries))))
  assert(Fs.write_file(helper, "local edits"))
  return dir,
    function()
      assert(Script.load_config(config))
      return Config.plugins[name]
    end,
    function()
      T.assert_eq(Fs.read_file(helper), "local edits", "keep the existing helper")
      T.assert_true(pins().helper and pins().helper.commit == pin, "keep the helper pin")
    end
end

T.test("a worker with rejected metadata protects Clean, Sync and unrelated lockfile writes", function()
  local dir, load, kept = fixture("parent", {
    ["clutch.lua"] = 'return { dependencies = { "owner/helper" } }\n',
    ["rex-plugin.lua"] = "return { opts = { second = true } }\n",
  })
  assert(os.remove(Util.join(dir, "clutch.lua")))
  local plugin = load()
  T.assert_eq(Spec.resolve_opts(plugin).second, nil, "a deleted first choice cannot select the second file")
  T.assert_eq(Config.plugins.helper, nil)
  T.assert_eq(#Config.to_clean, 0)
  local preview = clutch.clean({ dry_run = true })
  T.assert_true(preview.deferred and preview.deferred:find("strict_lockfile", 1, true))
  T.assert_eq(Report.REPORTS.clean.view(preview, {}).headline, "Clean deferred")
  T.assert_true(Script.format("clean", preview):find(preview.deferred, 1, true))
  T.assert_eq(#clutch.clean().removed, 0)
  T.assert_eq(#clutch.install().failed, 0)
  kept()
  local result = clutch.sync({ plugins = "parent" })
  T.assert_true(result.clean.deferred)
  kept()
  TestGit.run(dir, { "checkout", "-q", "--", "clutch.lua" })
  load()
  T.assert_true(Config.plugins.helper)
  T.assert_eq(#clutch.clean({ dry_run = true }).removed, 0)
  kept()
end)

T.test("a failed metadata lookup cannot establish absence, even for a lazy plugin", function()
  local _, load, kept = fixture("missingtree", {})
  local exec, checked = Git.exec, false
  Git.exec = function(args, opts)
    if args[1] == "ls-tree" then
      checked = true
      return nil, "tree unavailable"
    end
    return exec(args, opts)
  end
  local ok, err = pcall(load)
  Git.exec = exec
  assert(ok, err)
  T.assert_true(checked)
  T.assert_true(clutch.clean().deferred)
  kept()
  load()
  T.assert_eq(clutch.clean({ dry_run = true }).removed[1], "helper")
end)

T.test("strict metadata reads are offline and reject invalid data without dropping dependencies", function()
  local _, load, kept = fixture("invaliddata", { ["clutch.lua"] = "return false\n" })
  local exec, reads = Git.exec, {}
  Git.exec = function(args, opts)
    if args[1] == "ls-tree" or args[1] == "cat-file" or args[1] == "status" then
      reads[args[1]] = true
      T.assert_eq(opts.env.GIT_NO_LAZY_FETCH, "1")
      T.assert_eq(opts.env.GIT_ALLOW_PROTOCOL, "")
    end
    return exec(args, opts)
  end
  local ok, err = pcall(load)
  Git.exec = exec
  assert(ok, err)
  T.assert_true(reads["ls-tree"] and reads["cat-file"] and reads.status)
  T.assert_true(clutch.clean().deferred)
  kept()
end)

T.test("malformed and cyclic dependency lists leave removal deferred", function()
  for i, metadata in ipairs({
    "return { dependencies = 1 }",
    "return { dependencies = false }",
    'return { [2] = { dependencies = { "owner/helper" } } }',
    "local t = {} t.dependencies = { t } return t",
    'return { dependencies = { ".." } }',
  }) do
    local _, load, kept = fixture("invalid" .. i, { ["clutch.lua"] = metadata })
    load()
    T.assert_true(clutch.clean().deferred)
    kept()
  end
end)

T.test("strict metadata can be a nested path but must be a regular file in the commit", function()
  local name = "nested"
  local dir = T.fixture(name, {
    files = { ["info/data.meta"] = "return { opts = { checked = true } }" },
    links = { ["clutch.lua"] = "info/data.meta" },
  })
  local base = Util.join(T.tmp, name)
  local opts = T.options(base, { security = { strict_lockfile = true } })
  local spec = { { name = name, url = "file://" .. Util.join(base, "remote"), lazy = true } }
  local function check(file)
    opts.pkg = { files = { file } }
    clutch.setup(spec, opts)
    T.assert_eq(Config.plugins[name].dir, dir)
    return Spec.resolve_opts(Config.plugins[name]).checked
  end
  T.assert_eq(check("info/data.meta"), true)
  T.assert_eq(check("clutch.lua"), nil)
  T.assert_true(Config.spec.incomplete_metadata)
  T.assert_eq(check("../remote/info/data.meta"), nil)
  T.assert_true(Config.spec.incomplete_metadata)
end)

T.test("strict discovery protects helpers of newly introduced suppliers without executing more metadata", function()
  local nested = Util.join(T.tmp, "nestedhelper")
  local _, load, kept = fixture("indirect", {
    ["clutch.lua"] = ("return { dependencies = { %q } }"):format(nested),
  })
  load()
  T.assert_true(Config.plugins.nestedhelper)
  T.assert_true(clutch.clean({ dry_run = true }).deferred, "missing supplier")
  kept()
  assert(Fs.write_file(Util.join(nested, "clutch.lua"), 'return { dependencies = { "owner/helper" } }'))
  load()
  T.assert_eq(Config.plugins.helper, nil, "legacy discovery must not introduce a second level of implicit installs")
  T.assert_true(clutch.clean().deferred, "uninspected supplier")
  T.assert_eq(#clutch.install().failed, 0)
  kept()
  assert(os.remove(Util.join(nested, "clutch.lua")))
  load()
  T.assert_eq(clutch.clean({ dry_run = true }).removed[1], "helper")
end)

T.test("a supplier edited after parsing cannot lose a newly declared helper or its pin", function()
  local dir, load, kept = fixture("stale", { ["clutch.lua"] = "return {}" })
  load()
  T.assert_eq(Config.plugins.helper, nil)
  assert(Fs.write_file(Util.join(dir, "clutch.lua"), 'return { dependencies = { "owner/helper" } }'))
  local preview = clutch.clean({ dry_run = true })
  T.assert_true(preview.deferred, "a changed supplier should defer Clean")
  T.assert_eq(#preview.removed, 0)
  T.assert_eq(#clutch.clean().removed, 0)
  kept()
end)

T.test("a new metadata file after parsing cannot orphan pins on an unrelated operation", function()
  local dir, load, kept = fixture("appears", {})
  load()
  T.assert_eq(Config.plugins.helper, nil)
  assert(Fs.write_file(Util.join(dir, "clutch.lua"), 'return { dependencies = { "owner/helper" } }'))
  T.assert_eq(#clutch.install().failed, 0)
  kept()
end)

T.test("repair restores approved shell hooks without using other metadata from the repaired checkout", function()
  local dir, load = fixture("shellrepair", {
    ["clutch.lua"] = [[return { shell = { zsh = "extra/hook.zsh" }, opts = { from_file = true } }]],
    ["extra/hook.zsh"] = "# approved content\n",
  })
  local name, rel = "shellrepair", "extra/hook.zsh"
  load()
  assert(Shell.approve(name, "zsh"))
  local digest = Shell.load_trust()[name].zsh[rel]
  local snapshot = Util.join(Shell.hooks_dir(), digest .. ".zsh")
  local function active()
    return assert(Fs.read_file(Shell.loader_path("zsh"))):find(digest, 1, true) ~= nil
  end
  T.assert_true(active())
  -- Move HEAD while leaving the approved hook byte-for-byte intact.
  TestGit.run(dir, { "commit", "--allow-empty", "-qm", "moved" })
  local plugin = load()
  T.assert_true(plugin._.lock_rejected)
  T.assert_eq(plugin._.pkg_shell, nil)
  T.assert_eq(#clutch.install({ lockfile = false }).failed, 0)
  T.assert_true(active(), "an unrelated install must keep the approved snapshot")
  T.assert_eq(Fs.read_file(snapshot), "# approved content\n")
  -- A repaired checkout must supply its own declaration even without a previous snapshot.
  assert(Shell.revoke(name, "zsh"))
  T.assert_eq(active(), false)
  local restored = clutch.restore()
  T.assert_eq(#restored.failed, 0, Util.inspect(restored))
  T.assert_eq(#restored.restored, 1)
  T.assert_eq(active(), false, "revocation survives repair")
  T.assert_eq(plugin._.pkg_shell.zsh, rel)
  T.assert_eq(Spec.resolve_opts(plugin).from_file, nil, "repair did not merge a new spec mid-operation")
  T.assert_true(plugin._.lock_rejected, "the current load remains rejected")
  assert(Shell.approve(name, "zsh"))
  T.assert_true(active())
  TestGit.run(dir, { "commit", "--allow-empty", "-qm", "moved again" })
  load()
  T.assert_eq(#clutch.restore().failed, 0)
  T.assert_true(active(), "repair should keep the approved snapshot")
  T.assert_eq(Fs.read_file(snapshot), "# approved content\n")
  assert(Fs.write_file(Util.join(dir, rel), "# changed\n"))
  load()
  T.assert_eq(#clutch.install({ lockfile = false }).failed, 0)
  T.assert_eq(active(), false, "a changed hook is never carried forward")
end)

T.finish()
