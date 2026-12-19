local Config = require("clutch.core.config")
local Host = require("clutch.host")
local Job = require("clutch.manage.job")
local Manage = require("clutch.manage")
local Pane = require("clutch.pane")
local Review = require("clutch.review")
local Shell = require("clutch.manage.shell")
local Platform = require("clutch.core.platform")

---@class ClutchUI
local M = {}

---@param ctx? table
---@return boolean
function M.is_interactive(ctx)
  return type(ctx) == "table"
    and (ctx.origin == "palette" or ctx.origin == "key")
    and type(rex) == "table"
    and type(rex.ui) == "table"
    and type(rex.ui.pick) == "function"
end

---@param ctx? ClutchContext
---@param title string
---@param items table[]
---@param placeholder? string
---@return string? choice
local function pick(ctx, title, items, placeholder)
  title = Host.title(ctx, title)
  local choice, reason, detail = rex.ui.pick({
    title = title,
    placeholder = placeholder,
    items = items,
  })
  if choice == nil and reason ~= "cancelled" then
    error("Could not open picker `" .. title .. "`: " .. tostring(detail or reason or "unknown error"), 0)
  end
  -- Neither `multiple` nor `allow_other`: one item's id, or nil.
  ---@cast choice string?
  return choice
end

function M.choose_host(ctx, title)
  return Host.choose(ctx, title, pick)
end

local function fmt_ms(ms)
  if type(ms) ~= "number" then
    return ""
  end
  return string.format("%.2fms", ms)
end

--- What being held back did to a plugin: kept it from loading, or (held back after it loaded)
--- stopped it reading more of its modules. Empty for a plugin that isn't held back.
---@param p table
---@return string
local function held_note(p)
  if not p.held_back then
    return ""
  end
  return p.loaded and ", reads no more modules" or ", not loaded"
end

local function plugin_subtitle(p)
  local parts = {}
  if p.error then
    parts[#parts + 1] = "ERROR"
  elseif p.broken then
    parts[#parts + 1] = "broken symlink"
  elseif not p.installed then
    parts[#parts + 1] = "not installed"
  elseif p.discard_incomplete then
    parts[#parts + 1] = "forced update or restore unfinished" .. held_note(p)
  elseif p.submodules_incomplete then
    parts[#parts + 1] = "submodules not set up" .. held_note(p)
  elseif p.checkout_incomplete then
    parts[#parts + 1] = "checkout stopped partway" .. held_note(p)
  elseif p.incomplete then
    parts[#parts + 1] = "checkout incomplete" .. held_note(p)
  elseif p.revision_hold then
    parts[#parts + 1] = "check revision" .. held_note(p)
  elseif p.needs_build then
    parts[#parts + 1] = "needs build" .. held_note(p)
  elseif p.dependency_hold or p.dependency_notes then
    parts[#parts + 1] = "check dependencies" .. held_note(p)
  elseif p.runtime_commit and p.full_commit and p.runtime_commit ~= p.full_commit then
    parts[#parts + 1] = "check reload · verified commit differs" .. held_note(p)
  elseif p.held_back then
    -- Still held back by the running config, though its checkout and build are fine now.
    parts[#parts + 1] = "held back until the config reloads" .. held_note(p)
  elseif p.loaded then
    parts[#parts + 1] = "loaded" .. (p.load_time_ms and (" (" .. fmt_ms(p.load_time_ms) .. ")") or "")
  elseif not p.cond then
    parts[#parts + 1] = "cond=false"
  elseif p.lazy then
    parts[#parts + 1] = "lazy"
  else
    parts[#parts + 1] = "installed"
  end

  if p.virtual then
    parts[#parts + 1] = "virtual"
  elseif p.dev then
    parts[#parts + 1] = "dev"
  elseif p.local_plugin then
    parts[#parts + 1] = "local"
  end

  if p.pin then
    parts[#parts + 1] = "pinned"
  end
  if p.tag then
    parts[#parts + 1] = p.tag
  elseif p.branch and p.commit then
    parts[#parts + 1] = p.branch .. "@" .. p.commit
  elseif p.commit then
    parts[#parts + 1] = p.commit
  end
  if p.dirty then
    parts[#parts + 1] = "dirty"
  end
  parts[#parts + 1] = Review.proposal_label(p)
  return table.concat(parts, " · ")
end

--- A word for the far end of a plugin's row when the plugin needs attention, so that it stands
--- out in a list: Rex's 16 icons can't say it (none is a warning). Nil for a plugin that is fine.
---@param p table
---@return string?
local function plugin_flag(p)
  if p.error then
    return "error"
  elseif p.broken then
    return "broken"
  elseif not p.installed then
    return "not installed"
  elseif p.incomplete then
    return "incomplete"
  elseif p.needs_approval then
    return "needs approval"
  elseif p.revision_hold then
    return "check revision"
  elseif p.needs_build then
    return "needs build"
  elseif p.held_back then
    return "held back"
  end
  return nil
end

--- Say something in a picker: what a report or a result is when the pane can't show it. The
--- rows are only to read, so choosing one does nothing.
---@param title string
---@param lines {title: string, subtitle?: string, icon?: string}[]
function M.show_report(title, lines, ctx)
  local items = {}
  for i, line in ipairs(lines) do
    items[#items + 1] = {
      id = "item:" .. tostring(i),
      title = line.title,
      subtitle = line.subtitle,
      icon = line.icon,
    }
  end
  if #items == 0 then
    items[1] = { id = "done", title = "Nothing to report", icon = "document" }
  end
  pick(ctx, title, items)
end

--- Reload the Rex config, and say so when that failed.
---@return table res `Manage.reload_config()`'s
function M.reload(ctx)
  local res = Host.call(ctx, "reload")
  if not res.reloaded then
    M.show_report("Reload Rex Config", { { title = "Reload failed", subtitle = res.error, icon = "document" } }, ctx)
  end
  return res
end

---@param name string
function M.show_plugin_log(name, limit, ctx)
  local logs = Host.call(ctx, "log", { plugin = name, limit = limit or 15 })
  local entries = logs[name] or {}
  local lines = {}
  for _, c in ipairs(entries) do
    lines[#lines + 1] = {
      title = c.short .. "  " .. c.subject,
      subtitle = c.author .. " · " .. c.date,
      icon = "clock",
    }
  end
  M.show_report("Log: " .. name, lines, ctx)
end

--- What is known about one plugin, as picker rows: what Details shows when the pane can't open.
---@param name string
function M.show_plugin_info(name, ctx)
  local p
  for _, candidate in ipairs(Host.call(ctx, "status").plugins) do
    if candidate.name == name then
      p = candidate
    end
  end
  if not p then
    M.show_report("Plugin: " .. name, { { title = "No plugin named " .. name, icon = "document" } }, ctx)
    return
  end
  local items = {}
  items[#items + 1] = { title = "Status", subtitle = plugin_subtitle(p), icon = "package" }
  if p.build and p.build.error then
    items[#items + 1] = { title = "Last Build Failed", subtitle = p.build.error, icon = "gear" }
  end
  if p.dir then
    items[#items + 1] = { title = "Directory", subtitle = p.dir, icon = "folder" }
  end
  if p.url then
    items[#items + 1] = { title = "Repository", subtitle = p.url, icon = "link" }
  end
  if #(p.dependencies or {}) > 0 then
    items[#items + 1] = { title = "Dependencies", subtitle = table.concat(p.dependencies, ", "), icon = "package" }
  end
  if p.dependency_hold then
    items[#items + 1] = { title = "Held back", subtitle = p.dependency_hold, icon = "package" }
  end
  for _, message in ipairs(p.dependency_notes or {}) do
    items[#items + 1] = { title = "Dependency", subtitle = message, icon = "package" }
  end
  if p.broken then
    items[#items + 1] = { title = "Broken", subtitle = p.broken, icon = "link" }
  end
  if p.error then
    items[#items + 1] = { title = "Error", subtitle = p.error, icon = "document" }
  end

  if p.me and not p.managed then
    items[#items + 1] = { title = "Does not update itself", subtitle = p.skip_reason, icon = "document" }
  end
  M.show_report("Plugin: " .. name, items, ctx)
end

local function start_review(ctx, args)
  local result = Host.start(ctx, "revision", args)
  M.show_started("Plugins: Revision " .. args.plugin, result, ctx, args)
end

-- One primary action per managed plugin. Put initial decisions first,
-- then pending builds, then optional reviews. Other targets and revocation
-- stay available in the plugin's management menu.
function M.show_revisions(ctx, status)
  status = status or Host.call(ctx, "status")
  local rows, by_id = {}, {}
  for _, p in ipairs(status.plugins) do
    if p.revision and not (p.local_plugin or p.dev or p.virtual or p.me) then
      local action, target, label, rank = "review", "current", "Review installed", 4
      local proposal, operation = Review.proposal_label(p)
      if not p.installed and not proposal then
        target, label, rank = "install", "Review install", 1
      elseif p.needs_approval then
        rank = 1
      elseif p.needs_build and p.revision_grant and p.has_build then
        action, label, rank = "build", "Build approved revision", 2
      elseif proposal then
        target, label, rank = p.approved_proposal.target, "Recheck " .. operation, 3
      elseif not p.pin then
        target, label = "update", "Check for changes"
      end
      local subtitle = p.revision_hold or p.needs_build or plugin_subtitle(p)
      local detail = plugin_flag(p)
      if rank == 3 then
        if not p.installed or not p.revision_hold then
          subtitle = proposal
        end
        if not p.installed or not detail then
          detail = "approved"
        end
      end
      local id = action .. ":" .. p.name
      by_id[id] = {
        action = action,
        target = action == "review" and target or nil,
        plugin = p.name,
        site = status.review_site,
        grant = action == "build" and p.revision_grant or nil,
        rank = rank,
      }
      rows[#rows + 1] = {
        id = id,
        title = label .. " · " .. p.name,
        subtitle = subtitle,
        icon = action == "build" and "gear" or "branch",
        detail = detail,
      }
    end
  end
  if #rows == 0 then
    return M.show_report("Plugin revisions", {
      {
        title = status.review_site and "No managed Git plugins to review" or "Revision approval is off or unavailable",
        subtitle = "Check security.require_revision_approval on this host.",
        icon = "gear",
      },
    }, ctx)
  end
  table.sort(rows, function(a, b)
    local x, y = by_id[a.id], by_id[b.id]
    if x.rank ~= y.rank then
      return x.rank < y.rank
    end
    return x.plugin < y.plugin
  end)
  local choice = pick(ctx, "Review Plugin Revisions", rows, "Choose a plugin · More targets in Plugins: Manage")
  local args = by_id[choice]
  if args then
    start_review(ctx, args)
  end
end

-- Manual fallback when the pane is unavailable. Never fill this prompt
-- from the latest run, which might be a different review.
local function revision_picker(p, ctx)
  local items = {}
  local function review(id, title)
    items[#items + 1] =
      { id = id, title = title, subtitle = "Saves selected file excerpts in the run log", icon = "branch" }
  end
  if p.installed then
    review("current", "Review Installed Revision")
    if not p.pin then
      review("update", "Check for changes")
    end
  else
    review("install", "Review Install")
  end
  if p.locked_commit then
    review("restore", "Review Restore")
  end
  items[#items + 1] = { id = "approve", title = "Approve with Review Token…", icon = "tag" }
  items[#items + 1] = { id = "skip", title = "Skip with Review Token…", icon = "clock" }
  items[#items + 1] = { id = "revoke", title = "Revoke All Revision Approvals…", icon = "gear" }
  local choice = pick(ctx, "Revision Approval · " .. p.name, items)
  if not choice then
    return
  end
  local args = { plugin = p.name, action = choice }
  if choice == "approve" or choice == "skip" then
    local label = choice == "approve" and "Approve" or "Skip"
    local token, reason, detail = rex.ui.input({
      title = Host.title(ctx, label .. " reviewed revision of " .. p.name),
      placeholder = "Paste the review token from this host",
      confirm = label,
    })
    if token == nil and reason ~= "cancelled" then
      error("Could not request the review token: " .. tostring(detail or reason), 0)
    end
    if not token or token == "" then
      return
    end
    args.token = token
  elseif choice == "revoke" then
    if
      pick(ctx, "Revoke all revision approvals for " .. p.name .. "?", {
        { id = "cancel", title = "Keep Approvals", icon = "tag" },
        { id = "confirm", title = "Revoke All and Reload", icon = "gear" },
      }) ~= "confirm"
    then
      return
    end
  else
    args.action, args.target = "review", choice
  end
  start_review(ctx, args)
end

--- What to do with one plugin. Details shows everything known about it (`M.report`); the rest
--- start background runs, which need `ctx`, the context of the action showing this (see
--- `Job.start`).
---@param p table one of `Manage.status().plugins`
---@param ctx? ClutchContext
function M.show_plugin_detail(p, ctx)
  -- Every row is something to do. Why clutch.rex has no Update here (it doesn't manage its own
  -- checkout) is a thing to read: Details has it in full, and its row says that it is there.
  local items = {
    {
      id = "details",
      title = "Details",
      subtitle = plugin_subtitle(p),
      icon = "document",
      detail = (p.me and not p.managed) and "doesn't update itself" or nil,
    },
  }
  if p.me then
    if p.managed then
      items[#items + 1] = { id = "self-update", title = "Update clutch.rex", icon = "branch" }
      items[#items + 1] = { id = "restore", title = "Restore Locked Commit", icon = "tag" }
    end
    items[#items + 1] = { id = "log", title = "View Recent Commits", icon = "clock" }
  elseif not p.local_plugin and not p.virtual then
    if p.revision then
      items[#items + 1] = {
        id = "revision",
        title = "Revision Approval…",
        subtitle = p.revision_hold or "Review, approve, skip or revoke",
        icon = "tag",
      }
    end
    if not p.installed then
      items[#items + 1] = { id = "install", title = "Install " .. p.name, icon = "plus" }
      if p.locked_commit and p.revision then
        items[#items + 1] = { id = "restore", title = "Restore Locked Commit", icon = "tag" }
      end
    else
      if p.full_commit and not p.pin and not p.dev then
        items[#items + 1] = {
          id = "preview",
          title = "Preview Update",
          subtitle = "Saves selected file excerpts in the run log",
          icon = "branch",
        }
      end
      items[#items + 1] = { id = "update", title = "Update " .. p.name, icon = "branch" }
      items[#items + 1] = { id = "log", title = "View Recent Commits", icon = "clock" }
      items[#items + 1] = { id = "restore", title = "Restore Locked Commit", icon = "tag" }
    end
  end
  -- Older session hosts omit has_build. Keep their named build action.
  if not p.me and p.installed and p.has_build ~= false and not p.revision_hold then
    local build_sub = nil
    if p.needs_build then
      build_sub = "Needs build: " .. p.needs_build
    elseif p.build and p.build.commit then
      build_sub = "Last built at "
        .. p.build.commit
        .. (p.build.adopted and " (assumed; not built by clutch.rex)" or "")
    end
    local label = p.build and p.build.ok and not p.needs_build and "Rebuild " or "Build "
    items[#items + 1] = { id = "build", title = label .. p.name, subtitle = build_sub, icon = "gear" }
  end
  local choice = pick(ctx, "Plugin: " .. p.name, items)
  local titles = {
    install = "Plugins: Install",
    update = "Plugins: Update",
    restore = "Plugins: Restore",
    build = "Plugins: Build",
  }
  if choice == "details" then
    M.report("status", { plugin = p.name }, ctx)
  elseif choice == "log" then
    M.report("log", { plugin = p.name }, ctx)
  elseif choice == "revision" then
    revision_picker(p, ctx)
  elseif choice == "preview" then
    M.show_started(
      "Plugins: Preview Update " .. p.name,
      Host.start(ctx, "check", { plugin = p.name, preview = true }),
      ctx
    )
  elseif choice == "self-update" then
    M.show_started("Plugins: Update clutch.rex", Host.start(ctx, "self-update"), ctx)
  elseif choice and titles[choice] then
    M.show_started(titles[choice] .. " " .. p.name, Host.start(ctx, choice, { plugin = p.name }), ctx)
  end
end

--- Only the local launcher chooses directories. A viewer started by hand could be talking
--- to another machine, so it must never run Git on paths supplied by a server reply.
---@param plugin? string
---@return {name: string, dir: string}[]?
local function log_checkouts(plugin)
  local repos = Manage.log_repos({ plugins = plugin })
  for _, repo in ipairs(repos) do
    if not Platform.is_abs(repo.dir) then
      return nil
    end
  end
  return repos
end

--- Show the viewer at its installation. A desktop chosen from a remote
--- pane needs its own session, never the remote session's new_layer.
---@param ctx? ClutchContext
---@param request table
---@return boolean opened
---@return string? err
local function open_pane(ctx, request)
  local pane = Config.options.ui and Config.options.ui.pane
  if type(pane) ~= "table" then
    return false, "ui.pane is off"
  end
  if ctx and ctx.server ~= nil and not Config.use_desktop_session() then
    return false, "ui.pane.cross_host is set to picker"
  end
  if Platform.windows and request.report == "log" then
    request.checkouts = log_checkouts(request.plugin)
  end
  if ctx and ctx.server ~= nil then
    if M.is_interactive(ctx) and not ctx.target then
      local ok, opened = pcall(require("clutch.desktop").open, ctx, request, pane.bounds)
      if ok and opened then
        return true, nil
      end
    end
    return false, "the desktop viewer is unavailable"
  end
  if type(rex) ~= "table" or type(rex.session) ~= "table" or type(rex.layout) ~= "table" then
    return false, "Rex has no floating panes here"
  end
  request.pane = true
  -- On a session host this is the app's connection to that server.
  if ctx and (ctx.viewer_host or M.is_interactive(ctx)) then
    request.back_client = ctx.client_id
  end
  request.host = ctx and ctx.viewer_host
  request.defer_focus = request.host and true or nil
  local argv, aerr
  if request.review then
    local status = rex.call("server.status")
    if not (status and status.instance_id and request.back_client) then
      return false, "Could not identify the review connection"
    end
    request.instance = status.instance_id
    request.job_state = Job.state_dir()
    argv, aerr = Job.viewer_argv("review", request, ctx)
  elseif request.job then
    argv, aerr = Job.watch_argv(request.job, request, ctx)
  else
    argv, aerr = Job.viewer_argv("report", request, ctx)
  end
  if not argv then
    return false, aerr
  end
  local command = Pane.command(argv)
  local ok, layer, err = pcall(function()
    return rex.session.new_layer({
      bounds = pane.bounds,
      focus = not request.defer_focus,
      layout = rex.layout.block({
        flavor = "com.superlogical.terminal.shell",
        options = { command = command, shell = "none" },
      }),
    })
  end)
  if not ok then
    return false, tostring(layer)
  end
  if type(layer) ~= "table" then
    return false, tostring(err or "session.new_layer failed")
  end
  return true, nil
end

--- Open the run viewer (`clutch.watch`) for background run `id` in the floating pane. The pane
--- only follows the run: closing it doesn't stop the run.
---@param id string
---@param ctx? ClutchContext the context of the action that opens it (see `open_pane`)
---@param blocked? string the command (`sync`, `update`, ...) that didn't start because this run
---   was going: the viewer says so above the run's output
---@return boolean opened
---@return string? err
function M.open_run(id, ctx, blocked, args)
  if not blocked and args and args.review and args.plugin and args.site then
    return open_pane(ctx, { job = id, review = args.review, plugin = args.plugin, site = args.site })
  end
  return open_pane(ctx, { job = id, blocked = blocked })
end

--- Open the report viewer (`clutch.report`) for report `name` in the floating pane.
---@param name string `status`, `health`, `verify`, `profile`, `log`, `clean`, or `shell`
---@param args? {plugin?: string, limit?: number}
---@param ctx? ClutchContext the context of the action that opens it (see `open_pane`)
---@return boolean opened
---@return string? err
function M.open_report(name, args, ctx)
  args = args or {}
  return open_pane(ctx, { report = name, plugin = args.plugin, limit = args.limit })
end

--- Show a background run that just started: its output in a floating pane (`M.open_run`).
---
--- A run that didn't start because another operation holds the lock opens that operation's pane
--- instead, when `Job.start` could name the background run that holds it (`res.blocker`): what
--- the user wants to know then is what is running and when it ends, and the pane says first
--- that theirs didn't start. Only that run is shown, never the latest one on a guess.
---
--- When the pane can't open, or there is no run to show, say so in a picker.
---@param title string
---@param res {started: boolean, cmd?: string, id?: string, log?: string, error?: string, busy?: string, blocker?: string, review_site?: string}
---@param ctx? ClutchContext the context of the action showing this (see `open_pane`)
function M.show_started(title, res, ctx, args)
  local view = { job = res.id }
  if res.review_site and args and args.action == "review" then
    view.review, view.plugin, view.site = args.target, args.plugin, res.review_site
  end
  if res.started and res.id and Host.call(ctx, "watch", view).opened then
    return
  end
  if
    not res.started
    and res.busy
    and res.blocker
    and Host.call(ctx, "watch", { job = res.blocker, blocked = res.cmd }).opened
  then
    return
  end
  local lines = {}
  if res.started then
    lines[#lines + 1] = {
      title = "Started in the background",
      subtitle = res.review_site
          and "Check this run's log. If it has a token, use Revision Approval… in Plugins: Manage for a manual decision."
        or "Rex reloads its config when plugins change. Results: Plugins: Last Background Run",
      icon = "clock",
    }
  else
    lines[#lines + 1] = {
      title = res.busy and "Another operation is running" or "Could not start",
      subtitle = res.error,
      icon = "document",
    }
  end
  if res.log then
    lines[#lines + 1] = { title = "Log", subtitle = res.log, icon = "document" }
  end
  M.show_report(title, lines, ctx)
end

---@param t any
---@return string
local function fmt_time(t)
  if type(t) ~= "number" then
    return "?"
  end
  return os.date("%Y-%m-%d %H:%M:%S", t) --[[@as string]]
end

--- One-line description of the last background run.
---@param last table?
---@return string
function M.job_subtitle(last)
  if not last then
    return "No background run yet"
  end
  local cmd = tostring(last.cmd or "?")
  if last.state == "reloading" then
    local reload = last.exited and ", reload outcome unknown" or ", reload pending"
    return cmd .. " · " .. (last.ok and "done" or "FAILED") .. " " .. fmt_time(last.finished_at) .. reload
  end
  if last.exited then
    return cmd .. " · ended without finishing (exit code " .. tostring(last.exit_code) .. ")"
  end
  if last.unconfirmed then
    return cmd .. " · not confirmed: started " .. fmt_time(last.started_at) .. ", never reported in"
  end
  if last.state ~= "finished" then
    return cmd .. " · running since " .. fmt_time(last.started_at)
  end
  return cmd .. " · " .. (last.ok and "finished" or "FAILED") .. " " .. fmt_time(last.finished_at)
end

--- The lines **Plugins: Last Background Run** shows for `last`, and whether its summary
--- mentions shell hooks.
---@param last table?
---@return {title: string, subtitle?: string, icon: string}[] lines
---@return boolean hooks
function M.job_lines(last)
  local lines = {
    {
      title = M.job_subtitle(last),
      subtitle = last and last.log or nil,
      icon = "clock",
    },
  }
  local hooks = false
  for line in tostring(last and last.summary or ""):gmatch("[^\n]+") do
    local trimmed = line:gsub("^%s+", "")
    if trimmed:sub(1, 5) == "shell" then
      hooks = true
    end
    lines[#lines + 1] = { title = trimmed, icon = "document" }
  end
  if last and last.exited and last.state == "reloading" then
    lines[#lines + 1] = { title = "The process exited before recording the reload outcome", icon = "document" }
  elseif last and last.exited then
    lines[#lines + 1] = {
      title = "The run's process exited (code " .. tostring(last.exit_code) .. ") before recording its result",
      icon = "document",
    }
  elseif last and last.unconfirmed then
    lines[#lines + 1] = {
      title = "The run never reported in: it probably failed to start (see its log)",
      icon = "document",
    }
  elseif last and last.state == "reloading" then
    lines[#lines + 1] = {
      title = "Rex config reload pending: no outcome recorded yet (if this stays, the run was interrupted)",
      icon = "clock",
    }
  elseif last and last.state == "finished" and last.changed then
    local title = "Rex config not reloaded (reload=false)"
    if last.reload and last.reload_error then
      title = "Rex config reload FAILED: " .. tostring(last.reload_error)
    elseif last.reload and last.reloaded == false then
      title = "Rex config reload FAILED"
    elseif last.reload and last.reloaded then
      title = "Reloaded the Rex config"
    elseif last.reload then
      title = "Requested a Rex config reload"
    end
    lines[#lines + 1] = { title = title, icon = "gear" }
    for _, w in ipairs(last.reload_warnings or {}) do
      lines[#lines + 1] = { title = "Reload warning: " .. tostring(w), icon = "document" }
    end
  end
  return lines, hooks
end

--- Show the last background run: its output in a floating pane (`M.open_run`), which follows it
--- when it is still going; in a picker when the pane can't open.
---@param ctx? ClutchContext the context of the action showing this (see `open_pane`)
function M.show_job(ctx)
  local last = Host.call(ctx, "last").last
  if last and type(last.id) == "string" and Host.call(ctx, "watch", { job = last.id }).opened then
    return
  end
  local lines, hooks = M.job_lines(last)
  local items = {}
  if hooks then
    items[1] = { id = "shell", title = "Review Shell Hooks", icon = "terminal" }
  end
  for i, line in ipairs(lines) do
    items[#items + 1] = { id = "item:" .. i, title = line.title, subtitle = line.subtitle, icon = line.icon }
  end
  if pick(ctx, "Plugins: Last Background Run", items) == "shell" then
    M.show_shell(ctx)
  end
end

--- Choose a plugin, then what to do with it (`M.show_plugin_detail`). A plugin that needs
--- attention says so at the far end of its row.
---
--- With `everything` it is also what Status is when the pane can't open: disabled plugins and
--- unused directories are listed too. There is nothing to choose about those, so they are left
--- out otherwise (Status has them).
---@param ctx? ClutchContext the context of the action showing this (see `M.show_plugin_detail`)
---@param everything? boolean
function M.show_plugins(ctx, everything)
  local st = Host.call(ctx, "status")
  local by_name = {}
  local items = {}
  for _, p in ipairs(st.plugins) do
    by_name[p.name] = p
    items[#items + 1] = {
      id = "plugin:" .. p.name,
      title = p.name,
      subtitle = plugin_subtitle(p),
      icon = "package",
      detail = plugin_flag(p),
    }
  end
  for _, name in ipairs(everything and st.disabled or {}) do
    items[#items + 1] = { id = "disabled:" .. name, title = name, subtitle = "disabled", icon = "package" }
  end
  for _, c in ipairs(everything and st.to_clean or {}) do
    items[#items + 1] = {
      id = "clean:" .. c.name,
      title = c.name,
      subtitle = "unused · run Clean to remove (" .. c.dir .. ")",
      icon = "folder",
    }
  end
  local choice = pick(ctx, "Plugins (" .. tostring(#st.plugins) .. ")", items, "Select a plugin to inspect or manage")
  if choice and choice:sub(1, 7) == "plugin:" then
    local p = by_name[choice:sub(8)]
    if p then
      M.show_plugin_detail(p, ctx)
    end
  end
end

--- The line each shell's startup file needs, as picker rows: what the Shell Hooks overview
--- shows when the pane can't open.
function M.show_shell_snippets(ctx)
  local st = Host.call(ctx, "shell")
  M.show_report("Shell Hook Loader Snippets", {
    { title = "zsh (~/.zshrc)", subtitle = st.snippets.zsh, icon = "terminal" },
    { title = "bash (~/.bashrc)", subtitle = st.snippets.bash, icon = "terminal" },
    { title = "fish (config.fish)", subtitle = st.snippets.fish, icon = "terminal" },
    { title = "PowerShell ($PROFILE)", subtitle = st.snippets.powershell, icon = "terminal" },
  }, ctx)
end

--- One plugin's hook files, as picker rows (state, path, the start of its SHA-256): what
--- Review Hooks shows when the pane can't open. Their text isn't shown here.
---@param name string
function M.show_shell_files(name, ctx)
  local lines = {}
  for _, p in ipairs(Host.call(ctx, "shell", { plugin = name }).plugins or {}) do
    for _, sh in ipairs(Shell.SHELLS) do
      for _, h in ipairs(p.shells[sh] or {}) do
        lines[#lines + 1] = {
          title = "[" .. sh .. "] " .. h.rel .. " — " .. h.state,
          subtitle = h.path .. (h.sha256 and (" · sha256:" .. h.sha256:sub(1, 12)) or ""),
          icon = "document",
        }
      end
    end
  end
  if #lines == 0 then
    lines[1] = { title = name .. " has no shell hooks", icon = "document" }
  end
  M.show_report("Shell Hooks: " .. name, lines, ctx)
end

--- Choose what to do about shell hooks: read the overview, or pick a plugin and review,
--- approve, or revoke its hooks. What there is to read opens in the pane (`M.report`).
---@param ctx? ClutchContext the context of the action showing this (see `open_pane`)
function M.show_shell(ctx)
  local st = Host.call(ctx, "shell")
  local items = {
    {
      id = "overview",
      title = "Overview and Setup",
      subtitle = "Every hook's state, and the line to add to your shell's startup file",
      icon = "terminal",
    },
  }
  local by_name = {}
  for _, p in ipairs(st.plugins or {}) do
    by_name[p.name] = p
    local summary_parts = {}
    for _, sh in ipairs(Shell.SHELLS) do
      local hooks = p.shells[sh]
      if hooks and #hooks > 0 then
        summary_parts[#summary_parts + 1] = sh .. ":" .. hooks[1].state
      end
    end
    items[#items + 1] = {
      id = "plugin:" .. p.name,
      title = p.name,
      subtitle = table.concat(summary_parts, " · "),
      icon = "package",
      detail = (#(p.changed or {}) > 0 or #(p.pending or {}) > 0) and "needs approval" or nil,
    }
  end
  if #(st.plugins or {}) == 0 then
    -- Nothing to choose: the overview says that no plugin ships hooks, and how to set up.
    M.report("shell", nil, ctx)
    return
  end

  local choice = pick(ctx, "Plugins: Shell Hooks", items, "Manage plugin shell hooks")
  if choice == "overview" then
    M.report("shell", nil, ctx)
  elseif choice and choice:sub(1, 7) == "plugin:" then
    local name = choice:sub(8)
    if by_name[name] then
      local act = pick(ctx, "Shell Hooks: " .. name, {
        {
          id = "review",
          title = "Review Hooks",
          subtitle = "Read what each hook runs before you approve it",
          icon = "document",
        },
        {
          id = "approve",
          title = "Approve All Hooks",
          subtitle = "Pin these versions by SHA-256. Each shell also needs a loader line.",
          icon = "terminal",
        },
        {
          id = "revoke",
          title = "Revoke Approval",
          subtitle = "New shells stop loading them",
          icon = "terminal",
        },
      })
      if act == "review" then
        M.report("shell", { plugin = name }, ctx)
      elseif act == "approve" then
        local res = Host.call(ctx, "approve", { plugin = name })
        local ok, err = res.ok, res.error
        if not ok then
          -- Saved, but the loaders don't match it: "Not approved" would be wrong, and so would
          -- "not active", since they may source some of the hooks. The subtitle says what happened.
          local title = res.saved and "Approved, with problems" or "Not approved"
          M.show_report("Shell Hooks: " .. name, { { title = title, subtitle = err, icon = "document" } }, ctx)
          return
        end
        local setup = {
          {
            id = "overview",
            title = "Overview and Setup",
            subtitle = "Copy each loader once into your shell's startup file, then open a new pane.",
            icon = "terminal",
          },
        }
        for _, sh in ipairs(Shell.SHELLS) do
          local hooks = by_name[name].shells[sh]
          if hooks and #hooks > 0 and st.snippets[sh] then
            setup[#setup + 1] = {
              id = "setup:" .. sh,
              title = sh == "powershell" and "PowerShell — add to $PROFILE" or sh .. " loader",
              subtitle = st.snippets[sh],
              icon = "terminal",
            }
          end
        end
        if pick(ctx, "Approved shell hooks: " .. name, setup, "Select a row to see the lines to copy") then
          M.report("shell", nil, ctx)
        end
      elseif act == "revoke" then
        local res = Host.call(ctx, "revoke", { plugin = name })
        local ok, err = res.ok, res.error
        M.show_report("Shell Hooks: " .. name, {
          {
            title = ok and "Revoked shell hook approval" or "Not revoked",
            subtitle = ok and ("Updated " .. st.loader_dir .. "/init.*") or err,
            icon = "document",
          },
        }, ctx)
      end
    end
  end
end

function M.show_clean_result(res, ctx)
  local lines = {}
  if res.deferred then
    lines[1] = { title = "Clean deferred", subtitle = res.deferred, icon = "folder" }
  end
  local verb = res.dry_run and "Would remove " or "Removed "
  for _, name in ipairs(res.removed or {}) do
    lines[#lines + 1] = { title = verb .. name, icon = "folder" }
  end
  for _, item in ipairs(res.failed or {}) do
    lines[#lines + 1] = { title = "Failed: " .. item.name, subtitle = item.error, icon = "folder" }
  end
  if #lines == 0 then
    lines[1] = { title = "No unused plugins to clean", icon = "folder" }
  end
  M.show_report("Plugins: Clean", lines, ctx)
end

function M.show_verify(res, ctx)
  local lines = {}
  for _, item in ipairs(res.issues or {}) do
    lines[#lines + 1] = {
      title = "[ISSUE] " .. item.name,
      subtitle = table.concat(item.problems or {}, "; "),
      icon = "tag",
    }
  end
  for _, item in ipairs(res.verified or {}) do
    lines[#lines + 1] = {
      title = "[OK] " .. item.name,
      subtitle = "verified @" .. tostring(item.short_commit or item.commit),
      icon = "tag",
    }
  end
  for _, item in ipairs(res.skipped or {}) do
    lines[#lines + 1] = {
      title = "[SKIPPED] " .. item.name,
      subtitle = item.reason,
      icon = "tag",
    }
  end
  if #lines == 0 then
    lines[1] = { title = "No remote plugins to verify", icon = "tag" }
  end
  M.show_report("Plugins: Verify Integrity", lines, ctx)
end

function M.show_health(res, ctx)
  local lines = {}
  for _, c in ipairs(res.checks or {}) do
    lines[#lines + 1] = {
      title = "[" .. c.level:upper() .. "] " .. c.label,
      subtitle = c.detail,
      icon = "document",
    }
  end
  M.show_report("Plugins: Health", lines, ctx)
end

function M.show_profile(res, ctx)
  local lines = {
    {
      title = "Total clutch.setup(): " .. fmt_ms(res.setup_ms),
      subtitle = tostring(#(res.plugins or {})) .. " loaded plugin(s)",
      icon = "clock",
    },
  }
  for _, p in ipairs(res.plugins or {}) do
    lines[#lines + 1] = {
      title = p.name .. " — " .. fmt_ms(p.time_ms),
      icon = "clock",
    }
  end
  M.show_report("Plugins: Startup Profile", lines, ctx)
end

--- The recent commits of one plugin, or the latest commit of each, in a picker.
---@param plugin? string
---@param limit? number
function M.show_log(plugin, limit, ctx)
  if plugin then
    M.show_plugin_log(plugin, limit, ctx)
    return
  end
  local lines = {}
  for name, commits in pairs(Host.call(ctx, "log", { limit = limit })) do
    local head = commits[1]
    if head then
      lines[#lines + 1] = {
        title = name .. " · " .. head.short .. " " .. head.subject,
        subtitle = head.author .. " · " .. head.date,
        icon = "clock",
      }
    end
  end
  table.sort(lines, function(a, b)
    return a.title < b.title
  end)
  M.show_report("Plugins: Recent Commits", lines, ctx)
end

--- Show a read-only report: in the floating pane (`M.open_report`), where it can be read in
--- full, scrolled, and copied; in a picker when the pane can't open.
---@param name "status"|"health"|"verify"|"profile"|"log"|"clean"|"shell"
---@param args? {plugin?: string, limit?: number}
---@param ctx? ClutchContext the context of the action showing this (see `open_pane`)
function M.report(name, args, ctx)
  args = args or {}
  if Host.call(ctx, "report", { report = name, plugin = args.plugin, limit = args.limit }).opened then
    return
  end
  if name == "status" then
    if args.plugin then
      M.show_plugin_info(args.plugin, ctx)
    else
      M.show_plugins(ctx, true)
    end
  elseif name == "health" then
    M.show_health(Host.call(ctx, "health"), ctx)
  elseif name == "verify" then
    M.show_verify(Host.call(ctx, "verify", { plugin = args.plugin }), ctx)
  elseif name == "profile" then
    M.show_profile(Host.call(ctx, "profile"), ctx)
  elseif name == "log" then
    M.show_log(args.plugin, args.limit, ctx)
  elseif name == "clean" then
    M.show_clean_result(Host.call(ctx, "clean"), ctx)
  elseif name == "shell" then
    if args.plugin then
      M.show_shell_files(args.plugin, ctx)
    else
      M.show_shell_snippets(ctx)
    end
  end
end

---@param ctx? ClutchContext the context of the action showing this (see `M.show_plugin_detail`)
function M.show_home(ctx)
  local st = Host.call(ctx, "status")
  local loaded, lazy_count, missing, unbuilt, pending, approved = 0, 0, 0, 0, 0, 0
  for _, p in ipairs(st.plugins) do
    local proposal = Review.proposal_label(p)
    if proposal then
      approved = approved + 1
    end
    if p.needs_approval or (p.revision and not p.installed and not proposal) then
      pending = pending + 1
    end
    if not p.installed then
      missing = missing + 1
    elseif p.needs_build then
      unbuilt = unbuilt + 1
    elseif p.loaded then
      loaded = loaded + 1
    elseif p.lazy then
      lazy_count = lazy_count + 1
    end
  end
  local summary =
    string.format("%d loaded · %d lazy · %d missing · %d cleanable", loaded, lazy_count, missing, #st.to_clean)
  if unbuilt > 0 then
    summary = summary .. string.format(" · %d need build", unbuilt)
  end

  local items = {
    { id = "status", title = "Status", subtitle = summary, icon = "document" },
    {
      id = "plugin",
      title = "Manage a Plugin…",
      subtitle = "Install, update, restore, build, or inspect one plugin",
      icon = "package",
    },
    {
      id = "job",
      title = "Last Background Run",
      subtitle = M.job_subtitle(Host.call(ctx, "last").last),
      icon = "clock",
    },
    {
      id = "sync",
      title = "Sync",
      subtitle = "Install missing, clean unused, and update plugins",
      icon = "branch",
    },
    { id = "install", title = "Install", subtitle = "Clone missing plugins", icon = "plus" },
    { id = "update", title = "Update", subtitle = "Fetch and update installed plugins", icon = "branch" },
    {
      id = "check",
      title = "Check for Updates",
      subtitle = "Fetch remotes without modifying working trees",
      icon = "branch",
    },
    {
      id = "self-update",
      title = "Update clutch.rex",
      subtitle = "Update the plugin manager itself",
      icon = "branch",
    },
    { id = "clean", title = "Clean", subtitle = "Remove unused plugins from " .. st.root, icon = "folder" },
    { id = "restore", title = "Restore", subtitle = "Checkout exact commits from clutch-lock.json", icon = "tag" },
    {
      id = "build",
      title = "Build",
      subtitle = unbuilt > 0 and (tostring(unbuilt) .. " plugin(s) need a build") or "Run build hooks that need to run",
      icon = "gear",
    },
    {
      id = "health",
      title = "Health Check",
      subtitle = "Verify git, specs, repos, and lockfile",
      icon = "document",
    },
    {
      id = "verify",
      title = "Verify Integrity",
      subtitle = "Check lockfile SHAs, origins, dirty trees, and signatures",
      icon = "document",
    },
    {
      id = "shell",
      title = "Shell Hooks",
      subtitle = "Read, approve, or revoke the shell hooks plugins ship",
      icon = "terminal",
    },
    {
      id = "profile",
      title = "Startup Profile",
      subtitle = "Total setup: " .. fmt_ms(st.setup_ms),
      icon = "clock",
    },
    { id = "reload", title = "Reload Rex Config", subtitle = "Run `rex config reload`", icon = "gear" },
  }
  if st.review_site then
    table.insert(items, 2, {
      id = "revisions",
      title = "Review Plugin Revisions…",
      subtitle = approved > 0 and (tostring(approved) .. " approved · Run Install, Update or Restore separately")
        or "Review changes, approve a revision or build it",
      detail = pending > 0 and (tostring(pending) .. " to review") or nil,
      icon = "branch",
    })
  end
  local choice = pick(ctx, "Plugins (clutch)", items, "Choose a plugin action")

  local background = {
    sync = "Plugins: Sync",
    install = "Plugins: Install",
    update = "Plugins: Update",
    check = "Plugins: Check for Updates",
    ["self-update"] = "Plugins: Update clutch.rex",
    clean = "Plugins: Clean",
    restore = "Plugins: Restore",
    build = "Plugins: Build",
  }
  if choice == "status" then
    M.report("status", nil, ctx)
  elseif choice == "revisions" then
    M.show_revisions(ctx, st)
  elseif choice == "plugin" then
    M.show_plugins(ctx)
  elseif choice and background[choice] then
    M.show_started(background[choice], Host.start(ctx, choice), ctx)
  elseif choice == "job" then
    M.show_job(ctx)
  elseif choice == "health" then
    M.report("health", nil, ctx)
  elseif choice == "verify" then
    M.report("verify", nil, ctx)
  elseif choice == "shell" then
    M.show_shell(ctx)
  elseif choice == "profile" then
    M.report("profile", nil, ctx)
  elseif choice == "reload" then
    M.reload(ctx)
  end
end

return M
