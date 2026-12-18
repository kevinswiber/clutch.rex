-- Model two connected apps. A different desktop client, a stale session,
-- and failures to read its state must never select or modify someone else's tab.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/[^/]+$") or "."
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. root .. "/tests/?.lua;" .. package.path
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local Desktop = require("clutch.desktop")
local Pane = require("clutch.pane")
local T = require("helpers.build").new("desktop")
local eq, check = T.assert_eq, T.assert_true
local title = Platform.windows and "Clutch · This PC" or "Clutch · This Mac"
local listener = Platform.windows and "npipe:////./pipe/desktop" or "unix:///desktop.sock"

local function fixture(label, fn)
  local state = Util.join(T.tmp, label)
  local req = { client = "client:own", state = state, bounds = { 0.1, 0.1, 0.8, 0.8 }, view = { report = "log" } }
  local f = {
    created = 0,
    layers = {},
    blocks = {},
    sessions = { { label = title, session_id = "session:not-ours" } },
    attached = false,
  }
  local app = {
    client_id = req.client,
    connection_state = "connected",
    info = { kind = "app", platform = Platform.windows and "windows" or "macos" },
  }
  local function call(method, a)
    if method == "server.status" then
      return { instance_id = "desktop", listeners = { { primary = true, endpoint = listener } } }
    elseif method == "client.inspect" then
      eq(a.client_id, "client:own")
      return {
        client = app,
        actions = {
          { name = "session.select", kind = "client" },
          { name = "client.navigate.back", kind = "client" },
        },
      }
    elseif method == "client.perform" then
      f.backs = (f.backs or 0) + 1
      return { performed_by = a.client_id }
    elseif method == "session.list" then
      if f.offline then
        return nil, "lost reply"
      end
      return { sessions = f.sessions }
    elseif method == "session.create" then
      eq(a.label, title)
      f.created = f.created + 1
      f.id = "session:" .. f.created
      f.home = a.initial_windows[1].layout.block.options.command
      f.sessions[2] = { session_id = f.id, label = title }
      f.blocks = { { block_id = "home", window_id = "tab", placement = "placed" } }
      return { session_id = f.id, initial_windows = { { window_id = "tab", block_ids = { "home" } } } }
    end
    eq(a.session_id, f.id)
    if method == "session.attach" then
      f.attached = true
      return {}
    end
    check(f.attached)
    if method == "session.list_blocks" then
      return { blocks = f.blocks }
    elseif method == "session.new_layer" then
      eq(a.window_id, "tab")
      eq(a.focus, false)
      eq(a.bounds[2], 0.1)
      local cmd = a.layout.block.options.command
      f.layers[#f.layers + 1] = table.concat(cmd, " ")
      local n = tostring(#f.layers)
      f.blocks[#f.blocks + 1] = { window_id = "tab", placement = "placed", block_id = "b" .. n, layer_id = "l" .. n }
      return { block_ids = { "b" .. n }, layer_id = "l" .. n }
    elseif method == "session.set_layer_state" then
      eq(a.state, "normal")
      eq(a.focus, true)
      local record = Util.json_decode(assert(Fs.read_file(Util.join(state, "desktop", "session.json"))))
      for _, viewer in pairs(record.viewers) do
        if viewer.layer == a.layer_id then
          check(not viewer.back, "disable Back before focusing an existing layer")
        end
      end
      f.raised = a.layer_id
      return {}
    end
    error("unexpected method " .. method)
  end
  function f.open()
    f.attached = false
    return Desktop.launch(req)
  end
  local saved, find, original = rex, Process.find_rex_cli, Config.options.root
  -- Supply Rex's real subprocess interface when running under Rex.
  ---@diagnostic disable-next-line: missing-fields
  _G.rex = { call = call, exec = saved and saved.exec }
  Process.find_rex_cli = function()
    return "rex"
  end
  local ok, err = pcall(fn, f, req, app)
  Process.find_rex_cli = find
  _G.rex = saved
  eq(Config.options.root, original)
  if not ok then
    error(err, 0)
  end
end

T.test("reuse only the recorded session, restore an open view, recreate a closed one", function()
  fixture("reuse", function(f, req)
    eq(f.open().session_id, "session:1")
    check(table.concat(f.home, " "):find("cmd=home", 1, true))
    check(f.layers[1]:find("--server " .. listener .. " do -s session:1 ", 1, true))
    check(f.layers[1]:find("defer_focus=true", 1, true))
    check(f.layers[1]:find("back_client=client:own", 1, true))
    eq(f.layers[1]:find("/bin/sh", 1, true) ~= nil, not Platform.windows)
    req.view = { job = "1-2-3", blocked = "update" }
    eq(f.open().window_id, "tab")
    check(f.layers[2]:find("cmd=watch", 1, true))
    check(f.layers[2]:find("back_client=client:own", 1, true))
    check(f.layers[2]:find("job_state=" .. req.state, 1, true))
    check(f.layers[2]:find("blocked=update", 1, true))
    req.view = { report = "log" }
    f.open()
    eq(f.raised, "l1")
    eq(#f.layers, 2)
    table.remove(f.blocks, 2)
    f.open()
    eq(#f.layers, 3)
    req.view.plugin = "one"
    f.open()
    eq(#f.layers, 4)
    eq(f.created, 1)
    f.sessions[2] = nil
    eq(f.open().session_id, "session:2")
    eq(f.created, 2)
  end)
end)

T.test("a desktop review never reuses a read-only viewer for the same job", function()
  fixture("review", function(f, req)
    req.view = { job = "1-2-3" }
    f.open()
    req.view = { job = "1-2-3", plugin = "1e3", site = "site", review = "current" }
    f.open()
    local args = assert(Util.json_decode(f.layers[2]:match(" %-%-args (.+)$")))
    eq(args.cmd, "review")
    eq(args.instance, "desktop")
    eq(args.back_client, req.client)
    eq(args.plugin, "1e3")
    eq(args.job_state, req.state)
    eq(args.site, "site")
    eq(args.review, "current")
    eq(args.token, nil)
  end)
end)

T.test("a raised desktop viewer skips Back without disabling it for a fresh viewer", function()
  fixture("back", function(f, req, app)
    local path = Util.join(req.state, "desktop", "session.json")
    local function dismiss(n)
      local id = "b" .. n
      local layer = { kind = "floating", layer_id = "l" .. n, blocks = { { block_id = id, owner = req.client } } }
      local tab = { window_id = "tab", focused_block_id = id, layers = { layer } }
      local getenv = os.getenv
      rawset(os, "getenv", function(k)
        if k == "REX_BLOCK" then
          return id
        end
        return getenv(k)
      end)
      -- This fake supplies only the view of the recorded window.
      ---@diagnostic disable-next-line: missing-fields
      rex.session = {
        view = function()
          return { session_id = f.id, active_window_id = "tab", windows = { tab }, revision = 1 }
        end,
      }
      check(Pane.owns_viewer(req.client, "desktop"))
      check(not Pane.owns_viewer(req.client, "other-server"))
      app.connection_state = "lost"
      check(not Pane.owns_viewer(req.client, "desktop"))
      app.connection_state = nil
      tab.focused_block_id = "another"
      check(not Pane.owns_viewer(req.client, "desktop"))
      check(Pane.owns_viewer(req.client, "desktop", true))
      tab.focused_block_id = id
      layer.blocks[1].owner = "other-client"
      check(not Pane.owns_viewer(req.client, "desktop"))
      check(not Pane.owns_viewer(req.client, "desktop", true))
      layer.blocks[1].owner = req.client
      Pane.navigate_back({ back_client = req.client, desktop_record = path })
      rawset(os, "getenv", getenv)
    end
    app.connection_state = nil
    f.open()
    check(f.layers[1]:find("desktop_record=" .. path, 1, true))
    f.open()
    eq(f.raised, "l1")
    req.view = { job = "1-2-3" }
    f.open()
    check(f.layers[2]:find("desktop_record=" .. path, 1, true))
    dismiss(1)
    eq(f.backs, nil)
    dismiss(2)
    eq(f.backs, 1)
  end)
end)

T.test("lost or different client, changed ownership and unreadable state never trigger replacement", function()
  fixture("identity", function(f, req, app)
    app.connection_state = "lost"
    check(not pcall(f.open))
    app.connection_state = "connected"
    app.client_id = "client:other"
    check(not pcall(f.open))
    eq(f.created, 0)
    app.client_id = req.client
    app.info.platform = Platform.windows and "macos" or "windows"
    check(not pcall(f.open))
    eq(f.created, 0)
    app.info.platform = Platform.windows and "windows" or "macos"
    f.open()
    f.offline = true
    check(not pcall(f.open))
    f.offline = false
    f.sessions[2].label = "my project"
    check(not pcall(f.open))
    f.sessions[2].label = title
    f.blocks[1].window_id = "moved"
    check(not pcall(f.open))
    f.blocks[1].window_id = "tab"
    check(Fs.write_file(Util.join(req.state, "desktop", "session.json"), "{"))
    check(not pcall(f.open))
    eq(f.created, 1)
    eq(#f.layers, 1)
  end)
end)

T.test("the home view reveals terminal controls in plugin data", function()
  local text = Desktop.summary({ plugins = { { name = "foo\27[2J", commit = "bar\n", loaded = true } } })
  check(text:find("foo\\x1b[2J", 1, true))
  check(not text:find("bar\n", 1, true))
  check(Desktop.summary(nil):find("unavailable"))
end)
T.finish()
