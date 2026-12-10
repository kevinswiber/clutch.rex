-- Origin URL drift: health() flags a checkout whose origin isn't the spec's URL, and update()
-- sets origin back to it. Also log() and profile(). Split from tests/Gitintegrity_spec.lua to keep
-- each file well under Rex's config-load limit.
--
--   tests/run.sh rex tests/git_origin_spec.lua
--   luajit tests/Gitorigin_spec.lua
--   lua5.4 tests/Gitorigin_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Git = require("clutch.manage.git")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("Gitorigin")

io.stderr:write("Running clutch.rex origin drift tests in " .. _VERSION .. "...\n")

T.test("origin drift: health flags it and update syncs origin; log and profile", function()
  local function repo(name, path, content)
    local dir = Util.join(T.tmp, "remote_" .. name)
    TestGit.import(dir, { { files = { [path] = content }, message = "initial commit" } })
    return { url = "file://" .. dir }
  end
  local repo_a = repo("plug-a", "lua/plug_a.lua", "return { version = 1 }\n")
  local repo_b = repo("plug-b", "lua/plug_b.lua", "return { version = 1 }\n")
  local opts = T.options(Util.join(T.tmp, "origin"))
  clutch.setup({ { url = repo_a.url, name = "plug-a" } }, opts)
  local inst = clutch.install()
  T.assert_eq(#inst.installed, 1, "no install failures: " .. Util.inspect(inst.failed))

  -- The spec now names another URL than the checkout's origin.
  clutch.setup({ { name = "plug-a", url = repo_b.url } }, opts)
  local h_drift = clutch.health()
  local saw_origin_warn = false
  for _, c in ipairs(h_drift.checks) do
    if c.label == "plug-a" and c.detail and c.detail:find("origin", 1, true) then
      saw_origin_warn = true
    end
  end
  T.assert_true(saw_origin_warn, "health() should flag origin URL drift")
  local upd_origin = clutch.update({ plugins = "plug-a" })
  T.assert_eq(#upd_origin.failed, 0, "update() should sync origin cleanly: " .. Util.inspect(upd_origin.failed))
  T.assert_eq(Git.get_origin(Config.plugins["plug-a"].dir), repo_b.url)

  -- Log & profile
  local logs = clutch.log({ plugins = "plug-a", limit = 5 })
  T.assert_true(logs["plug-a"] and #logs["plug-a"] >= 1)
  local prof = clutch.profile()
  T.assert_true(type(prof.setup_ms) == "number")
end)

T.finish()
