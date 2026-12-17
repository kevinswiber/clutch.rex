-- Revision grants and per-shell digest approvals have separate lifetimes.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir
  .. "/lua/?.lua;"
  .. root_dir
  .. "/lua/?/init.lua;"
  .. root_dir
  .. "/tests/?.lua;"
  .. package.path

local Fs = require("clutch.core.fs")
local Shell = require("clutch.manage.shell")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.revision").new("rev_shell")
local eq, check = T.assert_eq, T.assert_true

T.test("shell=true cannot put a live checkout into a loader in review mode", function()
  local repo, _, reload, _, spec = T.fixture("hooks")
  repo.commit("shell/bash/hook.bash", "echo one\n")
  spec[1].shell = true
  local p = reload()
  T.install(p)
  p = reload()
  local function loader()
    local text = Fs.read_file(Shell.loader_path("bash")) or ""
    check(not text:find(p.dir, 1, true), "a shell loader references a live checkout")
    return text
  end
  local active, state = Shell.plugin_state(p.name, "bash")
  eq(active, false)
  eq(state, "pending")
  check(not loader():find(Shell.hooks_dir(), 1, true))
  assert(Shell.review(p.name))
  assert(Shell.approve(p.name, "bash"))
  eq(Shell.plugin_state(p.name, "bash"), true)
  check(loader():find(Shell.hooks_dir(), 1, true))
  T.decide(p, "revoke")
  p = reload()
  eq(rawget(_G, "__hooks"), nil)
  eq(Shell.plugin_state(p.name, "bash"), true)
  check(loader():find(Shell.hooks_dir(), 1, true))
  T.grant(p, "current")
  repo.commit("shell/bash/hook.bash", "echo two\n")
  T.grant(p, "update")
  local result = clutch.update()
  eq(#result.failed, 0, Util.inspect(result))
  active, state = Shell.plugin_state(p.name, "bash")
  eq(active, false)
  eq(state, "changed")
  check(not loader():find(Shell.hooks_dir(), 1, true))
end)

T.test("a separately approved metadata hook survives a held revision", function()
  local repo, p, reload = T.fixture("listed")
  repo.commit("extras/hook.bash", "echo still-approved\n")
  repo.commit("clutch.lua", 'return { shell = { bash = "extras/hook.bash" } }\n')
  T.install(p)
  p = reload()
  assert(Shell.review(p.name))
  assert(Shell.approve(p.name, "bash"))
  T.decide(p, "revoke")
  p = reload()
  check(p._.pkg_unavailable)
  eq(p._.pkg_shell, nil)
  eq(Shell.plugin_state(p.name, "bash"), true)
  local loader = assert(Fs.read_file(Shell.loader_path("bash")))
  check(loader:find(Shell.hooks_dir(), 1, true))
  assert(Shell.revoke(p.name, "bash"))
  eq(Shell.plugin_state(p.name, "bash"), false)
end)

T.finish()
