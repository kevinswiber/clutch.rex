-- The desktop owns the pickers. Only the chosen Clutch installation reads its files,
-- starts its commands and builds its viewers. Nothing here runs at config load.
local Config = require("clutch.core.config")
local Job = require("clutch.manage.job")
local Manage = require("clutch.manage")
local Pane = require("clutch.pane")
local Platform = require("clutch.core.platform")

local M = {}
local PROTOCOL = 1

---@class ClutchContext: RexContext
---@field target? {host: RexServer, instance: string, client: string, name: string} desktop end, for this action only
---@field viewer_host? string session end, for the viewer title
---@field listener? string session end, from this server's own server.status

local function count()
  local n = Config.me_plugin and 1 or 0
  for _ in pairs(Config.plugins) do
    n = n + 1
  end
  return n
end

local function nonempty(s)
  return type(s) == "string" and s ~= ""
end

local function local_name()
  return Platform.windows and "This PC" or "This Mac"
end

---@param ctx? ClutchContext
---@param title string
function M.title(ctx, title)
  if not ctx or ctx.server == nil then
    return title
  end
  if ctx.target then
    return Pane.host_title(title, ctx.target.name)
  end
  return local_name() .. " · " .. title
end

-- Use the app's connection to the session host. It supplies its own client ID there.
-- Do not forward the desktop's server list, replay client_actions or retry a lost reply.
local function send(host, ctx, args)
  local reply, err = host.call("client.action", {
    action = "clutch",
    args = args,
    session_id = ctx.session_id,
    block_id = ctx.block_id,
  })
  if type(reply) == "table" and type(reply.result) == "table" and reply.result.protocol == PROTOCOL then
    return reply.result
  end
  return nil, err
end

local function probe(ctx)
  if not nonempty(ctx.session_id) or not nonempty(ctx.block_id) or type(rex.server) ~= "function" then
    return
  end
  local host = rex.server(ctx.server)
  local info = send(host, ctx, { host_op = "probe" })
  if
    info
    and nonempty(info.instance)
    and nonempty(info.client)
    and type(info.count) == "number"
    and info.count >= 0
    and info.count % 1 == 0
  then
    return host, info
  end
end

local function subtitle(n, destination)
  return ("%d plugin%s · %s"):format(n, n == 1 and "" or "s", destination)
end

--- Called once at an interactive action's entry. Keep ctx.server on the local path:
--- its server.status and session.new_layer still refer to the remote session.
---@param ctx ClutchContext
---@return ClutchContext?
function M.choose(ctx, title, pick)
  local ok, host, info = pcall(probe, ctx)
  local name = Pane.reveal(ctx.server or "")
  -- "current" is exactly the same choice as Enter, including the probe and
  -- connection checks. Losing the session host must never select the desktop.
  local choice = "remote"
  if not Config.options.ui or Config.options.ui.host ~= "current" then
    local destination = Config.use_desktop_session() and "Reports in Clutch session" or "Reports in picker"
    choice = pick(nil, title, {
      {
        id = "remote",
        title = name,
        subtitle = ok and info and subtitle(info.count, "Current session")
          or "Remote unavailable · Check Clutch on this host",
        icon = "server",
      },
      { id = "local", title = local_name(), subtitle = subtitle(count(), destination), icon = "terminal" },
    }, "Choose where to run this command")
  end
  if choice == "local" then
    return ctx
  elseif choice == "remote" then
    if not ok or not host or not info then
      error("Cannot reach a compatible Clutch on " .. name .. ". Check the connection and update Clutch there.", 0)
    end
    return {
      origin = ctx.origin,
      server = ctx.server,
      session_id = ctx.session_id,
      block_id = ctx.block_id,
      client_id = ctx.client_id,
      target = { host = host, instance = info.instance, client = info.client, name = name },
    }
  end
end

-- Only these operations cross the connection. Never take a script, a checkout path,
-- a listener or an arbitrary set of job arguments from the caller.
---@param ctx? ClutchContext
---@param status? table `server.status` as `M.serve` got it for this request
local function perform(ctx, op, a, status)
  if op == "status" then
    return Manage.status()
  elseif op == "health" then
    return Manage.health({ ctx = ctx, status = status })
  elseif op == "profile" then
    return Manage.profile()
  elseif op == "verify" then
    return Manage.verify({ plugins = a.plugin })
  elseif op == "log" then
    return Manage.log({ plugins = a.plugin, limit = a.limit })
  elseif op == "clean" then
    return Manage.clean({ dry_run = true })
  elseif op == "last" then
    return { last = Job.last() }
  elseif op == "reload" then
    return Manage.reload_config({ server = ctx and ctx.listener })
  elseif op == "shell" then
    return Manage.shell_status({ plugins = a.plugin })
  elseif op == "review" then
    return Manage.shell_review(a.plugin)
  elseif op == "shell_sync" then
    return Manage.shell_sync()
  elseif op == "approve" or op == "revoke" then
    local change = op == "approve" and Manage.shell_approve or Manage.shell_revoke
    local ok, err, saved = change(a.plugin, a.shell)
    return { ok = ok == true, error = err, saved = saved == true or nil }
  elseif op == "revision" then
    local result = Job.start(
      "revision",
      { plugin = a.plugin, action = a.action, target = a.target, token = a.token, grant = a.grant, site = a.site },
      { ctx = ctx }
    )
    if result.started and a.action == "review" then
      result.review_site = require("clutch.manage.approval").site()
    end
    return result
  elseif op == "preview" then
    return Job.start("check", { plugin = a.plugin, preview = true }, { ctx = ctx })
  elseif op == "start" and a.cmd ~= "revision" and Job.COMMANDS[a.cmd] then
    return Job.start(a.cmd, { plugin = a.plugin, force = a.force, reload = a.reload }, { ctx = ctx })
  elseif op == "watch" and Job.valid_id(a.job) and (not a.blocked or Job.COMMANDS[a.blocked]) then
    local opened = require("clutch.ui").open_run(a.job, ctx, a.blocked, a)
    return { opened = opened }
  elseif op == "report" and require("clutch.report").REPORTS[a.report] then
    local opened = require("clutch.ui").open_report(a.report, a, ctx)
    return { opened = opened }
  end
  error("Invalid Clutch host operation", 0)
end

-- A private extension of the read-only 'clutch' API. An older installation can at
-- most return status. Never send a mutation directly to an unverified installation.
M.args = {
  host_op = "string?",
  instance = "string?",
  client = "string?",
  label = "string?",
  cmd = "string?",
  plugin = "string?",
  force = "boolean?",
  reload = "boolean?",
  job = "string?",
  blocked = "string?",
  report = "string?",
  limit = "number?",
  shell = "string?",
  action = "string?",
  target = "string?",
  token = "string?",
  grant = "string?",
  site = "string?",
  review = "string?",
}

---@param ctx ClutchContext
function M.serve(ctx, args)
  if
    ctx.origin ~= "api"
    or ctx.server ~= nil
    or not nonempty(ctx.session_id)
    or not nonempty(ctx.block_id)
    or not nonempty(ctx.client_id)
  then
    error("Clutch needs a local session on the selected host", 0)
  end
  local status = rex.call("server.status")
  if type(status) ~= "table" or not nonempty(status.instance_id) then
    error("Cannot identify this Rex server", 0)
  end
  if args.host_op == "probe" then
    return { protocol = PROTOCOL, instance = status.instance_id, client = ctx.client_id, count = count() }
  end
  if args.instance ~= status.instance_id or args.client ~= ctx.client_id or not nonempty(args.label) then
    error("The Rex connection changed. Choose the plugin host again.", 0)
  end
  if
    (args.host_op == "approve" or args.host_op == "revoke" or args.host_op == "review") and not nonempty(args.plugin)
  then
    error("Choose a plugin for this shell hook operation", 0)
  end
  ctx.listener = Job.listener(status)
  if not ctx.listener then
    error("Cannot determine the selected Rex server's address", 0)
  end
  ctx.viewer_host = Pane.reveal(args.label)
  return { protocol = PROTOCOL, data = perform(ctx, args.host_op, args, status) }
end

---@param ctx? ClutchContext
---@param op string
---@param args? table
---@return table
function M.call(ctx, op, args)
  args = args or {}
  local target = ctx and ctx.target
  if not target then
    return perform(ctx, op, args)
  end
  local request = {}
  for k, v in pairs(args) do
    request[k] = v
  end
  request.host_op, request.instance, request.client, request.label = op, target.instance, target.client, target.name
  local ok, reply, err = pcall(send, target.host, ctx, request)
  if not ok or not reply or type(reply.data) ~= "table" then
    local reason = not ok and reply or err or "No valid reply"
    error(
      target.name .. " · " .. op .. " · " .. Pane.clean(tostring(reason)) .. ". Check the host before trying again.",
      0
    )
  end
  return reply.data
end

function M.start(ctx, cmd, args)
  args = args or {}
  -- Older hosts must reject a preview. Their "start" would silently drop the option.
  if cmd == "revision" then
    return M.call(ctx, "revision", {
      plugin = args.plugin,
      action = args.action,
      target = args.target,
      token = args.token,
      grant = args.grant,
      site = args.site,
    })
  end
  if cmd == "check" and args.preview == true then
    return M.call(ctx, "preview", { plugin = args.plugin })
  end
  return M.call(ctx, "start", { cmd = cmd, plugin = args.plugin, force = args.force, reload = args.reload })
end

return M
