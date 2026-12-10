-- Update: a failed build after the checkout moved still counts as an update, and an explicit branch
-- that doesn't exist fails. Updates over local edits are in tests/update_dirty_spec.lua.
--
--   rex config check tests/update_spec.lua
--   luajit tests/update_spec.lua
--   lua5.4 tests/update_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Git = require("clutch.manage.git")
local Script = require("clutch.script")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("update")

io.stderr:write("Running clutch.rex update tests in " .. _VERSION .. "...\n")

T.test("an update whose build fails is reported as updated and failed, and reloads", function()
  local repo = T.make_repo("bf", "bf")
  local base = Util.join(T.tmp, "bf")
  local opts = T.options(base)
  local spec = { { url = repo.url, name = "bf", opts = {}, build = "test ! -f broken" } }
  T.load(spec, opts, { "bf" })
  T.assert_eq(#clutch.install().failed, 0)
  local bad = repo.commit("broken", "1\n")
  local res = clutch.update()
  T.assert_eq(Git.head_commit(Config.plugins.bf.dir), bad)
  T.assert_eq(#res.updated, 1, Util.inspect(res))
  T.assert_eq(res.updated[1].build_failed, true)
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(Script.changed("update", res), "the checkout moved: reload so the hold-back applies")
  T.assert_true(Script.failed("update", res), "the build failure still fails the run")
  local text = Script.format("update", res)
  T.assert_true(text:find("updated    bf", 1, true) and text:find("build failed", 1, true), text)
  T.assert_true(text:find("FAILED     bf", 1, true), text)
end)

T.test("an explicit branch that doesn't exist is an error for check and update", function()
  local repo = T.make_repo("br", "br")
  local base = Util.join(T.tmp, "br")
  local opts = T.options(base)
  T.load({ { url = repo.url, name = "br", opts = {} } }, opts, { "br" })
  T.assert_eq(#clutch.install().failed, 0)
  T.load({ { url = repo.url, name = "br", opts = {}, branch = "nope" } }, opts, { "br" })
  local chk = clutch.check()
  T.assert_eq(#chk.up_to_date, 0, Util.inspect(chk))
  T.assert_eq(#chk.failed, 1, Util.inspect(chk))
  T.assert_true(chk.failed[1].error:find("nope", 1, true), chk.failed[1].error)
  local upd = clutch.update()
  T.assert_eq(#upd.up_to_date, 0, Util.inspect(upd))
  T.assert_eq(#upd.failed, 1, Util.inspect(upd))
end)

T.finish()
