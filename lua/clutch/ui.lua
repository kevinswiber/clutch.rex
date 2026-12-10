local Manage = require("clutch.manage")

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
  return choice
end

local function fmt_ms(ms)
  if type(ms) ~= "number" then
    return ""
  end
  return string.format("%.2fms", ms)
end

local function plugin_subtitle(p)
  local parts = {}
  if p.error then
    parts[#parts + 1] = "ERROR"
  elseif not p.installed then
    parts[#parts + 1] = "not installed"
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
  if p.error then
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

---@param p table
function M.show_plugin_detail(p)
  local items = {}
  if not p.local_plugin and not p.virtual then
    if not p.installed then
      items[#items + 1] = { id = "install", title = "Install " .. p.name, icon = "arrow.down.circle" }
    else
      items[#items + 1] = { id = "update", title = "Update " .. p.name, icon = "arrow.triangle.2.circlepath" }
      items[#items + 1] = { id = "log", title = "View Recent Commits", icon = "clock" }
      items[#items + 1] = { id = "restore", title = "Restore Locked Commit", icon = "lock" }
    end
  end
  items[#items + 1] = { id = "build", title = "Run Build Step", icon = "hammer" }
  items[#items + 1] = { id = "info:state", title = "Status", subtitle = plugin_subtitle(p), icon = plugin_icon(p) }
  if p.dir then
    items[#items + 1] = { id = "info:dir", title = "Directory", subtitle = p.dir, icon = "folder" }
  end
  if p.url then
    items[#items + 1] = { id = "info:url", title = "Repository", subtitle = p.url, icon = "link" }
  end
  if #(p.dependencies or {}) > 0 then
    items[#items + 1] = {
      id = "info:deps",
      title = "Dependencies",
      subtitle = table.concat(p.dependencies, ", "),
      icon = "shippingbox",
    }
  end
  if p.error then
    items[#items + 1] = {
      id = "info:error",
      title = "Error",
      subtitle = p.error,
      icon = "exclamationmark.triangle",
    }
  end

  local choice = pick("Plugin: " .. p.name, items)
  if choice == "install" then
    M.show_install_result(Manage.install({ plugins = p.name }))
  elseif choice == "update" then
    M.show_update_result(Manage.update({ plugins = p.name }))
  elseif choice == "log" then
    M.show_plugin_log(p.name)
  elseif choice == "restore" then
    M.show_restore_result(Manage.restore({ plugins = p.name }))
  elseif choice == "build" then
    M.show_build_result(Manage.build({ plugins = p.name }))
  end
end

function M.show_status()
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
      M.show_plugin_detail(p)
    end
  end
end

--- Prompt the user to approve/inspect/skip any pending or modified shell hooks.
---@param pending table[]?
---@param changed table[]?
function M.prompt_shell_hooks(pending, changed)
  local queue = {}
  for _, item in ipairs(changed or {}) do
    queue[#queue + 1] = { name = item.name, shells = item.shells, entries = item.entries, reason = "changed" }
  end
  for _, item in ipairs(pending or {}) do
    queue[#queue + 1] = { name = item.name, shells = item.shells, entries = item.entries, reason = "pending" }
  end

  for _, item in ipairs(queue) do
    local verb = item.reason == "changed" and "updated its shell hooks" or "includes shell hooks"
    local shell_list = table.concat(item.shells or {}, ", ")
    local done = false
    while not done do
      local choice = pick(
        item.name .. " " .. verb .. " (" .. shell_list .. ")",
        {
          {
            id = "approve",
            title = "Enable Shell Hooks",
            subtitle = "SHA-256 pin and add to " .. Manage.shell_status().loader_dir .. "/init.*",
            icon = "checkmark.shield",
          },
          {
            id = "inspect",
            title = "Inspect Hook Files",
            subtitle = "View hook paths and SHA-256 digests before deciding",
            icon = "magnifyingglass",
          },
          {
            id = "skip",
            title = "Skip / Keep Disabled",
            subtitle = "You can review later via `Plugins: Shell Hooks`",
            icon = "xmark.circle",
          },
        },
        "Review shell hooks before enabling"
      )
      if choice == "approve" then
        Manage.shell_approve(item.name)
        done = true
      elseif choice == "inspect" then
        local inspect_lines = {}
        for _, sh in ipairs({ "zsh", "bash", "fish" }) do
          for _, h in ipairs((item.entries and item.entries[sh]) or {}) do
            inspect_lines[#inspect_lines + 1] = {
              title = "[" .. sh .. "] " .. h.rel .. " (" .. h.state .. ")",
              subtitle = h.path .. (h.sha256 and (" · sha256:" .. h.sha256:sub(1, 12)) or ""),
              icon = "doc.text",
            }
          end
        end
        M.show_report("Shell Hooks: " .. item.name, inspect_lines, false)
      else
        done = true
      end
    end
  end
end

function M.show_shell()
  local st = Manage.shell_status()
  local items = {
    {
      id = "snippets",
      title = "Setup Snippets (zsh / bash / fish)",
      subtitle = "One line to add once to your shell rc file",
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
    local icon = (#(p.changed or {}) > 0 or #(p.pending or {}) > 0) and "exclamationmark.triangle"
      or "checkmark.circle"
    items[#items + 1] = {
      id = "plugin:" .. p.name,
      title = p.name,
      subtitle = table.concat(summary_parts, " · "),
      icon = icon,
    }
  end
  if #(st.plugins or {}) == 0 then
    items[#items + 1] = {
      id = "none",
      title = "No installed plugins ship shell hooks",
      icon = "info.circle",
    }
  end

  local choice = pick("Plugins: Shell Hooks", items, "Manage plugin shell hooks")
  if choice == "snippets" then
    M.show_report("Shell Hook Loader Snippets", {
      { title = "zsh (~/.zshrc)", subtitle = st.snippets.zsh, icon = "terminal" },
      { title = "bash (~/.bashrc)", subtitle = st.snippets.bash, icon = "terminal" },
      { title = "fish (config.fish)", subtitle = st.snippets.fish, icon = "terminal" },
    }, false)
  elseif choice and choice:sub(1, 7) == "plugin:" then
    local name = choice:sub(8)
    local p = by_name[name]
    if p then
      local detail_items = {
        { id = "approve", title = "Approve & Enable All Hooks", subtitle = "SHA-256 pin and regenerate init.*", icon = "checkmark.shield" },
        { id = "revoke", title = "Revoke Approval", subtitle = "Remove from shell-trust.json and init.*", icon = "xmark.circle" },
      }
      for _, sh in ipairs({ "zsh", "bash", "fish" }) do
        for _, h in ipairs(p.shells[sh] or {}) do
          detail_items[#detail_items + 1] = {
            id = "file:" .. sh .. ":" .. h.rel,
            title = "[" .. sh .. "] " .. h.rel .. " — " .. h.state,
            subtitle = h.path .. (h.sha256 and (" · sha256:" .. h.sha256:sub(1, 12)) or ""),
            icon = "doc.text",
          }
        end
      end
      local act = pick("Shell Hooks: " .. name, detail_items)
      if act == "approve" then
        local ok, err = Manage.shell_approve(name)
        M.show_report("Shell Hooks: " .. name, {
          {
            title = ok and "Approved shell hooks" or "Failed to approve",
            subtitle = ok and ("Updated " .. st.loader_dir .. "/init.*") or err,
            icon = ok and "checkmark.circle" or "exclamationmark.triangle",
          },
        }, false)
      elseif act == "revoke" then
        Manage.shell_revoke(name)
        M.show_report("Shell Hooks: " .. name, {
          { title = "Revoked shell hook approval", subtitle = "Updated " .. st.loader_dir .. "/init.*", icon = "checkmark.circle" },
        }, false)
      end
    end
  end
end

function M.show_install_result(res)
  M.prompt_shell_hooks(res.shell_pending, res.shell_changed)
  local lines = {}
  for _, item in ipairs(res.installed or {}) do
    lines[#lines + 1] = {
      title = "Installed " .. item.name,
      subtitle = (item.tag or item.branch or "") .. (item.commit and (" @" .. item.commit) or ""),
      icon = "checkmark.circle",
    }
  end
  for _, item in ipairs(res.failed or {}) do
    lines[#lines + 1] = {
      title = "Failed: " .. item.name,
      subtitle = item.error,
      icon = "exclamationmark.triangle",
    }
  end
  if #lines == 0 then
    lines[1] = { title = "All plugins already installed", icon = "checkmark.circle" }
  end
  M.show_report("Plugins: Install", lines, #(res.installed or {}) > 0)
end

function M.show_update_result(res)
  M.prompt_shell_hooks(res.shell_pending, res.shell_changed)
  local lines = {}
  for _, item in ipairs(res.updated or {}) do
    lines[#lines + 1] = {
      title = "Updated " .. item.name .. " (" .. tostring(item.from or "?") .. " -> " .. tostring(item.to or "?") .. ")",
      subtitle = item.subject,
      icon = "checkmark.circle",
    }
  end
  for _, item in ipairs(res.failed or {}) do
    lines[#lines + 1] = {
      title = "Failed: " .. item.name,
      subtitle = item.error,
      icon = "exclamationmark.triangle",
    }
  end
  if #lines == 0 then
    lines[1] = {
      title = "All plugins up to date",
      subtitle = #(res.pinned or {}) > 0 and ("Pinned: " .. table.concat(res.pinned, ", ")) or nil,
      icon = "checkmark.circle",
    }
  end
  M.show_report("Plugins: Update", lines, #(res.updated or {}) > 0)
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

function M.show_restore_result(res)
  local lines = {}
  for _, item in ipairs(res.restored or {}) do
    lines[#lines + 1] = {
      title = "Restored " .. item.name .. " (" .. tostring(item.from or "?") .. " -> " .. tostring(item.to or "?") .. ")",
      icon = "lock",
    }
  end
  for _, item in ipairs(res.failed or {}) do
    lines[#lines + 1] = { title = "Failed: " .. item.name, subtitle = item.error, icon = "exclamationmark.triangle" }
  end
  if #lines == 0 then
    lines[1] = { title = "All plugins already match clutch-lock.json", icon = "checkmark.circle" }
  end
  M.show_report("Plugins: Restore", lines, #(res.restored or {}) > 0)
end

function M.show_check_result(res)
  local lines = {}
  for _, item in ipairs(res.updates or {}) do
    lines[#lines + 1] = {
      title = item.name .. " (" .. tostring(item.behind) .. " commit(s) behind)",
      subtitle = tostring(item.current) .. " -> " .. tostring(item.target) .. " (" .. tostring(item.ref) .. ")",
      icon = "arrow.down.circle",
    }
  end
  for _, item in ipairs(res.failed or {}) do
    lines[#lines + 1] = { title = "Failed: " .. item.name, subtitle = item.error, icon = "exclamationmark.triangle" }
  end
  if #lines == 0 then
    lines[1] = { title = "All plugins are up to date", icon = "checkmark.circle" }
  end
  M.show_report("Plugins: Check Updates", lines, false)
end

function M.show_build_result(res)
  local lines = {}
  for _, name in ipairs(res.built or {}) do
    lines[#lines + 1] = { title = "Built " .. name, icon = "hammer" }
  end
  for _, item in ipairs(res.failed or {}) do
    lines[#lines + 1] = { title = "Failed: " .. item.name, subtitle = item.error, icon = "exclamationmark.triangle" }
  end
  if #lines == 0 then
    lines[1] = { title = "No plugins had build steps to run", icon = "checkmark.circle" }
  end
  M.show_report("Plugins: Build", lines, false)
end

function M.show_sync_result(res)
  local upd = res.update or {}
  local inst = res.install or {}
  M.prompt_shell_hooks(upd.shell_pending or inst.shell_pending, upd.shell_changed or inst.shell_changed)
  local lines = {}
  for _, item in ipairs(res.install and res.install.installed or {}) do
    lines[#lines + 1] = { title = "Installed " .. item.name, subtitle = item.commit, icon = "arrow.down.circle" }
  end
  for _, name in ipairs(res.clean and res.clean.removed or {}) do
    lines[#lines + 1] = { title = "Cleaned " .. name, icon = "trash" }
  end
  for _, item in ipairs(res.update and res.update.updated or {}) do
    lines[#lines + 1] = {
      title = "Updated " .. item.name .. " (" .. tostring(item.from or "?") .. " -> " .. tostring(item.to or "?") .. ")",
      subtitle = item.subject,
      icon = "checkmark.circle",
    }
  end
  for _, bucket in ipairs({ res.install, res.clean, res.update }) do
    for _, item in ipairs(bucket and bucket.failed or {}) do
      lines[#lines + 1] = {
        title = "Failed: " .. item.name,
        subtitle = item.error,
        icon = "exclamationmark.triangle",
      }
    end
  end
  if #lines == 0 then
    lines[1] = { title = "Everything is already in sync", icon = "checkmark.circle" }
  end
  local changed = #(res.install and res.install.installed or {}) > 0
    or #(res.update and res.update.updated or {}) > 0
    or #(res.clean and res.clean.removed or {}) > 0
  M.show_report("Plugins: Sync", lines, changed)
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

function M.show_home()
  local st = Manage.status()
  local loaded, lazy_count, missing = 0, 0, 0
  for _, p in ipairs(st.plugins) do
    if not p.installed then
      missing = missing + 1
    elseif p.loaded then
      loaded = loaded + 1
    elseif p.lazy then
      lazy_count = lazy_count + 1
    end
  end
  local summary = string.format(
    "%d loaded · %d lazy · %d missing · %d cleanable",
    loaded,
    lazy_count,
    missing,
    #st.to_clean
  )

  local choice = pick("Plugins (clutch)", {
    { id = "status", title = "Installed & Configured Plugins", subtitle = summary, icon = "shippingbox" },
    { id = "sync", title = "Sync", subtitle = "Install missing, clean unused, and update plugins", icon = "arrow.triangle.2.circlepath" },
    { id = "install", title = "Install", subtitle = "Clone missing plugins", icon = "arrow.down.circle" },
    { id = "update", title = "Update", subtitle = "Fetch and update installed plugins", icon = "arrow.up.circle" },
    { id = "check", title = "Check for Updates", subtitle = "Fetch remotes without modifying working trees", icon = "magnifyingglass" },
    { id = "clean", title = "Clean", subtitle = "Remove unused plugins from " .. st.root, icon = "trash" },
    { id = "restore", title = "Restore", subtitle = "Checkout exact commits from clutch-lock.json", icon = "lock" },
    { id = "build", title = "Build", subtitle = "Run plugin build hooks", icon = "hammer" },
    { id = "health", title = "Health Check", subtitle = "Verify git, specs, repos, and lockfile", icon = "stethoscope" },
    { id = "verify", title = "Verify Integrity", subtitle = "Check lockfile SHAs, origins, dirty trees, and signatures", icon = "checkmark.shield" },
    { id = "shell", title = "Shell Hooks", subtitle = "Approve, revoke, or view setup snippets for plugin shell hooks", icon = "terminal" },
    { id = "profile", title = "Startup Profile", subtitle = "Total setup: " .. fmt_ms(st.setup_ms), icon = "stopwatch" },
    { id = "reload", title = "Reload Rex Config", subtitle = "Run `rex config reload`", icon = "arrow.clockwise" },
  }, "Choose a plugin action")

  if choice == "status" then
    M.show_status()
  elseif choice == "sync" then
    M.show_sync_result(Manage.sync())
  elseif choice == "install" then
    M.show_install_result(Manage.install())
  elseif choice == "update" then
    M.show_update_result(Manage.update())
  elseif choice == "check" then
    M.show_check_result(Manage.check())
  elseif choice == "clean" then
    M.show_clean_result(Manage.clean())
  elseif choice == "restore" then
    M.show_restore_result(Manage.restore())
  elseif choice == "build" then
    M.show_build_result(Manage.build())
  elseif choice == "health" then
    M.show_health(Manage.health())
  elseif choice == "verify" then
    M.show_verify(Manage.verify())
  elseif choice == "shell" then
    M.show_shell()
  elseif choice == "profile" then
    M.show_profile(Manage.profile())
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
