-- A report or run for the desktop, requested from a session on another host.
-- Only the desktop's own CLI can create the session. In the palette action
-- rex.session would send the desktop's command line to the other host.
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Job = require("clutch.manage.job")
local Oplock = require("clutch.manage.oplock")
local Pane = require("clutch.pane")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")

local M = {}
local title = Platform.windows and "Clutch · This PC" or "Clutch · This Mac"

-- In the palette action. Never forward the originating session, its block,
-- a remote address or an app chosen by label. Only the invoking app switches.
function M.open(ctx, request, bounds)
  if not ctx.client_id or not rex.client or not rex.client.queue then
    return false
  end
  local cli = Process.find_rex_cli()
  if not cli then
    return false
  end
  local res = Process.exec(Job.script_argv(cli, "desktop"), {
    timeout = 5,
    env = { REX_SESSION = false, REX_BLOCK = false, REX_CLIENT = false, REX_SERVER = false },
    stdin = Util.json_encode({ client = ctx.client_id, state = Job.state_dir(), bounds = bounds, view = request }),
  })
  local dest = res and res.ok and Util.json_decode(res.stdout)
  if
    type(dest) ~= "table"
    or type(dest.session_id) ~= "string"
    or not dest.session_id:match("^session:.+")
    or type(dest.window_id) ~= "string"
    or not dest.window_id:match("^window:.+")
  then
    return false
  end
  rex.client.queue("session.select", { session_id = dest.session_id, window_id = dest.window_id })
  return true
end

-- Everything below runs under rex do. In particular, server.status is local.
---@param method string
---@param args? table
---@return table
local function call(method, args)
  local result, err = rex.call(method, args or {})
  assert(type(result) == "table", err or method)
  return result
end

local function desktop_listener(client_id)
  local st = call("server.status")
  local listener = Job.listener(st)
  assert(listener and (listener:match("^unix://") or listener:match("^npipe://")), "Expected a desktop listener")
  local info = call("client.inspect", { client_id = client_id })
  local app = info.client
  assert(app.client_id == client_id and app.connection_state ~= "lost" and app.info.kind == "app")
  assert(app.info.platform == (Platform.windows and "windows" or "macos"))
  for _, action in ipairs(info.actions or {}) do
    if action.name == "session.select" and action.kind == "client" then
      return listener, st.instance_id
    end
  end
  error("Cannot select the Clutch session")
end

local function save(path, record)
  assert(Fs.write_in_dir(path, assert(Util.json_encode(record)), Oplock.ensure))
end

local function terminal(argv)
  return { block = { flavor = "com.superlogical.terminal.shell", options = { command = argv, shell = "none" } } }
end

local function create(path, cli, listener)
  local command = Job.script_argv(cli, "home", nil, listener)
  if not Platform.windows then
    -- The home pane sleeps in a blocking read when idle.
    command = { "/bin/sh", "-c", 'stty -icanon -echo min 1 time 0 2>/dev/null; exec "$@"', "sh", unpack(command) }
  end
  Oplock.ensure()
  local created = call("session.create", {
    label = title,
    initial_windows = { { window_label = "Plugins", layout = terminal(command) } },
  })
  local tab = created.initial_windows[1]
  local record = { session_id = created.session_id, window_id = tab.window_id, home = tab.block_ids[1] }
  save(path, record)
  return record
end

-- A title is never proof of ownership. Only a successful list which no longer
-- contains our session permits replacement. Leave renamed or repurposed
-- sessions alone. Closing a viewer never closes a window or a session.
local function locate(path, cli, listener)
  local bytes, err, missing = Fs.read_all(path)
  assert(bytes or missing, err)
  local record
  if bytes then
    local saved = assert(Util.json_decode(bytes))
    assert(type(saved.session_id) == "string" and type(saved.window_id) == "string" and type(saved.home) == "string")
    local sessions = call("session.list").sessions
    assert(type(sessions) == "table" and (#sessions > 0 or next(sessions) == nil))
    for _, s in ipairs(sessions) do
      assert(type(s.session_id) == "string")
      if s.session_id == saved.session_id then
        assert(s.label == title, "Clutch session renamed")
        record = saved
        break
      end
    end
  end
  record = record or create(path, cli, listener)
  local target = { session_id = record.session_id }
  call("session.attach", target)
  local blocks = call("session.list_blocks", target).blocks
  local home, live = false, {}
  for _, b in ipairs(blocks) do
    if b.window_id == record.window_id and b.placement == "placed" then
      if b.block_id == record.home then
        home = true
      elseif record.viewers then
        local v = record.viewers[b.block_id]
        if v and v.layer == b.layer_id then
          live[b.block_id] = v
        end
      end
    end
  end
  assert(home, "Clutch home pane moved or closed")
  record.viewers = live
  return record
end

local function display(req, cli, listener, path, instance)
  local v = req.view
  local cmd = v.review and "review" or v.job and "watch" or "report"
  if v.review then
    assert(instance and v.job and v.plugin and v.site, "Incomplete review request")
  end
  assert((v.job and Job.valid_id(v.job)) or (not v.job and require("clutch.report").REPORTS[v.report]))
  local record = locate(path, cli, listener)
  local id = record.session_id
  -- Retain the identity of the request, never the report or checkout paths.
  local key = require("clutch.core.sha256").hex(assert(Util.json_encode({
    v.report or "",
    v.plugin or "",
    v.limit or "",
    v.job or "",
    v.blocked or "",
    v.review or "",
    v.review and req.client or "",
  })))
  Oplock.ensure()
  for _, existing in pairs(record.viewers) do
    if existing.key == key then
      -- Raising the viewer focuses it before session.select. The app can
      -- arrive directly from the remote pane, with no intervening home step.
      if existing.back then
        existing.back = nil
        save(path, record)
        Oplock.ensure()
      end
      call("session.set_layer_state", { session_id = id, layer_id = existing.layer, state = "normal", focus = true })
      return { session_id = id, window_id = record.window_id }
    end
  end
  local args = {
    pane = true,
    defer_focus = true,
    back_client = req.client,
    desktop_record = path,
    report = v.report,
    plugin = v.plugin,
    limit = v.limit,
    checkouts = v.checkouts,
    job = v.job,
    job_state = v.job and req.state,
    review = v.review,
    site = v.site,
    instance = v.review and instance or nil,
    blocked = v.blocked,
  }
  local argv = Job.script_argv(cli, cmd, args, listener, id)
  local layer = call("session.new_layer", {
    session_id = id,
    window_id = record.window_id,
    bounds = req.bounds,
    focus = false, -- The viewer takes focus after the app has switched tabs.
    layout = terminal(Pane.command(argv)),
  })
  record.viewers[layer.block_ids[1]] = { key = key, layer = layer.layer_id, back = true }
  save(path, record)
  return { session_id = id, window_id = record.window_id }
end

-- A fresh CLI process holds a separate file lock just while opening a
-- viewer. The plugin root can be locked by the very run we're about to watch.
function M.launch(req)
  local listener, instance = desktop_listener(assert(req.client))
  local cli = assert(Process.find_rex_cli())
  assert(Platform.is_abs(req.state))
  local root = Util.join(req.state, "desktop")
  local original = Config.options.root
  Config.options.root = root
  local ok, result = pcall(Oplock.with_lock, function()
    return display(req, cli, listener, Util.join(root, "session.json"), instance)
  end, error)
  Config.options.root = original
  if not ok then
    error(result, 0)
  end
  return result
end

-- The underlying terminal stays useful between visits. No polling or
-- background requests. Refresh only when the user asks.
function M.summary(status)
  local lines = { Pane.start(title), "" }
  if status and status.plugins then
    lines[#lines + 1] = "  Plugins"
    lines[#lines + 1] = ""
    for _, p in ipairs(status.plugins) do
      local state = p.dirty and "local changes" or (p.loaded and "loaded" or "not loaded")
      local name = Pane.fit(Pane.reveal(p.name), 29)
      local sha = Pane.reveal(p.commit or "—")
      lines[#lines + 1] = ("  %-30s  %-10s  %s"):format(name, sha, state)
    end
  else
    lines[#lines + 1] = "  Status unavailable"
  end
  lines[#lines + 1] = ""
  local help = Platform.windows and "r + Enter  Refresh     Command Palette  Plugins / Navigate Back"
    or "r  Refresh     ⇧⌘P  Plugins     ⌥⌘[  Back"
  lines[#lines + 1] = "  " .. Pane.DIM .. help .. Pane.RESET
  return table.concat(lines, "\n") .. "\n"
end

function M.home()
  local key = "r"
  while key do
    if key == "r" or key == "R" then
      local ok, status = pcall(rex.invoke, "clutch_status", {})
      io.write(M.summary(ok and status or nil))
      io.flush()
    end
    if Platform.windows then
      key = io.read("*l")
    else
      key = io.read(1)
    end
  end
  return 0
end

return M
