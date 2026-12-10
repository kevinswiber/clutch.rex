-- Restore puts fresh installs at the locked commit whatever the install policy, also when the
-- lockfile URL differs from the spec's (or fails), and checks signatures before it changes
-- anything, including a forced reset at the locked commit.
--
--   tests/run.sh rex tests/restore_lock_spec.lua
--   luajit tests/restore_lock_spec.lua
--   lua5.4 tests/restore_lock_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("restore_lock")

io.stderr:write("Running clutch.rex restore lock tests in " .. _VERSION .. "...\n")

T.test("restore installs a missing plugin at its locked commit even with lockfile_install = false", function()
  local repo = T.make_repo("nl", "nl")
  local opts = T.options(Util.join(T.tmp, "nl"), { security = { lockfile_install = false } })
  local spec = { { url = repo.url, name = "nl", opts = {} } }
  T.load(spec, opts, { "nl" })
  local locked = repo.head()
  T.assert_eq(#clutch.install().failed, 0)
  repo.commit("newer.txt", "newer\n")
  Fs.rm_rf(Config.plugins.nl.dir)
  T.load(spec, opts, { "nl" })

  local res = clutch.restore()
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(#res.installed, 1, Util.inspect(res))
  T.assert_eq(Git.head_commit(Config.plugins.nl.dir), locked, "installed at the locked commit, not the tip")
end)

T.test("a forced restore at the locked commit checks the signature before discarding edits", function()
  local repo = T.make_repo("sg", "sg")
  local opts = T.options(Util.join(T.tmp, "sg"))
  T.load({ { url = repo.url, name = "sg", opts = {} } }, opts, { "sg" })
  T.assert_eq(#clutch.install().failed, 0)
  local file = Util.join(Config.plugins.sg.dir, "lua", "sg", "init.lua")
  Fs.write_file(file, "return 'edit'\n")
  -- The fixture's commits are unsigned.
  T.load({ { url = repo.url, name = "sg", opts = {}, verify_signature = true } }, opts, { "sg" })
  local res = clutch.restore({ force = true })
  T.assert_eq(#res.restored, 0, Util.inspect(res))
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(res.failed[1].error:find("Signature verification failed", 1, true), res.failed[1].error)
  T.assert_eq(Fs.read_file(file), "return 'edit'\n", "edits kept")
end)

T.test("restore installs at the locked commit when the lockfile URL differs, or fails", function()
  local repo = T.make_repo("um", "um")
  local opts = T.options(Util.join(T.tmp, "um"))
  local spec = { { url = repo.url, name = "um", opts = {} } }
  T.load(spec, opts, { "um" })
  local locked = repo.head()
  T.assert_eq(#clutch.install().failed, 0)
  repo.commit("newer.txt", "newer\n")
  local dir = Config.plugins.um.dir
  local function relock(commit)
    Fs.write_file(
      opts.lockfile,
      ('{ "um": { "branch": "main", "commit": "%s", "url": "file:///elsewhere" } }\n'):format(commit)
    )
    Fs.rm_rf(dir)
    T.load(spec, opts, { "um" })
  end

  relock(locked)
  local res = clutch.restore()
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(Git.head_commit(dir), locked, "installed at the locked commit, not the tip")

  relock(("0"):rep(40))
  res = clutch.restore()
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_eq(#res.installed, 0, Util.inspect(res))
  T.assert_true(not Fs.exists(dir), "nothing installed at an unlocked revision")
end)

T.finish()
