-- A worker cannot infer that a checkout is unused from a partial dependency list.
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
local Script = require("clutch.script")
local Shell = require("clutch.manage.shell")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("explicit_preservation")

local function setup(name)
  local base = Util.join(T.tmp, name)
  local repo = T.make_repo(name, name)
  local opts = T.options(base, { security = { explicit_dependencies = true } })
  local spec = { { name = name, url = repo.url, lazy = true } }
  local helper = Util.join(opts.root, "helper", "work.txt")
  local pin = ("b"):rep(40)
  local function keep()
    T.assert_eq(Fs.read_file(helper), "local edits", "keep the existing helper")
    local entries = assert(Util.json_decode(assert(Fs.read_file(opts.lockfile))))
    T.assert_true(entries.helper and entries.helper.commit == pin, "keep its pin")
  end
  assert(Fs.write_file(helper, "local edits"))
  assert(Fs.write_file(opts.lockfile, assert(Util.json_encode({ helper = { commit = pin } }))))
  clutch.setup(spec, opts)
  return repo, keep, function()
    clutch.setup(spec, opts)
  end
end

T.test("Sync cannot clean a helper before a newly installed requester has been read", function()
  local repo, keep, reload = setup("newrequest")
  repo.commit("clutch.lua", 'return { dependencies = { "owner/helper" } }\n')
  local result = clutch.sync({ plugins = "newrequest" })
  T.assert_eq(#result.install.installed, 1, Util.inspect(result))
  keep()
  T.assert_true(result.clean.deferred and Script.format("sync", result):find(result.clean.deferred, 1, true))
  reload()
  T.assert_eq(Config.plugins.helper, nil, "a checkout and a pin are not declarations")
  T.assert_true(clutch.clean({ dry_run = true }).deferred)
  T.assert_eq(#clutch.clean().removed, 0)
  keep()
end)

T.test("updates preserve unclaimed pins until a fresh parse allows separate Clean", function()
  local repo, keep, reload = setup("changedrequest")
  T.assert_eq(#clutch.install().installed, 1)
  keep()
  reload()
  repo.commit("clutch.lua", "return { opts = {} }\n")
  local result = clutch.sync({ plugins = "changedrequest" })
  T.assert_eq(#result.update.updated, 1, Util.inspect(result))
  T.assert_true(result.clean.deferred)
  T.assert_true(clutch.clean({ dry_run = true }).deferred, "the pre-update spec is stale")
  keep()
  reload()
  T.assert_eq(clutch.clean({ dry_run = true }).removed[1], "helper")
  T.assert_eq(clutch.clean().removed[1], "helper")
  T.assert_eq(assert(Util.json_decode(assert(Fs.read_file(Config.options.lockfile)))).helper, nil)
end)

T.test("a failed strict metadata check also holds explicit dependents until a fresh load", function()
  local base = Util.join(T.tmp, "strict")
  local repo = T.make_repo("strictdep", "strictdep")
  repo.commit("clutch.lua", "return { opts = {} }")
  local opts = T.options(base, { security = { explicit_dependencies = true, strict_lockfile = true } })
  local started = 0
  local spec = {
    {
      name = "consumer",
      virtual = true,
      dependencies = { { name = "provider", url = repo.url } },
      init = function()
        started = started + 1
      end,
    },
  }
  clutch.setup(spec, opts)
  T.assert_eq(#clutch.install().installed, 1)
  T.assert_eq(started, 0, "initially missing")
  local path = Util.join(opts.root, "provider", "clutch.lua")
  assert(Fs.write_file(path, 'return { dependencies = { "unknown" } }'))
  clutch.setup(spec, opts)
  T.assert_true(Config.plugins.consumer._.explicit_dependency_hold)
  T.assert_eq(started, 0)
  T.assert_eq(Config.plugins.unknown, nil)
  T.assert_eq(#Config.spec.pending_dependencies, 0, "refused data cannot request a dependency")
  T.assert_true(clutch.clean({ dry_run = true }).deferred)
  assert(Fs.write_file(path, "return { opts = {} }"))
  clutch.setup(spec, opts)
  T.assert_eq(Config.plugins.consumer._.explicit_dependency_hold, nil)
  T.assert_eq(started, 1)
end)

T.test("Restore keeps an approved hook when list metadata names the user's alias by URL", function()
  local base = Util.join(T.tmp, "alias")
  local repo = T.make_repo("upstream", "upstream")
  local opts = T.options(base, { security = { strict_lockfile = true, explicit_dependencies = true } })
  local spec = { { name = "alias", url = repo.url, lazy = true } }
  repo.commit("extra/hook.zsh", "# approved\n")
  repo.commit("clutch.lua", ('return { { %q, shell = { zsh = "extra/hook.zsh" } } }'):format(repo.url))
  clutch.setup(spec, opts)
  T.assert_eq(#clutch.install().installed, 1)
  clutch.setup(spec, opts)
  assert(Shell.approve("alias", "zsh"))
  local digest = Shell.load_trust().alias.zsh["extra/hook.zsh"]
  local dir = Config.plugins.alias.dir
  TestGit.run(dir, { "commit", "--allow-empty", "-qm", "move HEAD" })
  clutch.setup(spec, opts)
  T.assert_true(Config.plugins.alias._.lock_rejected)
  local result = clutch.restore()
  T.assert_eq(#result.restored, 1, Util.inspect(result))
  T.assert_true(assert(Fs.read_file(Shell.loader_path("zsh"))):find(digest, 1, true), "hook still active")
  T.assert_eq(Fs.read_file(Util.join(Shell.hooks_dir(), digest .. ".zsh")), "# approved\n")
end)

T.finish()
