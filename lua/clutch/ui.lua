local Config = require("clutch.core.config")
local Job = require("clutch.manage.job")
local Manage = require("clutch.manage")
local Pane = require("clutch.pane")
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

---@param title string
---@param items table[]
---@param placeholder? string
---@return string? choice
local function pick(title, items, placeholder)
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
  elseif p.needs_build then
    parts[#parts + 1] = "needs build" .. held_note(p)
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
  return table.concat(parts, " · ")
end

local function plugin_icon(p)
  if p.error or p.needs_build or p.incomplete or p.held_back then
    return "exclamationmark.triangle"
  elseif not p.installed then
    return "arrow.down.circle"
  elseif p.loaded then
    return "checkmark.circle"
  end
  return "circle"
end

---@param title string
---@param lines {title: string, subtitle?: string, icon?: string}[]
---@param allow_reload? boolean
function M.show_report(title, lines, allow_reload)
  local items = {}
  if allow_reload then
    items[#items + 1] = {
      id = "reload",
      title = "Reload Rex Config",
      subtitle = "Apply updated plugins via `rex config reload`",
      icon = "arrow.clockwise",
    }
  end
  for i, line in ipairs(lines) do
    items[#items + 1] = {
      id = "item:" .. tostring(i),
      title = line.title,
      subtitle = line.subtitle,
      icon = line.icon,
    }
  end
  if #items == 0 then
    items[1] = { id = "done", title = "Nothing to report", icon = "checkmark.circle" }
  end
  local choice = pick(title, items)
  if choice == "reload" then
    local res = Manage.reload_config()
    if not res.reloaded then
      M.show_report("Reload Rex Config", {
        {
          title = "Reload failed",
          subtitle = res.error,
          icon = "exclamationmark.triangle",
        },
      }, false)
    end
  end
end

---@param name string
function M.show_plugin_log(name, limit)
  local logs = Manage.log({ plugins = name, limit = limit or 15 })
  local entries = logs[name] or {}
  local lines = {}
  for _, c in ipairs(entries) do
    lines[#lines + 1] = {
      title = c.short .. "  " .. c.subject,
      subtitle = c.author .. " · " .. c.date,
      icon = "clock",
    }
  end
  M.show_report("Log: " .. name, lines, false)
end

--- What is known about one plugin, as picker rows: what Details shows when the pane can't open.
---@param name string
function M.show_plugin_info(name)
  local p
  for _, candidate in ipairs(Manage.status().plugins) do
    if candidate.name == name then
      p = candidate
    end
  end
  if not p then
    M.show_report(
      "Plugin: " .. name,
      { { title = "No plugin named " .. name, icon = "exclamationmark.triangle" } },
      false
    )
    return
  end
  local items = {}
  items[#items + 1] = { title = "Status", subtitle = plugin_subtitle(p), icon = plugin_icon(p) }
  if p.build and p.build.error then
    items[#items + 1] = {
      title = "Last Build Failed",
      subtitle = p.build.error,
      icon = "exclamationmark.triangle",
    }
  end
  if p.dir then
    items[#items + 1] = { title = "Directory", subtitle = p.dir, icon = "folder" }
  end
  if p.url then
    items[#items + 1] = { title = "Repository", subtitle = p.url, icon = "link" }
  end
  if #(p.dependencies or {}) > 0 then
    items[#items + 1] = {
      title = "Dependencies",
      subtitle = table.concat(p.dependencies, ", "),
      icon = "shippingbox",
    }
  end
  if p.broken then
    items[#items + 1] = {
      title = "Broken",
      subtitle = p.broken,
      icon = "exclamationmark.triangle",
    }
  end
  if p.error then
    items[#items + 1] = {
      title = "Error",
      subtitle = p.error,
      icon = "exclamationmark.triangle",
    }
  end

  if p.me and not p.managed then
    items[#items + 1] = {
      title = "Does not update itself",
      subtitle = p.skip_reason,
      icon = "exclamationmark.triangle",
    }
  end
  M.show_report("Plugin: " .. name, items, false)
end

--- What to do with one plugin. Details shows everything known about it (`M.report`); the rest
--- start background runs, which need `ctx`, the context of the action showing this (see
--- `Job.start`).
---@param p table one of `Manage.status().plugins`
---@param ctx? RexContext
function M.show_plugin_detail(p, ctx)
  local items = {
    { id = "details", title = "Details", subtitle = plugin_subtitle(p), icon = "document" },
  }
  if p.me then
    if p.managed then
      items[#items + 1] = { id = "self-update", title = "Update clutch.rex", icon = "arrow.triangle.2.circlepath" }
      items[#items + 1] = { id = "restore", title = "Restore Locked Commit", icon = "lock" }
    else
      items[#items + 1] = {
        id = "info:managed",
        title = "Does not update itself",
        subtitle = p.skip_reason,
        icon = "exclamationmark.triangle",
      }
    end
    items[#items + 1] = { id = "log", title = "View Recent Commits", icon = "clock" }
  elseif not p.local_plugin and not p.virtual then
    if not p.installed then
      items[#items + 1] = { id = "install", title = "Install " .. p.name, icon = "arrow.down.circle" }
    else
      items[#items + 1] = { id = "update", title = "Update " .. p.name, icon = "arrow.triangle.2.circlepath" }
      items[#items + 1] = { id = "log", title = "View Recent Commits", icon = "clock" }
      items[#items + 1] = { id = "restore", title = "Restore Locked Commit", icon = "lock" }
    end
  end
  if not p.me then
    local build_sub = nil
    if p.needs_build then
      build_sub = "Needs build: " .. p.needs_build
    elseif p.build and p.build.commit then
      build_sub = "Last built at "
        .. p.build.commit
        .. (p.build.adopted and " (assumed; not built by clutch.rex)" or "")
    end
    items[#items + 1] = { id = "build", title = "Run Build Step", subtitle = build_sub, icon = "hammer" }
  end
  local choice = pick("Plugin: " .. p.name, items)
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
  elseif choice == "self-update" then
    M.show_started("Plugins: Update clutch.rex", Job.start("self-update", nil, { ctx = ctx }), ctx)
  elseif choice and titles[choice] then
    M.show_started(titles[choice] .. " " .. p.name, Job.start(choice, { plugin = p.name }, { ctx = ctx }), ctx)
  end
end

--- Open one of the script's viewers in a floating pane over the active window (`ui.pane`
--- says where; `ui.pane = false` turns the pane off). The viewer runs through a shell that
--- first sets the terminal up for single keys (see `Pane.SH`).
---
--- Never for an action whose session is on another Rex server (`ctx.server` is set): the pane
--- would open in that session, so on that server's machine, and its command, the run's files,
--- and this server's actions are all here (Rex docs, "Where Lua Runs"; docs/decisions.md 3). The
--- pickers answer then. So every caller passes the context of the action it works for.
---
--- Never on Windows either, for now: the viewer needs `sh` and `stty` to read single keys, and
--- nothing there has been tried in Rex for Windows (docs/decisions.md 28).
---@param ctx? RexContext the context of the action that opens the pane
---@param build fun(): string[]?, string? the viewer's command (`Job.viewer_argv`), or nil and why not
---@return boolean opened
---@return string? err
local function open_pane(ctx, build)
  local pane = Config.options.ui and Config.options.ui.pane
  if type(pane) ~= "table" then
    return false, "ui.pane is off"
  end
  if type(ctx) == "table" and ctx.server ~= nil then
    return false, "the session is on another Rex server"
  end
  if Platform.windows then
    return false, "the floating pane isn't available on Windows yet"
  end
  if type(rex) ~= "table" or type(rex.session) ~= "table" or type(rex.layout) ~= "table" then
    return false, "Rex has no floating panes here"
  end
  local argv, aerr = build()
  if not argv then
    return false, aerr
  end
  local command = { "/bin/sh", "-c", Pane.SH, "sh" }
  for _, a in ipairs(argv) do
    command[#command + 1] = a
  end
  local ok, layer, err = pcall(function()
    return rex.session.new_layer({
      bounds = pane.bounds,
      focus = true,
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
---@param ctx? RexContext the context of the action that opens it (see `open_pane`)
---@return boolean opened
---@return string? err
function M.open_run(id, ctx)
  return open_pane(ctx, function()
    return Job.watch_argv(id, { pane = true }, ctx)
  end)
end

--- Open the report viewer (`clutch.report`) for report `name` in the floating pane. The viewer
--- asks this server's actions for the report, so nothing is computed here.
---@param name string `status`, `health`, `verify`, `profile`, `log`, `clean`, or `shell`
---@param args? {plugin?: string, limit?: number}
---@param ctx? RexContext the context of the action that opens it (see `open_pane`)
---@return boolean opened
---@return string? err
function M.open_report(name, args, ctx)
  args = args or {}
  return open_pane(ctx, function()
    return Job.viewer_argv("report", { report = name, plugin = args.plugin, limit = args.limit, pane = true }, ctx)
  end)
end

--- Show a background run that just started: its output in a floating pane (`M.open_run`). When
--- the pane can't open, or the run didn't start, say so in a picker.
---@param title string
---@param res {started: boolean, id?: string, log?: string, error?: string, busy?: string}
---@param ctx? RexContext the context of the action showing this (see `open_pane`)
function M.show_started(title, res, ctx)
  if res.started and res.id and M.open_run(res.id, ctx) then
    return
  end
  local lines = {}
  if res.started then
    lines[#lines + 1] = {
      title = "Started in the background",
      subtitle = "Rex reloads its config when plugins change. Results: Plugins: Last Background Run",
      icon = "arrow.triangle.2.circlepath",
    }
  else
    lines[#lines + 1] = {
      title = res.busy and "Another operation is running" or "Could not start",
      subtitle = res.error,
      icon = "exclamationmark.triangle",
    }
  end
  if res.log then
    lines[#lines + 1] = { title = "Log", subtitle = res.log, icon = "doc.text" }
  end
  M.show_report(title, lines, false)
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
    return cmd .. " · " .. (last.ok and "done" or "FAILED") .. " " .. fmt_time(last.finished_at) .. ", reload pending"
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
      icon = (last and ((last.state == "finished" and not last.ok) or last.exited or last.unconfirmed))
          and "exclamationmark.triangle"
        or "clock",
    },
  }
  local hooks = false
  for line in tostring(last and last.summary or ""):gmatch("[^\n]+") do
    local trimmed = line:gsub("^%s+", "")
    if trimmed:sub(1, 5) == "shell" then
      hooks = true
    end
    lines[#lines + 1] = { title = trimmed, icon = "circle" }
  end
  if last and last.exited then
    lines[#lines + 1] = {
      title = "The run's process exited (code " .. tostring(last.exit_code) .. ") before recording its result",
      icon = "exclamationmark.triangle",
    }
  elseif last and last.unconfirmed then
    lines[#lines + 1] = {
      title = "The run never reported in: it probably failed to start (see its log)",
      icon = "exclamationmark.triangle",
    }
  elseif last and last.state == "reloading" then
    lines[#lines + 1] = {
      title = "Rex config reload pending: no outcome recorded yet (if this stays, the run was interrupted)",
      icon = "clock",
    }
  elseif last and last.state == "finished" and last.changed then
    local title, icon = "Rex config not reloaded (reload=false)", "arrow.clockwise"
    if last.reload and last.reload_error then
      title, icon = "Rex config reload FAILED: " .. tostring(last.reload_error), "exclamationmark.triangle"
    elseif last.reload and last.reloaded == false then
      title, icon = "Rex config reload FAILED", "exclamationmark.triangle"
    elseif last.reload and last.reloaded then
      title = "Reloaded the Rex config"
    elseif last.reload then
      title = "Requested a Rex config reload"
    end
    lines[#lines + 1] = { title = title, icon = icon }
    for _, w in ipairs(last.reload_warnings or {}) do
      lines[#lines + 1] = { title = "Reload warning: " .. tostring(w), icon = "exclamationmark.circle" }
    end
  end
  return lines, hooks
end

--- Show the last background run: its output in a floating pane (`M.open_run`), which follows it
--- when it is still going; in a picker when the pane can't open.
---@param ctx? RexContext the context of the action showing this (see `open_pane`)
function M.show_job(ctx)
  local last = Job.last()
  if last and type(last.id) == "string" and M.open_run(last.id, ctx) then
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
  if pick("Plugins: Last Background Run", items) == "shell" then
    M.show_shell(ctx)
  end
end

--- Choose a plugin, then what to do with it (`M.show_plugin_detail`). Also what Status is when
--- the pane can't open: each row says the plugin's state.
---@param ctx? RexContext the context of the action showing this (see `M.show_plugin_detail`)
function M.show_plugins(ctx)
  local st = Manage.status()
  local by_name = {}
  local items = {}
  for _, p in ipairs(st.plugins) do
    by_name[p.name] = p
    items[#items + 1] = {
      id = "plugin:" .. p.name,
      title = p.name,
      subtitle = plugin_subtitle(p),
      icon = plugin_icon(p),
    }
  end
  for _, name in ipairs(st.disabled) do
    items[#items + 1] = {
      id = "disabled:" .. name,
      title = name,
      subtitle = "disabled",
      icon = "minus.circle",
    }
  end
  for _, c in ipairs(st.to_clean) do
    items[#items + 1] = {
      id = "clean:" .. c.name,
      title = c.name,
      subtitle = "unused · run Clean to remove (" .. c.dir .. ")",
      icon = "trash",
    }
  end
  local choice = pick("Plugins (" .. tostring(#st.plugins) .. ")", items, "Select a plugin to inspect or manage")
  if choice and choice:sub(1, 7) == "plugin:" then
    local p = by_name[choice:sub(8)]
    if p then
      M.show_plugin_detail(p, ctx)
    end
  end
end

--- The line each shell's startup file needs, as picker rows: what the Shell Hooks overview
--- shows when the pane can't open.
function M.show_shell_snippets()
  local st = Manage.shell_status()
  M.show_report("Shell Hook Loader Snippets", {
    { title = "zsh (~/.zshrc)", subtitle = st.snippets.zsh, icon = "terminal" },
    { title = "bash (~/.bashrc)", subtitle = st.snippets.bash, icon = "terminal" },
    { title = "fish (config.fish)", subtitle = st.snippets.fish, icon = "terminal" },
  }, false)
end

--- One plugin's hook files, as picker rows (state, path, the start of its SHA-256): what
--- Review Hooks shows when the pane can't open. Their text isn't shown here.
---@param name string
function M.show_shell_files(name)
  local lines = {}
  for _, p in ipairs(Manage.shell_status({ plugins = name }).plugins or {}) do
    for _, sh in ipairs({ "zsh", "bash", "fish" }) do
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
  M.show_report("Shell Hooks: " .. name, lines, false)
end

--- Choose what to do about shell hooks: read the overview, or pick a plugin and review,
--- approve, or revoke its hooks. What there is to read opens in the pane (`M.report`).
---@param ctx? RexContext the context of the action showing this (see `open_pane`)
function M.show_shell(ctx)
  local st = Manage.shell_status()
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
    for _, sh in ipairs({ "zsh", "bash", "fish" }) do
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
    items[#items + 1] = {
      id = "none",
      title = "No installed plugins ship shell hooks",
      icon = "document",
    }
  end

  local choice = pick("Plugins: Shell Hooks", items, "Manage plugin shell hooks")
  if choice == "overview" then
    M.report("shell", nil, ctx)
  elseif choice and choice:sub(1, 7) == "plugin:" then
    local name = choice:sub(8)
    if by_name[name] then
      local act = pick("Shell Hooks: " .. name, {
        {
          id = "review",
          title = "Review Hooks",
          subtitle = "Read what each hook runs before you approve it",
          icon = "document",
        },
        {
          id = "approve",
          title = "Approve All Hooks",
          subtitle = "Your shells load them from now on, as they are now (pinned by SHA-256)",
        },
        {
          id = "revoke",
          title = "Revoke Approval",
          subtitle = "New shells stop loading them",
        },
      })
      if act == "review" then
        M.report("shell", { plugin = name }, ctx)
      elseif act == "approve" then
        local ok, err = Manage.shell_approve(name)
        M.show_report("Shell Hooks: " .. name, {
          {
            title = ok and "Approved shell hooks" or "Not approved",
            subtitle = ok and ("Updated " .. st.loader_dir .. "/init.*") or err,
            icon = "document",
          },
        }, false)
      elseif act == "revoke" then
        local ok, err = Manage.shell_revoke(name)
        M.show_report("Shell Hooks: " .. name, {
          {
            title = ok and "Revoked shell hook approval" or "Not revoked",
            subtitle = ok and ("Updated " .. st.loader_dir .. "/init.*") or err,
            icon = "document",
          },
        }, false)
      end
    end
  end
end

function M.show_clean_result(res)
  local lines = {}
  local verb = res.dry_run and "Would remove " or "Removed "
  for _, name in ipairs(res.removed or {}) do
    lines[#lines + 1] = { title = verb .. name, icon = "trash" }
  end
  for _, item in ipairs(res.failed or {}) do
    lines[#lines + 1] = { title = "Failed: " .. item.name, subtitle = item.error, icon = "exclamationmark.triangle" }
  end
  if #lines == 0 then
    lines[1] = { title = "No unused plugins to clean", icon = "checkmark.circle" }
  end
  M.show_report("Plugins: Clean", lines, false)
end

function M.show_verify(res)
  local lines = {}
  for _, item in ipairs(res.issues or {}) do
    lines[#lines + 1] = {
      title = "[ISSUE] " .. item.name,
      subtitle = table.concat(item.problems or {}, "; "),
      icon = "exclamationmark.triangle",
    }
  end
  for _, item in ipairs(res.verified or {}) do
    lines[#lines + 1] = {
      title = "[OK] " .. item.name,
      subtitle = "verified @" .. tostring(item.short_commit or item.commit),
      icon = "checkmark.shield",
    }
  end
  for _, item in ipairs(res.skipped or {}) do
    lines[#lines + 1] = {
      title = "[SKIPPED] " .. item.name,
      subtitle = item.reason,
      icon = "minus.circle",
    }
  end
  if #lines == 0 then
    lines[1] = { title = "No remote plugins to verify", icon = "checkmark.circle" }
  end
  M.show_report("Plugins: Verify Integrity", lines, false)
end

function M.show_health(res)
  local icon_map = {
    ok = "checkmark.circle",
    info = "info.circle",
    warn = "exclamationmark.triangle",
    error = "xmark.octagon",
  }
  local lines = {}
  for _, c in ipairs(res.checks or {}) do
    lines[#lines + 1] = {
      title = "[" .. c.level:upper() .. "] " .. c.label,
      subtitle = c.detail,
      icon = icon_map[c.level] or "circle",
    }
  end
  M.show_report("Plugins: Health", lines, false)
end

function M.show_profile(res)
  local lines = {
    {
      title = "Total clutch.setup(): " .. fmt_ms(res.setup_ms),
      subtitle = tostring(#(res.plugins or {})) .. " loaded plugin(s)",
      icon = "stopwatch",
    },
  }
  for _, p in ipairs(res.plugins or {}) do
    lines[#lines + 1] = {
      title = p.name .. " — " .. fmt_ms(p.time_ms),
      icon = "bolt",
    }
  end
  M.show_report("Plugins: Startup Profile", lines, false)
end

--- The recent commits of one plugin, or the latest commit of each, in a picker.
---@param plugin? string
---@param limit? number
function M.show_log(plugin, limit)
  if plugin then
    M.show_plugin_log(plugin, limit)
    return
  end
  local lines = {}
  for name, commits in pairs(Manage.log({ limit = limit })) do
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
  M.show_report("Plugins: Recent Commits", lines, false)
end

--- Show a read-only report: in the floating pane (`M.open_report`), where it can be read in
--- full, scrolled, and copied; in a picker when the pane can't open.
---@param name "status"|"health"|"verify"|"profile"|"log"|"clean"|"shell"
---@param args? {plugin?: string, limit?: number}
---@param ctx? RexContext the context of the action showing this (see `open_pane`)
function M.report(name, args, ctx)
  args = args or {}
  if M.open_report(name, args, ctx) then
    return
  end
  if name == "status" then
    if args.plugin then
      M.show_plugin_info(args.plugin)
    else
      M.show_plugins(ctx)
    end
  elseif name == "health" then
    M.show_health(Manage.health())
  elseif name == "verify" then
    M.show_verify(Manage.verify({ plugins = args.plugin }))
  elseif name == "profile" then
    M.show_profile(Manage.profile())
  elseif name == "log" then
    M.show_log(args.plugin, args.limit)
  elseif name == "clean" then
    M.show_clean_result(Manage.clean({ dry_run = true }))
  elseif name == "shell" then
    if args.plugin then
      M.show_shell_files(args.plugin)
    else
      M.show_shell_snippets()
    end
  end
end

---@param ctx? RexContext the context of the action showing this (see `M.show_plugin_detail`)
function M.show_home(ctx)
  local st = Manage.status()
  local loaded, lazy_count, missing, unbuilt = 0, 0, 0, 0
  for _, p in ipairs(st.plugins) do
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

  local choice = pick("Plugins (clutch)", {
    { id = "status", title = "Status", subtitle = summary, icon = "package" },
    {
      id = "plugin",
      title = "Manage a Plugin…",
      subtitle = "Install, update, restore, build, or inspect one plugin",
      icon = "gear",
    },
    { id = "job", title = "Last Background Run", subtitle = M.job_subtitle(Job.last()), icon = "clock" },
    {
      id = "sync",
      title = "Sync",
      subtitle = "Install missing, clean unused, and update plugins",
      icon = "arrow.triangle.2.circlepath",
    },
    { id = "install", title = "Install", subtitle = "Clone missing plugins", icon = "arrow.down.circle" },
    { id = "update", title = "Update", subtitle = "Fetch and update installed plugins", icon = "arrow.up.circle" },
    {
      id = "check",
      title = "Check for Updates",
      subtitle = "Fetch remotes without modifying working trees",
      icon = "magnifyingglass",
    },
    {
      id = "self-update",
      title = "Update clutch.rex",
      subtitle = "Update the plugin manager itself",
      icon = "arrow.up.circle",
    },
    { id = "clean", title = "Clean", subtitle = "Remove unused plugins from " .. st.root, icon = "trash" },
    { id = "restore", title = "Restore", subtitle = "Checkout exact commits from clutch-lock.json", icon = "lock" },
    {
      id = "build",
      title = "Build",
      subtitle = unbuilt > 0 and (tostring(unbuilt) .. " plugin(s) need a build") or "Run build hooks that need to run",
      icon = "hammer",
    },
    {
      id = "health",
      title = "Health Check",
      subtitle = "Verify git, specs, repos, and lockfile",
      icon = "stethoscope",
    },
    {
      id = "verify",
      title = "Verify Integrity",
      subtitle = "Check lockfile SHAs, origins, dirty trees, and signatures",
      icon = "checkmark.shield",
    },
    {
      id = "shell",
      title = "Shell Hooks",
      subtitle = "Approve, revoke, or view setup snippets for plugin shell hooks",
      icon = "terminal",
    },
    {
      id = "profile",
      title = "Startup Profile",
      subtitle = "Total setup: " .. fmt_ms(st.setup_ms),
      icon = "stopwatch",
    },
    { id = "reload", title = "Reload Rex Config", subtitle = "Run `rex config reload`", icon = "arrow.clockwise" },
  }, "Choose a plugin action")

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
  elseif choice == "plugin" then
    M.show_plugins(ctx)
  elseif choice and background[choice] then
    M.show_started(background[choice], Job.start(choice, nil, { ctx = ctx }), ctx)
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
    local res = Manage.reload_config()
    if not res.reloaded then
      M.show_report("Reload Rex Config", {
        {
          title = "Reload failed",
          subtitle = res.error,
          icon = "exclamationmark.triangle",
        },
      }, false)
    end
  end
end

return M
