-- Drive the desktop's real actions through both sides of the host picker. A
-- standalone run also exercises the RPC and both viewers on a scratch server.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir
  .. "/lua/?.lua;"
  .. root_dir
  .. "/lua/?/init.lua;"
  .. root_dir
  .. "/tests/?.lua;"
  .. package.path

local clutch = require("clutch")
local Config = require("clutch.core.config")
local Desktop = require("clutch.desktop")
local Fs = require("clutch.core.fs")
local Host = require("clutch.host")
local Job = require("clutch.manage.job")
local Manage = require("clutch.manage")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local Server = require("helpers.server")
local T = require("helpers.build").new("host")
local eq, check = T.assert_eq, T.assert_true

local here = Platform.windows and "This PC" or "This Mac"
local desktop =
  { origin = "palette", server = "ubuntu", client_id = "mac", session_id = "session:1", block_id = "block:2" }
local listener = "unix:///session-host.sock"

-- The same app has different client IDs on the two servers. Only the host that
-- received client.action may supply an address, start a viewer or change plugins.
local function fixture(fn, ui)
  local saved, undo = rex, {}
  local f = {
    menus = {},
    calls = {},
    jobs = {},
    panes = {},
    warnings = {},
    choices = {},
    instance = "server-1",
    client = "there",
    actions = {},
  }
  local remote = false
  local function replace(t, k, v)
    local old = t[k]
    undo[#undo + 1] = function()
      t[k] = old
    end
    t[k] = v
  end
  local function relay(method, request)
    eq(method, "client.action")
    eq(request.action, "clutch")
    eq(request.session_id, desktop.session_id)
    eq(request.block_id, desktop.block_id)
    check(not request.origin and not request.server and not request.servers and not request.client_id)
    local args = request.args
    f.calls[#f.calls + 1] = args
    if f.fail then
      return f.fail(args)
    end
    remote = true
    local ok, result = pcall(f.actions.clutch.run, {
      origin = "api",
      session_id = request.session_id,
      block_id = request.block_id,
      client_id = f.client,
    }, args)
    remote = false
    if not ok then
      return nil, result
    end
    return { result = result, client_actions = { { action = "never replay" } } }
  end
  local fake = {
    exec = saved and saved.exec,
    log = function(level, msg)
      if level == "warn" then
        f.warnings[#f.warnings + 1] = msg
      end
    end,
    action = function(spec)
      f.actions[spec.name] = spec
    end,
    server = function(label)
      eq(label, "ubuntu")
      return { call = relay }
    end,
    call = function(method)
      check(remote or f.local_pane, "desktop tried to use the session's listener")
      eq(method, "server.status")
      return { instance_id = f.instance, listeners = { { primary = true, endpoint = listener } } }
    end,
    layout = {
      block = function(b)
        return b
      end,
    },
    session = {
      new_layer = function(layer)
        check(remote or f.local_pane, "the desktop tried to open a local command on Ubuntu")
        f.panes[#f.panes + 1] = table.concat(layer.layout.options.command, " ")
        eq(layer.focus, not remote)
        local json = f.panes[#f.panes]:match(" %-%-args (.+)$")
        if json then
          local args = assert(Util.json_decode(json))
          eq(args.defer_focus == true, remote == true)
          eq(args.back_client, f.client)
        else
          eq(f.panes[#f.panes]:find("defer_focus=true", 1, true) ~= nil, remote == true)
        end
        if not f.no_pane then
          return {}
        end
      end,
    },
    ui = {
      input = function(prompt)
        check(not remote, "the desktop must own the review token input")
        f.input = prompt
        if not f.token then
          return nil, "cancelled"
        end
        return f.token
      end,
      pick = function(menu)
        check(not remote, "the desktop must own pickers")
        f.menus[#f.menus + 1] = menu
        local choice = table.remove(f.choices, 1)
        if type(choice) == "function" then
          choice = choice(menu)
        end
        if choice then
          return choice
        end
        return nil, "cancelled"
      end,
    },
  }
  function f.run(name, choices, args, ctx)
    f.choices = choices
    return f.actions[name].run(ctx or desktop, args)
  end
  function f.on_host()
    check(remote, "operation used the desktop")
  end
  f.replace = replace
  function f.respond(response)
    f.fail = response
  end
  -- The fake implements only what the actions below use.
  ---@diagnostic disable-next-line: assign-type-mismatch
  _G.rex = fake
  replace(Process, "find_rex_cli", function()
    return "/bin/rex"
  end)
  replace(Job, "start", function(cmd, args, opts)
    f.jobs[#f.jobs + 1] = { cmd = cmd, args = args, ctx = opts.ctx, remote = remote }
    return { started = true, cmd = cmd, id = "1-2-3" }
  end)
  local ok, err = pcall(function()
    clutch.setup({}, T.options(T.tmp, { actions = { enabled = true }, ui = ui }))
    fn(f)
  end)
  _G.rex = saved
  for i = #undo, 1, -1 do
    undo[i]()
  end
  if not ok then
    error(err, 0)
  end
end

local function press_enter(menu)
  return menu.items[1].id
end

T.test("every interactive command offers the session host first and Escape cancels", function()
  fixture(function(f)
    eq(Config.options.ui.host, "ask")
    for name, spec in pairs(f.actions) do
      local before = #f.calls
      f.run(name, {})
      eq(#f.calls, before + 1)
      eq(f.calls[#f.calls].host_op, "probe")
      local menu = f.menus[#f.menus]
      eq(menu.title, spec.title)
      eq(menu.items[1].id, "remote")
      eq(menu.items[1].title, "ubuntu")
      eq(menu.items[1].subtitle, "1 plugin · Current session")
      eq(menu.items[2].id, "local")
      eq(menu.items[2].title, here)
      eq(menu.items[2].subtitle, "1 plugin · Reports in Clutch session")
    end
    eq(#f.jobs, 0)
    eq(#f.panes, 0)
    local n = #f.menus
    f.run("clutch_sync", {}, nil, { origin = "api", server = "ubuntu" })
    f.local_pane = true
    f.run("clutch_log", {}, nil, { origin = "palette" })
    eq(#f.panes, 1)
    check(not f.panes[1]:find("host="))
    eq(#f.menus, n)
    eq(#f.jobs, 1)
    check(not f.jobs[1].remote)
  end)
end)

T.test("current skips only the host choice for palette commands and keys", function()
  fixture(function(f)
    f.run("clutch_status", {})
    eq(f.calls[1].host_op, "probe")
    eq(f.calls[2].host_op, "report")
    check(f.panes[1]:find("host=ubuntu", 1, true))
    local key = Util.deepcopy(desktop)
    key.origin = "key"
    f.run("clutch_sync", {}, nil, key)
    eq(#f.menus, 0)
    eq(#f.jobs, 1)
    check(f.jobs[1].remote)
    eq(f.jobs[1].ctx.listener, listener)
    f.replace(Manage, "status", function()
      f.on_host()
      return { plugins = {}, root = "/remote", to_clean = {} }
    end)
    f.replace(Job, "last", function()
      f.on_host()
    end)
    f.run("clutch", { "status" })
    eq(#f.menus, 1)
    eq(f.menus[1].title, "Remote · ubuntu · Plugins (clutch)")
    eq(#f.panes, 3)
    for _, command in ipairs(f.panes) do
      check(command:find("back_client=" .. f.client, 1, true))
    end

    local calls = #f.calls
    f.local_pane = true
    f.run("clutch_sync", {}, nil, { origin = "palette" })
    f.run("clutch_sync", {}, nil, { origin = "api", server = "ubuntu" })
    eq(#f.calls, calls)
    eq(#f.jobs, 3)
    check(not f.jobs[2].remote and not f.jobs[3].remote)
    eq(#f.panes, 4)
  end, { host = "current", pane = { cross_host = "picker" } })
end)

T.test("Health in the picker says which blocks the session host runs, from the status it already has", function()
  fixture(function(f)
    local dir = Util.join(T.tmp, "local", "weather")
    assert(Fs.write_file(Util.join(dir, "bin", "p"), "#!/bin/sh\n"))
    clutch.setup({ { name = "weather", dir = dir, block = "bin/p" } }, T.options(T.tmp))
    Config.plugins.weather._.block = { name = "clutch.weather", program = "bin/p", declared = true }
    local asked, during = 0, {}
    f.replace(rex, "call", function(method)
      f.on_host()
      eq(method, "server.status")
      asked = asked + 1
      return {
        instance_id = f.instance,
        listeners = { { primary = true, endpoint = listener } },
        plugins = { { name = "clutch.weather", pid = 7 } },
      }
    end)
    local serve = Host.serve
    f.replace(Host, "serve", function(ctx, args)
      local before = asked
      local ok, reply = pcall(serve, ctx, args)
      during[args.host_op] = asked - before
      return ok and reply or error(reply, 0)
    end)
    -- No pane opens on the session host, so the desktop shows the answer.
    f.no_pane = true
    f.run("clutch_health", { "remote" })
    local shown = Util.inspect(f.menus[#f.menus])
    check(shown:find("block running when Rex was asked (pid 7)", 1, true), shown)
    eq(during.health, 1)

    -- The connection is still checked first.
    local host = { name = "ubuntu", host = rex.server("ubuntu"), instance = "server-0", client = f.client }
    local ctx = { origin = "palette", server = "ubuntu", session_id = desktop.session_id, block_id = desktop.block_id }
    ctx.target = host
    local ok, err = pcall(Host.call, ctx, "health")
    check(not ok and tostring(err):find("connection changed"), err)
  end)
end)

T.test("current never falls back to the desktop when the remote is unavailable or changes", function()
  fixture(function(f)
    f.respond(function()
      error("offline")
    end)
    local ok, err = pcall(f.run, "clutch_sync", {})
    check(not ok and tostring(err):find("Cannot reach a compatible Clutch on ubuntu"), err)
    f.respond(function(args)
      if args.host_op == "probe" then
        f.respond(nil)
        return { result = { protocol = 1, instance = f.instance, client = "stale", count = 1 } }
      end
      error("unexpected request")
    end)
    ok, err = pcall(f.run, "clutch_sync", {})
    check(not ok and tostring(err):find("connection changed"), err)
    eq(#f.menus, 0)
    eq(#f.jobs, 0)
    eq(#f.panes, 0)
  end, { host = "current" })
end)

T.test("invalid host and viewer preferences warn and keep the user in the picker", function()
  fixture(function(f)
    eq(#f.warnings, 2)
    check(f.warnings[1]:find("ui.host", 1, true))
    check(f.warnings[2]:find("ui.pane.cross_host", 1, true))
    f.run("clutch_sync", {})
    eq(#f.jobs, 0)
    eq(f.menus[1].items[2].subtitle, "1 plugin · Reports in picker")
  end, { host = "currnet", pane = { cross_host = "typo" } })
end)

T.test("a remote key action starts once, forwards options and follows the right run", function()
  fixture(function(f)
    local key = Util.deepcopy(desktop)
    key.origin = "key"
    f.run("clutch_sync", { press_enter }, { plugin = "one", reload = false, force = true }, key)
    eq(#f.jobs, 1)
    local j = f.jobs[1]
    check(j.remote)
    eq(j.cmd, "sync")
    eq(j.args.plugin, "one")
    eq(j.args.reload, false)
    eq(j.args.force, true)
    eq(j.ctx.server, nil)
    eq(j.ctx.listener, listener)
    eq(#f.menus, 1)
    check(f.panes[1]:find("--server " .. listener, 1, true))
    check(f.panes[1]:find("do -s session:1 ", 1, true))
    check(not f.panes[1]:find("block:2", 1, true))
    check(f.panes[1]:find("host=ubuntu job=1-2-3", 1, true))
    f.run("clutch_sync", { "local" }, nil, key)
    check(not f.jobs[2].remote and f.jobs[2].ctx == key)
    eq(#f.panes, 1)
    eq(f.menus[3].title, here .. " · Plugins: Sync")
  end)
end)

T.test("only the initiating desktop queues the verified session for a local report or run", function()
  fixture(function(f)
    eq(Config.options.ui.pane.cross_host, "session")
    local views, selected = {}, {}
    local response = '{"session_id":"session:desktop","window_id":"window:plugins"}'
    f.replace(rex, "client", {
      queue = function(name, args)
        eq(name, "session.select")
        eq(args.session_id, "session:desktop")
        eq(args.window_id, "window:plugins")
        selected[#selected + 1] = args
      end,
    })
    f.replace(Process, "_backend", {
      exec = function(argv, opts)
        check(table.concat(argv, " "):find("cmd=desktop", 1, true))
        eq(opts.env.REX_SERVER, false)
        eq(opts.env.REX_BLOCK, false)
        local input = assert(Util.json_decode(opts.stdin))
        eq(input.client, "mac")
        check(not input.session_id and not input.block_id and not input.server)
        views[#views + 1] = input.view
        return { ok = true, stdout = response }
      end,
    })
    f.run("clutch_log", { "local" }, { plugin = "one", limit = 4 })
    f.run("clutch_sync", { "local" })
    eq(#selected, 2)
    eq(#views, 2)
    eq(views[1].report, "log")
    eq(views[1].plugin, "one")
    eq(views[1].limit, 4)
    eq(views[2].job, "1-2-3")
    eq(#f.jobs, 1)
    eq(#f.panes, 0)
    eq(#f.calls, 2)
    response = '{"session_id":"","window_id":"window:plugins"}'
    check(not require("clutch.desktop").open(desktop, { report = "status" }, {}))
    f.run("clutch_status", { "remote" })
    eq(#f.panes, 1)
    eq(#selected, 2)
    f.replace(Process, "_backend", {
      exec = function()
        return { ok = false }
      end,
    })
    f.run("clutch_sync", { "local" })
    eq(#selected, 2)
    eq(#f.jobs, 2)
    eq(f.menus[#f.menus].title, here .. " · Plugins: Sync")
  end)
end)

T.test("cross_host picker keeps desktop reports and runs in the picker without changing same-host panes", function()
  fixture(function(f)
    local launches = 0
    f.replace(Desktop, "open", function()
      launches = launches + 1
      return true
    end)
    f.replace(Manage, "log", function()
      return { one = { { short = "abc", subject = "desktop commit", author = "A", date = "now" } } }
    end)
    f.run("clutch_log", { "local" }, { plugin = "one" })
    eq(launches, 0)
    eq(f.menus[1].items[2].subtitle, "1 plugin · Reports in picker")
    eq(f.menus[2].title, here .. " · Log: one")
    eq(f.menus[2].items[1].title, "abc  desktop commit")
    local key = Util.deepcopy(desktop)
    key.origin = "key"
    f.run("clutch_sync", { "local" }, nil, key)
    eq(launches, 0)
    eq(#f.jobs, 1)
    check(not f.jobs[1].remote)
    eq(f.menus[4].title, here .. " · Plugins: Sync")
    eq(#f.panes, 0)
    eq(#f.calls, 2)

    f.run("clutch_status", { press_enter })
    check(f.panes[1]:find("host=ubuntu", 1, true))
    f.local_pane = true
    f.run("clutch_status", {}, nil, { origin = "palette", client_id = "client:local" })
    eq(#f.panes, 2)
    check(f.panes[2]:find("back_client=client:local", 1, true))
    check(not f.panes[2]:find("host=", 1, true))
  end, { pane = { cross_host = "picker" } })
end)

T.test("custom pane bounds retain the session default and pane=false disables it", function()
  fixture(function(f)
    local bounds
    f.replace(Desktop, "open", function(_, _, b)
      bounds = b
      return true
    end)
    f.run("clutch_status", { "local" })
    eq(bounds[1], 0.25)
    eq(#f.menus, 1)
  end, { pane = { bounds = { 0.25, 0, 0.5, 1 } } })
  fixture(function(f)
    f.run("clutch_sync", { "local" })
    eq(f.menus[1].items[2].subtitle, "1 plugin · Reports in picker")
    eq(f.menus[2].title, here .. " · Plugins: Sync")
    eq(#f.panes, 0)
  end, { pane = false })
end)

T.test("nested management, dry runs, picker fallback and reload use only the selected installation", function()
  fixture(function(f)
    f.replace(Manage, "status", function()
      f.on_host()
      local p = { name = "there", installed = true, full_commit = string.rep("a", 40) }
      return { plugins = { p }, root = "/remote", to_clean = {} }
    end)
    f.replace(Job, "last", function()
      f.on_host()
    end)
    f.run("clutch", { "remote", "plugin", "plugin:there", "update" })
    eq(f.jobs[1].args.plugin, "there")
    check(f.jobs[1].remote)
    for i = 2, 4 do
      check(f.menus[i].title:find("Remote · ubuntu", 1, true))
    end
    f.run("clutch_clean", { "remote" }, { dry_run = true })
    eq(#f.jobs, 1)
    check(f.panes[2]:find("report=clean", 1, true))
    check(f.panes[2]:find("do -s session:1 ", 1, true))
    f.run("clutch", { "remote", "plugin", "plugin:there", "preview" })
    eq(#f.jobs, 2)
    local preview = f.jobs[2]
    check(preview.remote)
    eq(preview.cmd, "check")
    eq(preview.args.plugin, "there")
    eq(preview.args.preview, true)
    eq(preview.ctx.listener, listener)
    eq(f.calls[#f.calls - 1].host_op, "preview")
    check(f.panes[3]:find("host=ubuntu job=1-2-3", 1, true))
    f.no_pane = true
    f.replace(Manage, "log", function(opts)
      f.on_host()
      eq(opts.limit, 4)
      eq(opts.plugins, "there")
      return { there = { { short = "abc", subject = "remote commit", author = "A", date = "now" } } }
    end)
    f.run("clutch_log", { "remote" }, { plugin = "there", limit = 4 })
    eq(f.menus[#f.menus].title, "Remote · ubuntu · Log: there")
    eq(f.menus[#f.menus].items[1].title, "abc  remote commit")
    f.replace(Manage, "reload_config", function(opts)
      f.on_host()
      eq(opts.server, listener)
      return { reloaded = false, error = "reload failed" }
    end)
    f.run("clutch", { "remote", "reload" })
    eq(f.menus[#f.menus].items[1].subtitle, "reload failed")
  end)
end)

T.test("revision reviews and explicit decisions go only to the chosen host", function()
  fixture(function(f)
    f.replace(Manage, "status", function()
      f.on_host()
      return { root = "/plugins", plugins = { { name = "null", installed = true, revision = true } }, to_clean = {} }
    end)
    f.run("clutch_revision", { "remote", "review:null" })
    local review = f.jobs[1]
    eq(review.cmd, "revision")
    eq(review.args.target, "update")
    eq(review.args.action, "review")
    eq(review.args.plugin, "null")
    check(review.remote)
    eq(review.ctx.listener, listener)
    eq(f.calls[#f.calls - 1].host_op, "revision")
    local args = assert(Util.json_decode(f.panes[1]:match(" %-%-args (.+)$")))
    eq(args.cmd, "review")
    eq(args.review, "update")
    eq(args.plugin, "null")
    eq(args.instance, f.instance)
    eq(args.job, "1-2-3")
    check(args.site and args.job_state)
    local function manual(action, confirm)
      f.run("clutch", { "remote", "plugin", "plugin:null", "revision", action, confirm })
    end
    manual("approve")
    eq(#f.jobs, 1, "cancelled token prompt")
    check(f.input.title:find("ubuntu", 1, true))
    f.token = string.rep("a", 64)
    for _, action in ipairs({ "approve", "skip" }) do
      manual(action)
      local job = f.jobs[#f.jobs]
      eq(job.args.plugin, "null")
      eq(job.args.action, action)
      eq(job.args.token, f.token)
      eq(job.ctx.listener, listener)
      check(job.remote)
    end
    manual("revoke", "cancel")
    eq(#f.jobs, 3)
    manual("revoke", "confirm")
    eq(f.jobs[4].args.action, "revoke")
    check(f.jobs[4].remote)
    manual(function(menu)
      eq(menu.items[2].title, "Check for changes")
      return menu.items[2].id
    end)
    eq(f.jobs[5].args.target, "update")
    check(f.jobs[5].remote)
  end)
end)

T.test("review queue prioritizes pending decisions and only offers a bound Build", function()
  fixture(function(f)
    f.replace(Manage, "status", function()
      f.on_host()
      return {
        root = "/plugins",
        to_clean = {},
        review_site = "site",
        plugins = {
          { name = "active", installed = true, revision = true },
          {
            name = "built",
            installed = true,
            revision = true,
            needs_build = "pending",
            has_build = true,
            revision_grant = "grant",
          },
          { name = "dev", installed = true, revision = true, dev = true },
          { name = "local", installed = true, local_plugin = true },
          { name = "held", installed = true, revision = true, needs_approval = true },
          { name = "new", installed = false, revision = true },
        },
      }
    end)
    f.run("clutch_revision", {
      "remote",
      function(menu)
        eq(#menu.items, 4)
        eq(menu.items[1].title, "Review installed · held")
        eq(menu.items[2].title, "Review install · new")
        eq(menu.items[3].title, "Build approved revision · built")
        eq(menu.items[4].title, "Check for changes · active")
        return menu.items[3].id
      end,
    })
    eq(#f.jobs, 1)
    eq(f.jobs[1].args.grant, "grant")
    eq(f.jobs[1].args.site, "site")
    eq(f.jobs[1].args.plugin, "built")
    check(f.jobs[1].remote)
    check(f.panes[1]:find("cmd=watch", 1, true))
    f.no_pane = true
    f.run("clutch", {
      "remote",
      function(menu)
        eq(menu.items[2].id, "revisions")
        eq(menu.items[2].detail, "2 to review")
        return "revisions"
      end,
      "review:held",
    })
    eq(#f.jobs, 2, "no decision when the pane can't open")
    eq(f.jobs[2].args.action, "review")
    eq(f.jobs[2].args.target, "current")
    eq(f.menus[#f.menus].items[1].title, "Started in the background")
    check(f.menus[#f.menus].items[1].subtitle:find("manual decision"))
  end)
end)

T.test("the picker lists the review of a block beside its plugin's build", function()
  fixture(function(f)
    f.no_pane = true
    local plugin = {
      name = "both",
      installed = true,
      revision = true,
      revision_grant = ("a"):rep(64),
      has_build = true,
      needs_build = "pending",
      block_approval = "Block approval required",
      needs_block_approval = true,
    }
    f.replace(Manage, "status", function()
      f.on_host()
      return { root = "/plugins", to_clean = {}, review_site = "site", plugins = { plugin } }
    end)
    local menu
    f.run("clutch_revision", {
      "remote",
      function(shown)
        menu = shown
        return shown.items[1].id
      end,
    })
    eq(#menu.items, 2)
    eq(menu.items[1].title, "Review installed · both")
    eq(menu.items[1].subtitle, "Block approval required")
    eq(menu.items[1].detail, "block needs approval")
    eq(menu.items[2].title, "Build approved revision · both")
    eq(menu.items[2].subtitle, "pending")
    eq(menu.items[2].detail, "needs build")
    eq(f.jobs[1].args.action, "review")
    eq(f.jobs[1].args.target, "current")

    -- No review can settle a command that is too long, so none is due. One can still be started.
    plugin.needs_build, plugin.needs_block_approval, plugin.block_approval = nil, nil, "too long"
    f.run("clutch_revision", {
      "remote",
      function(shown)
        menu = shown
        return nil
      end,
    })
    eq(#menu.items, 1)
    eq(menu.items[1].title, "Check for changes · both")
    eq(menu.items[1].subtitle, "too long")
    eq(menu.items[1].detail, "check block")
  end)
end)

T.test("the picker keeps a deferred build and an approved update on the same plugin distinct", function()
  fixture(function(f)
    f.no_pane = true
    local pending = {
      name = "both",
      installed = true,
      revision = true,
      revision_grant = ("a"):rep(64),
      full_commit = ("b"):rep(40),
      approved_proposal = { target = "update", commit = ("c"):rep(40) },
      needs_build = "pending",
      has_build = true,
    }
    f.replace(Manage, "status", function()
      f.on_host()
      return { root = "/plugins", to_clean = {}, review_site = "site", plugins = { pending } }
    end)
    local function select_row(index)
      f.run("clutch_revision", {
        "remote",
        function(menu)
          eq(#menu.items, 2)
          eq(menu.items[1].title, "Build approved revision · both")
          eq(menu.items[2].title, "Recheck Update · both")
          check(menu.items[1].id ~= menu.items[2].id)
          return menu.items[index].id
        end,
      })
      local job = f.jobs[#f.jobs]
      check(job.remote)
      eq(job.args.plugin, "both")
      eq(job.args.site, "site")
      eq(job.args.token, nil)
      return job.args
    end
    local review = select_row(2)
    eq(review.action, "review")
    eq(review.target, "update")
    eq(review.grant, nil)
    local build = select_row(1)
    eq(build.action, "build")
    eq(build.grant, pending.revision_grant)
    eq(build.target, nil)
    eq(#f.jobs, 2)
    pending.needs_build, pending.approved_proposal = nil, nil
    f.run("clutch_revision", {
      "remote",
      function(menu)
        check(menu.placeholder:find("More targets in Plugins: Manage", 1, true))
        eq(menu.items[1].title, "Check for changes · both")
      end,
    })
    eq(#f.jobs, 2)
  end)
end)

T.test("approved proposals offer a host-bound recheck without counting another decision", function()
  fixture(function(f)
    local waiting = {
      { name = "new", installed = false, revision = true },
      { name = "updated", installed = true, revision = true },
      { name = "locked", installed = false, revision = true, locked_commit = "bbbbbbb" },
    }
    for i, target in ipairs({ "install", "update", "restore" }) do
      waiting[i].approved_proposal = { target = target, commit = ("b"):rep(40) }
    end
    f.replace(Manage, "status", function()
      f.on_host()
      return { root = "/plugins", to_clean = {}, review_site = "site", plugins = waiting }
    end)
    f.run("clutch", {
      "remote",
      function(menu)
        eq(menu.items[2].id, "revisions")
        eq(menu.items[2].detail, nil)
        check(menu.items[2].subtitle:find("3 approved", 1, true))
        check(not menu.items[2].subtitle:find("0 to", 1, true))
        return "revisions"
      end,
      function(menu)
        eq(#menu.items, 3)
        for i, op in ipairs({ "Restore", "Install", "Update" }) do
          local row = menu.items[i]
          check(row.title:find("Recheck " .. op, 1, true), row.title)
          check(row.subtitle:find(("b"):rep(12), 1, true), row.subtitle)
          check(row.subtitle:find("Run " .. op .. " separately", 1, true), row.subtitle)
        end
        return menu.items[1].id
      end,
    })
    eq(#f.jobs, 1)
    eq(f.jobs[1].args.site, "site")
    eq(f.jobs[1].args.action, "review")
    eq(f.jobs[1].args.target, "restore")
    eq(f.jobs[1].args.plugin, "locked")
    check(f.jobs[1].remote)
    waiting[2].revision_hold = "tracked files changed"
    f.run("clutch_revision", {
      "remote",
      function(menu)
        eq(menu.items[3].detail, "check revision")
        eq(menu.items[3].subtitle, waiting[2].revision_hold)
        return nil
      end,
    })
    eq(#f.jobs, 1)
  end)
end)

T.test("a host without revision support gets no fallback operation", function()
  fixture(function(f)
    local ok, err = pcall(f.run, "clutch_revision", {
      function()
        f.respond(function(args)
          eq(args.host_op, "revision")
          return nil, "Invalid Clutch host operation"
        end)
        return "remote"
      end,
    }, { plugin = "one", action = "approve", token = string.rep("a", 64) })
    check(not ok and tostring(err):find("Invalid Clutch host operation"), err)
    eq(#f.calls, 2)
    eq(#f.jobs, 0)
  end)
end)

T.test("a host without preview support never gets an ordinary check as a fallback", function()
  fixture(function(f)
    local ok, err = pcall(f.run, "clutch_check", {
      function()
        f.respond(function(args)
          eq(args.host_op, "preview")
          return nil, "Invalid Clutch host operation"
        end)
        return "remote"
      end,
    }, { plugin = "one", preview = true })
    check(not ok and tostring(err):find("Invalid Clutch host operation"), err)
    eq(#f.calls, 2)
    eq(#f.jobs, 0)
  end)
end)

T.test("shell overview, review, approval and revocation stay with the plugin", function()
  fixture(function(f)
    local changed = {}
    f.replace(Manage, "shell_status", function()
      f.on_host()
      return {
        plugins = { { name = "one", shells = { fish = { { state = "pending" } } } } },
        snippets = { fish = "source /remote/init.fish" },
        loader_dir = "/remote",
      }
    end)
    for _, action in ipairs({ "approve", "revoke" }) do
      f.replace(Manage, "shell_" .. action, function(name)
        f.on_host()
        eq(name, "one")
        changed[#changed + 1] = action
        return true
      end)
    end
    f.run("clutch_shell", { "remote", "plugin:one", "review" })
    local request = assert(Util.json_decode(assert(f.panes[1]:match(" %-%-args (.+)$"))))
    eq(request.report, "shell")
    eq(request.plugin, "one")
    eq(request.host, "ubuntu")
    f.run("clutch_shell", { "remote", "plugin:one", "approve", "overview" })
    check(f.panes[2]:find("report=shell", 1, true))
    f.run("clutch_shell", { "remote", "plugin:one", "revoke" })
    eq(table.concat(changed, ","), "approve,revoke")
    eq(f.menus[#f.menus].title, "Remote · ubuntu · Shell Hooks: one")
    f.replace(Manage, "shell_approve", function()
      f.on_host()
      return false, "snapshot failed", true
    end)
    f.run("clutch_shell", { "remote", "plugin:one", "approve" })
    local row = f.menus[#f.menus].items[1]
    eq(row.title, "Approved, with problems")
    eq(row.subtitle, "snapshot failed")
  end)
end)

T.test("missing support, stale connections and lost replies never retry or switch hosts", function()
  fixture(function(f)
    f.respond(function()
      return { result = { plugins = {} } }
    end)
    check(not pcall(f.run, "clutch_sync", { press_enter }))
    eq(f.menus[1].items[1].title, "ubuntu")
    check(f.menus[1].items[1].subtitle:find("unavailable"))
    eq(f.menus[1].items[2].title, here)
    f.respond(function()
      error("offline")
    end)
    check(not pcall(f.run, "clutch_sync", { press_enter }))
    f.respond(nil)
    for _, field in ipairs({ "client", "instance" }) do
      local ok, err = pcall(f.run, "clutch_sync", {
        function()
          f[field] = f[field] .. "-changed"
          return "remote"
        end,
      })
      check(not ok and tostring(err):find("connection changed"), err)
    end
    local n = #f.calls
    local ok, err = pcall(f.run, "clutch_sync", {
      function()
        f.respond(function()
          return nil, "lost reply"
        end)
        return "remote"
      end,
    })
    check(not ok and tostring(err):find("lost reply"))
    eq(#f.calls, n + 2)
    eq(#f.jobs, 0)
    f.run("clutch_sync", { "local" })
    eq(#f.jobs, 1)
    check(not f.jobs[1].remote)
  end)
end)

T.test("a busy host shows its lock holder, and Last Background Run uses its own record", function()
  fixture(function(f)
    f.replace(Job, "start", function()
      f.on_host()
      return { started = false, busy = "locked", blocker = "1-2-3", cmd = "update" }
    end)
    f.replace(Job, "last", function()
      f.on_host()
      return { id = "4-5-6" }
    end)
    f.run("clutch_update", { "remote" })
    f.run("clutch_job", { "remote" })
    check(f.panes[1]:find("blocked=update", 1, true))
    check(f.panes[1]:find("host=ubuntu job=1-2-3", 1, true))
    check(f.panes[2]:find("host=ubuntu job=4-5-6", 1, true))
  end)
end)

T.test("reload checks and schedules against the selected listener on Unix and Windows", function()
  fixture(function(f)
    local checked, scheduled = 0, 0
    f.replace(Process, "_backend", {
      exec = function(_, opts)
        eq(opts.env.REX_SERVER, listener)
        checked = checked + 1
        return { ok = true }
      end,
      start = function(_, opts)
        eq(opts.env.REX_SERVER, listener)
        scheduled = scheduled + 1
        return {}
      end,
    })
    for _, windows in ipairs({ false, true }) do
      f.replace(Platform, "windows", windows)
      check(f.run("clutch_reload", { "remote" }).scheduled)
    end
    eq(checked, 2)
    eq(scheduled, 2)
  end)
end)

T.test("without a picker a remote key cannot implicitly start a local Sync", function()
  fixture(function(f)
    f.replace(rex, "ui", nil)
    local ok, err = pcall(f.run, "clutch_sync", {}, nil, { origin = "key", server = "ubuntu" })
    check(not ok and tostring(err):find("choose a plugin host"), err)
    eq(#f.jobs, 0)
  end)
end)

-- Rex 1.1 can run a block of a local session on another of the server's hosts
-- (`rex split --host`). The action's ctx is the same as for a local block: no
-- server and nothing that names the host. Of the calls we looked at, only
-- describe_block, list_blocks and view do. The session, its actions and the
-- panes they open belong to this server, so the wrapper decides by ctx.server
-- alone and the pane manages this installation (docs/decisions.md 37). Asking,
-- looking the block up or reaching for the block's host fails here.
T.test("a block on another host in a local session asks nothing and manages this installation", function()
  fixture(function(f)
    local lookups, servers, reloads = {}, {}, 0
    local status = { instance_id = f.instance, listeners = { { primary = true, endpoint = listener } } }
    local host, host_id = "host:ubuntu", "ubuntu-host-id"
    -- The answers have the shapes in meta/rex_methods.lua: describe_block puts
    -- the block under `block`, list_blocks lists it under `blocks`, and view
    -- nests it in a window's layer.
    local block = {
      block_id = "block:far",
      label = "ubuntu",
      placement = "placed",
      window_id = "window:1",
      layer_id = "layer:1",
      host = host,
      host_id = host_id,
    }
    local answers = {
      ["session.describe_block"] = { block = block },
      ["session.list_blocks"] = { blocks = { block } },
      ["session.view"] = {
        revision = 1,
        session_id = "session:1",
        active_window_id = "window:1",
        windows = {
          {
            window_id = "window:1",
            focused_block_id = "block:far",
            layers = {
              {
                layer_id = "layer:1",
                kind = "tiled",
                bounds = { 0, 0, 1, 1 },
                blocks = { { block_id = "block:far", label = "ubuntu", host = host, host_id = host_id } },
                layout = { rect = { 0, 0, 1, 1 }, block_id = "block:far" },
              },
            },
          },
        },
      },
    }
    local function note(what)
      lookups[#lookups + 1] = what
    end
    for _, method in ipairs({ "describe_block", "list_blocks", "view" }) do
      f.replace(rex.session, method, function()
        note("session." .. method)
        return answers["session." .. method]
      end)
    end
    f.replace(rex, "block", function(id)
      note("block " .. tostring(id))
      return {
        id = id,
        call = function(_, method)
          note("block method " .. tostring(method))
          return {}
        end,
      }
    end)
    f.replace(rex, "call", function(method)
      if method == "server.status" then
        return status
      end
      note(tostring(method))
      return answers[method]
    end)
    -- What Rex does for the CLI, which lists no server: rex.servers() is empty and
    -- rex.server raises. In our Rex for Mac probe rex.servers() was not empty, and
    -- it left out the block's host, which the config declared (decision 37).
    f.replace(rex, "servers", function()
      note("servers")
      return {}
    end)
    f.replace(rex, "server", function(name)
      servers[#servers + 1] = tostring(name)
      error('rex.server: no server named "' .. tostring(name) .. '"', 0)
    end)
    f.replace(Manage, "reload_config", function(opts)
      eq(opts.server, nil)
      reloads = reloads + 1
      return { reloaded = true }
    end)
    f.local_pane = true
    local home = false
    for name in pairs(f.actions) do
      for _, origin in ipairs({ "palette", "key" }) do
        local ctx = { origin = origin, session_id = "session:1", block_id = "block:far", client_id = "client:a" }
        local menus, panes, jobs, reloaded = #f.menus, #f.panes, #f.jobs, reloads
        f.run(name, {}, nil, ctx)
        check(#f.menus + #f.panes + #f.jobs + reloads > menus + panes + jobs + reloaded, name .. " did nothing")
        for i = menus + 1, #f.menus do
          local menu = f.menus[i]
          check(menu.placeholder ~= "Choose where to run this command", name .. " asked for a host")
          for _, item in ipairs(menu.items) do
            check(item.id ~= "remote" and item.id ~= "local", name .. " offered a host")
          end
          check(not menu.title:find("Remote · ", 1, true), menu.title)
          check(not menu.title:find(here .. " · ", 1, true), menu.title)
          home = home or menu.title == "Plugins (clutch)"
        end
        for i = panes + 1, #f.panes do
          local command = f.panes[i]
          check(command:find("--server " .. listener, 1, true), command)
          check(command:find("back_client=client:a", 1, true), command)
          check(not command:find("host=", 1, true), command)
          check(not command:find("do -s ", 1, true), command)
        end
        for i = jobs + 1, #f.jobs do
          check(not f.jobs[i].remote, name .. " started a run elsewhere")
          check(f.jobs[i].ctx == ctx, name .. " replaced the action's context")
        end
      end
    end
    eq(table.concat(lookups, ", "), "")
    eq(table.concat(servers, ", "), "")
    eq(#f.calls, 0)
    eq(reloads, 2)
    check(home)
    check(#f.jobs > 0 and #f.panes > 0)
  end)
end)

local bin, why = Server.find_rex()
if not bin then
  io.stderr:write("  SKIP  scratch server: " .. why .. "\n")
else
  T.test("the session server runs Sync and opens both labeled viewers on its own listener", function()
    local base = Util.join(T.tmp, "srv")
    local config = Util.join(base, "xdg", "config", "rex", "init.lua")
    local root = require("helpers.host").root(root_dir)
    local path = ("package.path=%q..package.path\n"):format(root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;")
    Fs.write_file(config, path .. [[
      require("clutch").setup({{name="null",virtual=true,lazy=true}},{install={missing=false}})
    ]])
    -- A rex do client substitutes its own connection for the desktop's relay.
    -- Only the picker's answers are scripted. Rex serializes and runs each
    -- client.action, launches the real worker and creates both terminal layers.
    local script = Util.join(base, "client.lua")
    Fs.write_file(script, path .. [[
      local actions, picks = {}, {}
      local ctx = {origin="palette",server="ubuntu",session_id=rex.args.sid,block_id=rex.args.bid}
      rex.server = function(name)
        assert(name=="ubuntu")
        return {call=rex.call}
      end
      rex.action = function(spec) actions[spec.name]=spec end
      rex.ui = {pick=function(menu)
        local choice=assert(table.remove(picks,1),menu.title)
        if choice=="enter" then
          assert(menu.items[1].subtitle:match("^2 plugins"),menu.items[1].subtitle)
          return menu.items[1].id
        else
          assert(menu.title:find("Remote · ubuntu",1,true),menu.title)
        end
        return choice
      end}
      require("clutch.core.config").options.actions={enabled=true}
      require("clutch.actions").register()
      picks={"enter","plugin","plugin:null","details"}
      actions.clutch.run(ctx)
      assert(#picks==0)
      require("clutch.core.config").options.ui.host="current"
      local job=actions.clutch_sync.run(ctx,{reload=false})
      assert(job.started,job.error)
      assert(#picks==0)
      return {job=job.id}
    ]])
    Server.with({ rex = bin, base = base, config = config }, function(server)
      local function run(argv)
        local res, err = server.exec(argv, 15)
        assert(res, err)
        check(res.ok, res.stdout .. res.stderr)
        return res.stdout
      end
      local session = Util.json_decode(run({ "new", "fixture", "--shell=none", "--json", "--", "/bin/sleep", "60" }))
      local sid, bid = session.session_id, session.initial_windows[1].block_ids[1]
      local started =
        Util.json_decode(run({ "do", "-s", sid, "-b", bid, script, "sid=" .. sid, "bid=" .. bid, "--json" }))
      local job
      for _ = 1, 60 do
        job = Util.json_decode(run({ "do", "clutch_job", "--json" }))
        if job.state == "finished" then
          break
        end
        Process.exec({ "sleep", "0.05" }, { timeout = 5 })
      end
      eq(job.id, started.job)
      check(job.ok, job.output)
      local blocks = Util.json_decode(run({ "block", "ls", "-s", sid, "--json" }))
      eq(#blocks.blocks, 3)
      local screens = {}
      for _, b in ipairs(blocks.blocks) do
        if b.block_id ~= bid then
          local screen
          for _ = 1, 40 do
            screen = run({ "capture", "-s", sid, "-b", b.block_id, "--trim" })
            if screen:find("Press any key", 1, true) then
              break
            end
            Process.exec({ "sleep", "0.05" }, { timeout = 5 })
          end
          screens[#screens + 1] = screen
        end
      end
      local text = table.concat(screens, "\n")
      check(text:find("Remote · ubuntu · Plugins: Status · null", 1, true), text)
      check(text:find("virtual: it has no directory", 1, true), text)
      check(text:find("Remote · ubuntu · Plugins: Sync", 1, true), text)
    end)
  end)
end

T.finish()
