-- Check for Updates leaves the plugin repo as it found it: no FETCH_HEAD, and its fetched refs
-- live in a namespace of its own that it removes afterwards (with the shared one older versions
-- used). Other checks' namespaces are kept however old: that check may only be paused.
--
--   rex config check tests/check_spec.lua
--   luajit tests/check_spec.lua
--   lua5.4 tests/check_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("check")

io.stderr:write("Running clutch.rex check tests in " .. _VERSION .. "...\n")

T.test("check writes no FETCH_HEAD and removes its refs, keeping other checks' however old", function()
  local repo = T.make_repo("ck", "ck")
  local opts = T.options(Util.join(T.tmp, "ck"))
  T.load({ { url = repo.url, name = "ck", opts = {} } }, opts, { "ck" })
  T.assert_eq(#clutch.install().failed, 0)
  local dir = Config.plugins.ck.dir
  local old = repo.head()
  local new = repo.commit("x.txt", "x\n")
  os.remove(Util.join(dir, ".git", "FETCH_HEAD"))
  -- Left by an older clutch.rex (shared namespace), by a check that started long ago (dead, or
  -- paused and about to resume), and by one running right now.
  local paused = "refs/clutch/check/1000-paused/heads/main"
  local live = ("refs/clutch/check/%d-live/heads/main"):format(os.time())
  for _, ref in ipairs({ "refs/clutch/check/heads/main", "refs/clutch/check/tags/v1", paused, live }) do
    TestGit.run(dir, { "update-ref", ref, old })
  end

  local res = clutch.check()
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(#res.updates, 1, Util.inspect(res))
  T.assert_eq(res.updates[1].target, new:sub(1, 7))
  T.assert_true(not Fs.exists(Util.join(dir, ".git", "FETCH_HEAD")), "FETCH_HEAD not written")
  local refs = TestGit.run(dir, { "for-each-ref", "--format=%(refname)", "refs/clutch/" })
  T.assert_eq(refs, paused .. "\n" .. live, "only the other checks' refs are left")
end)

T.finish()
