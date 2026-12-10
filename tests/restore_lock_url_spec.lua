-- Restore installs at the locked commit when the lockfile URL differs from the spec's, or fails.
-- Split from tests/restore_lock_spec.lua to keep each file well under Rex's config-load limit.
--
--   tests/run.sh rex tests/restore_lock_url_spec.lua
--   luajit tests/restore_lock_url_spec.lua
--   lua5.4 tests/restore_lock_url_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("restore_lock_url")

io.stderr:write("Running clutch.rex restore lock tests in " .. _VERSION .. "...\n")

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
