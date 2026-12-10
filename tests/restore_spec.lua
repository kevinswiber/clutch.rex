-- Restore: signature checks before the checkout, reporting what its install step did, and
-- `force=true` discarding local edits even when HEAD is already at the locked commit.
--
--   rex config check tests/restore_spec.lua
--   luajit tests/restore_spec.lua
--   lua5.4 tests/restore_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Script = require("clutch.script")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("restore")

io.stderr:write("Running clutch.rex restore tests in " .. _VERSION .. "...\n")

T.test("restore verifies the locked commit's signature before checking it out or building", function()
  local repo = T.make_repo("sig", "sig")
  local base = Util.join(T.tmp, "sig")
  local opts = T.options(base)
  local builds = 0
  local function spec(verify)
    return {
      {
        url = repo.url,
        name = "sig",
        opts = {},
        verify_signature = verify,
        build = function()
          builds = builds + 1
        end,
      },
    }
  end
  T.load(spec(false), opts, { "sig" })
  local locked = repo.head()
  T.assert_eq(#clutch.install().failed, 0)
  local newer = repo.commit("x.txt", "x\n")
  T.assert_eq(#clutch.update({ lockfile = false }).failed, 0)
  T.assert_eq(Git.head_commit(Config.plugins.sig.dir), newer)
  builds = 0

  -- The fixture's commits are unsigned, so a restore that checks signatures must refuse.
  T.load(spec(true), opts, { "sig" })
  local res = clutch.restore()
  T.assert_eq(#res.restored, 0, Util.inspect(res))
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(res.failed[1].error:find("Signature verification failed", 1, true), res.failed[1].error)
  T.assert_eq(Git.head_commit(Config.plugins.sig.dir), newer, "checkout unchanged")
  T.assert_eq(builds, 0, "no build ran")
  T.assert_true(locked ~= newer)
end)

T.test("restore reports plugins its install step installed or failed to install", function()
  local repo = T.make_repo("fresh", "fresh")
  local base = Util.join(T.tmp, "inst")
  local opts = T.options(base)
  local spec = {
    { url = repo.url, name = "fresh", opts = {} },
    { url = "file://" .. Util.join(T.tmp, "does-not-exist"), name = "gone", opts = {} },
  }
  T.load(spec, opts, { "fresh", "gone" })
  local res = clutch.restore()
  T.assert_eq(#res.installed, 1, Util.inspect(res))
  T.assert_eq(res.installed[1].name, "fresh")
  T.assert_eq(#res.failed, 1, Util.inspect(res.failed))
  T.assert_eq(res.failed[1].name, "gone")
  T.assert_true(Script.changed("restore", res), "a new install is a change (reload)")
  T.assert_true(Script.failed("restore", res), "a failed install fails the restore")
  local text = Script.format("restore", res)
  T.assert_true(text:find("installed  fresh", 1, true), text)
  T.assert_true(text:find("FAILED     gone", 1, true), text)
end)

T.test("force=true restore discards tracked edits at the locked commit and keeps untracked files", function()
  local repo = T.make_repo("edit", "edit")
  local base = Util.join(T.tmp, "edit")
  local opts = T.options(base)
  local spec = { { url = repo.url, name = "edit", opts = {} } }
  T.load(spec, opts, { "edit" })
  T.assert_eq(#clutch.install().failed, 0)
  local dir = Config.plugins.edit.dir
  local file = Util.join(dir, "lua", "edit", "init.lua")
  local original = Fs.read_file(file)
  Fs.write_file(file, "return 'local edit'\n")
  Fs.write_file(Util.join(dir, "notes.txt"), "mine\n")

  local res = clutch.restore()
  T.assert_eq(#res.unchanged, 1, "without force, a dirty checkout at the locked commit is left alone")
  T.assert_eq(Fs.read_file(file), "return 'local edit'\n")

  res = clutch.restore({ force = true })
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(#res.restored, 1, Util.inspect(res))
  T.assert_true(res.restored[1].discarded, "reports the discarded edits")
  T.assert_true(Script.changed("restore", res))
  T.assert_eq(Fs.read_file(file), original, "tracked edit discarded")
  T.assert_eq(Fs.read_file(Util.join(dir, "notes.txt")), "mine\n", "untracked file kept")
  T.assert_eq(Git.info(dir).dirty, false)
end)

T.finish()
