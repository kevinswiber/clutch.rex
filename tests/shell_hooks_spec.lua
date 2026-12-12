-- Shell hook management runs under rex do, outside the config-load deadline.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("shell_hooks")
local assert_true, assert_eq, tmp_root = T.assert_true, T.assert_eq, T.tmp

T.test("shell hooks: discovery, SHA-256 approval, tamper pause, revoke, declarative shell opt-in", function()
  local plug_dir = Util.join(tmp_root, "shell_plug")
  Fs.mkdir_p(Util.join(plug_dir, "lua"))
  Fs.mkdir_p(Util.join(plug_dir, "shell", "zsh"))
  Fs.mkdir_p(Util.join(plug_dir, "shell", "bash"))
  Fs.mkdir_p(Util.join(plug_dir, "shell", "fish", "conf.d"))

  Fs.write_file(Util.join(plug_dir, "lua", "shell_plug.lua"), "return { setup = function() end }\n")
  local zsh_hook = Util.join(plug_dir, "shell", "zsh", "hook.zsh")
  local bash_hook = Util.join(plug_dir, "shell", "bash", "hook.bash")
  local fish_hook = Util.join(plug_dir, "shell", "fish", "conf.d", "hook.fish")
  Fs.write_file(zsh_hook, "# zsh hook v1\n")
  Fs.write_file(bash_hook, "# bash hook v1\n")
  Fs.write_file(fish_hook, "# fish hook v1\n")

  local sh_root = Util.join(tmp_root, "root_shell")
  local sh_state = Util.join(tmp_root, "state_shell")
  local sh_cfg = Util.join(tmp_root, "cfg_shell")
  local sh_opts = {
    root = sh_root,
    state_dir = sh_state,
    config_dir = sh_cfg,
    lockfile = Util.join(sh_cfg, "clutch-lock.json"),
    actions = { enabled = false },
  }

  -- 1. Unspecified `shell`: discovered as `pending`, NOT sourced in init.*
  clutch.setup({ { dir = plug_dir, name = "shell_plug" } }, sh_opts)
  local st1 = clutch.shell.sync_loaders()
  assert_eq(#st1.pending, 1)
  assert_eq(#st1.changed, 0)
  local active1, state1 = clutch.shell.plugin_state("shell_plug")
  assert_eq(active1, false)
  assert_eq(state1, "pending")
  local init_zsh_1 = Fs.read_file(clutch.shell.loader_path("zsh")) or ""
  assert_true(not init_zsh_1:find("hook.zsh", 1, true), "pending hook must not be sourced")

  -- 2. Approve: SHA-256 pinned, sourced in init.zsh, init.bash, init.fish
  local ok_app, app_err = clutch.shell.approve("shell_plug")
  assert_true(ok_app, app_err)
  local active2, state2 = clutch.shell.plugin_state("shell_plug")
  assert_eq(active2, true)
  assert_eq(state2, "approved")
  local st2 = clutch.shell.status()
  assert_eq(#st2.pending, 0)
  assert_eq(st2.plugins[1].shells.zsh[1].state, "approved")
  local init_zsh_2 = Fs.read_file(clutch.shell.loader_path("zsh")) or ""
  local init_bash_2 = Fs.read_file(clutch.shell.loader_path("bash")) or ""
  local init_fish_2 = Fs.read_file(clutch.shell.loader_path("fish")) or ""
  assert_true(init_zsh_2:find("hook.zsh", 1, true) ~= nil, "approved zsh hook should be sourced")
  assert_true(init_bash_2:find("hook.bash", 1, true) ~= nil, "approved bash hook should be sourced")
  assert_true(init_fish_2:find("hook.fish", 1, true) ~= nil, "approved fish hook should be sourced")

  -- Managed `shell/` dir inside `root` must never be scheduled for cleanup
  require("clutch.core.spec").update_state()
  assert_eq(#Config.to_clean, 0, "managed shell/ directory must never be in Config.to_clean")

  -- 3. Modifying hook file pauses it (`changed`) and removes from init.zsh on sync
  Fs.write_file(zsh_hook, "# zsh hook v2 (modified)\n")
  local st3 = clutch.shell.sync_loaders()
  assert_eq(#st3.changed, 1, "modified hook must be flagged as changed")
  local active3, state3 = clutch.shell.plugin_state("shell_plug")
  assert_eq(active3, false)
  assert_eq(state3, "changed")
  local init_zsh_3 = Fs.read_file(clutch.shell.loader_path("zsh")) or ""
  assert_true(not init_zsh_3:find("hook.zsh", 1, true), "changed hook must be paused until re-approved")

  -- 4. Revoke removes approval
  assert_true(clutch.shell.revoke("shell_plug"))
  local st4 = clutch.shell.status()
  assert_eq(#st4.pending, 1)

  -- 5. Declarative per-shell spec (`shell = { zsh = true, bash = false }`)
  clutch.setup({ { dir = plug_dir, name = "shell_plug", shell = { zsh = true, bash = false } } }, sh_opts)
  local st5 = clutch.shell.sync_loaders()
  assert_eq(st5.plugins[1].shells.zsh[1].state, "enabled")
  assert_eq(st5.plugins[1].shells.bash[1].state, "disabled")
  assert_eq(st5.plugins[1].shells.fish[1].state, "pending")
  local init_zsh_5 = Fs.read_file(clutch.shell.loader_path("zsh")) or ""
  local init_bash_5 = Fs.read_file(clutch.shell.loader_path("bash")) or ""
  assert_true(init_zsh_5:find("hook.zsh", 1, true) ~= nil)
  assert_true(not init_bash_5:find("hook.bash", 1, true))
end)

T.finish()
