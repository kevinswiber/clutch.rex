-- Line endings: clutch.rex's own git commands check files out byte for byte, whatever
-- `core.autocrlf` the user's or the checkout's git configuration asks for.
--
--   tests/run.sh rex tests/line_endings_spec.lua
--   luajit tests/line_endings_spec.lua
--   lua5.4 tests/line_endings_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("line_endings")

io.stderr:write("Running clutch.rex line ending tests in " .. _VERSION .. "...\n")

T.test("an update writes files as committed when the checkout's git config asks for CRLF", function()
  local repo = T.make_repo("le", "le")
  local base = Util.join(T.tmp, "le")
  T.load({ { url = repo.url, name = "le", opts = {} } }, T.options(base), { "le" })
  T.assert_eq(#clutch.install().failed, 0)
  local dir = Config.plugins.le.dir

  -- What Git for Windows sets for every repository; here, for this checkout only.
  TestGit.run(dir, { "config", "core.autocrlf", "true" })
  local changed = "local M = {}\nfunction M.setup() end\nreturn M\n"
  local added = "export LE=1\nexport LE_TWO=2\n"
  repo.commit("lua/le/init.lua", changed)
  local tip = repo.commit("shell/env.sh", added)

  local res = clutch.update()
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(Git.head_commit(dir), tip)
  T.assert_eq(Fs.read_file(Util.join(dir, "lua", "le", "init.lua")), changed, "a changed file")
  T.assert_eq(Fs.read_file(Util.join(dir, "shell", "env.sh")), added, "a new file")
  T.assert_eq(#clutch.update().failed, 0, "and the checkout doesn't count as edited afterwards")
end)

T.finish()
