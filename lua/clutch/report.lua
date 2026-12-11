-- The report viewer: `rex do <clutch.rex>/bin/clutch.lua cmd=report report=NAME [plugin=NAME]`.
--
-- Shows one read-only report: health, verify, profile, log, or clean (what Clean Unused would
-- remove). The report itself is made by the Rex server, where the loaded plugins, their load
-- errors, and their timings are: the viewer asks the report's action for it (`rex.invoke`,
-- which a script may use for the config's actions) and turns the answer into lines. So it needs
-- a server whose config set clutch.rex up with its actions on, and it never changes anything.
--
-- The **Plugins:** actions open it in a floating pane (`pane=true`, see `clutch.ui`), where
-- `clutch.pane` shows the lines: wrapped to the pane, scrolling when there are more than fit.
-- Run by hand it prints them as they are.
local Pane = require("clutch.pane")

---@class ClutchReport
local M = {}

---@param label string
---@param text string
---@return string
local function row(label, text)
  return ("  %-10s %s"):format(label, text)
end

---@param n integer
---@param one string
---@param many? string
---@return string
local function count(n, one, many)
  return ("%d %s"):format(n, n == 1 and one or (many or (one .. "s")))
end

---@param s any
---@return string
local function one_line(s)
  return (tostring(s):gsub("%s*\n%s*", " "):gsub("^%s+", ""):gsub("%s+$", ""))
end

---@param v any
---@return table[]
local function list(v)
  return type(v) == "table" and v or {}
end

local HEALTH_ORDER = { error = 1, warn = 2, info = 3, ok = 4 }
local HEALTH_LABELS = { error = "ERROR", warn = "WARN", info = "INFO", ok = "OK" }

--- Health Check: problems first, then what is fine.
---@param res table `Manage.health()`
---@return table view a `ClutchPaneView` without its title
local function health(res)
  local checks = {}
  for i, c in ipairs(list(res.checks)) do
    checks[#checks + 1] = { at = i, level = tostring(c.level), label = one_line(c.label), detail = one_line(c.detail) }
  end
  table.sort(checks, function(a, b)
    local la, lb = HEALTH_ORDER[a.level] or 5, HEALTH_ORDER[b.level] or 5
    if la ~= lb then
      return la < lb
    end
    return a.at < b.at
  end)
  local items, errors, warnings = {}, 0, 0
  for _, c in ipairs(checks) do
    errors = errors + (c.level == "error" and 1 or 0)
    warnings = warnings + (c.level == "warn" and 1 or 0)
    items[#items + 1] = row(HEALTH_LABELS[c.level] or c.level:upper(), c.label .. ": " .. c.detail)
  end
  local view = { items = items }
  if errors > 0 then
    view.mark = "fail"
    view.headline = count(errors, "error") .. (warnings > 0 and (", " .. count(warnings, "warning")) or "")
  elseif warnings > 0 then
    view.mark, view.headline = "warn", "No errors, " .. count(warnings, "warning")
  else
    view.mark, view.headline = "ok", "No problems"
  end
  return view
end

--- Verify Integrity: plugins with issues first, one problem to a line.
---@param res table `Manage.verify()`
---@return table view a `ClutchPaneView` without its title
local function verify(res)
  local items = {}
  for _, item in ipairs(list(res.issues)) do
    local problems = list(item.problems)
    items[#items + 1] = row("ISSUE", tostring(item.name) .. ": " .. one_line(problems[1] or "?"))
    for i = 2, #problems do
      items[#items + 1] = { text = string.rep(" ", 13) .. one_line(problems[i]), indent = 13 }
    end
  end
  for _, item in ipairs(list(res.verified)) do
    items[#items + 1] = row("ok", tostring(item.name) .. " @" .. tostring(item.short_commit or item.commit))
  end
  for _, item in ipairs(list(res.skipped)) do
    items[#items + 1] = row("skipped", tostring(item.name) .. ": " .. one_line(item.reason))
  end
  local view = { items = items }
  local issues, verified = #list(res.issues), #list(res.verified)
  if issues > 0 then
    view.mark, view.headline = "fail", count(issues, "plugin has issues", "plugins have issues")
  elseif verified > 0 then
    view.mark, view.headline = "ok", count(verified, "plugin") .. " verified"
  else
    items[#items + 1] = { text = "  No remote plugins to verify", style = "dim" }
  end
  return view
end

---@param ms any
---@return string
local function fmt_ms(ms)
  return type(ms) == "number" and ("%.2fms"):format(ms) or "?"
end

--- Why a plugin was loaded (`plugin._.loaded.reason`), in words.
---@param reason any
---@return string
local function load_reason(reason)
  if type(reason) ~= "table" then
    return ""
  end
  local parts = {}
  for k, v in pairs(reason) do
    if k == "start" then
      parts[#parts + 1] = "at startup"
    elseif k == "dep" then
      parts[#parts + 1] = "needed by " .. tostring(v)
    elseif k == "reload" then
      parts[#parts + 1] = "reloaded"
    else
      parts[#parts + 1] = tostring(k) .. " " .. tostring(v)
    end
  end
  table.sort(parts)
  return table.concat(parts, ", ")
end

--- Startup Profile: the whole setup, then each loaded plugin, slowest first.
---@param res table `Manage.profile()`
---@return table view a `ClutchPaneView` without its title
local function profile(res)
  local plugins = list(res.plugins)
  local items = {
    row("total", fmt_ms(res.setup_ms) .. " in clutch.setup(), " .. count(#plugins, "plugin") .. " loaded"),
  }
  if #plugins > 0 then
    items[#items + 1] = ""
  end
  for _, p in ipairs(plugins) do
    local why = load_reason(p.reason)
    items[#items + 1] = ("  %10s %s%s"):format(
      fmt_ms(p.time_ms),
      tostring(p.name),
      why ~= "" and (" (" .. why .. ")") or ""
    )
  end
  return { items = items }
end

--- Log: each plugin's recent commits, newest first.
---@param res table `Manage.log()`
---@param args table
---@return table view a `ClutchPaneView` without its title
local function log(res, args)
  local names = {}
  for name in pairs(res) do
    names[#names + 1] = tostring(name)
  end
  table.sort(names)
  local items = {}
  for _, name in ipairs(names) do
    -- One plugin asked for: the title already names it.
    if not (args.plugin and #names == 1) then
      if #items > 0 then
        items[#items + 1] = ""
      end
      items[#items + 1] = { text = name, style = "bold" }
    end
    local commits = list(res[name])
    for _, c in ipairs(commits) do
      local text = tostring(c.date or ""):sub(1, 10) .. "  " .. one_line(c.subject or "")
      if c.author and c.author ~= "" then
        text = text .. " (" .. one_line(c.author) .. ")"
      end
      items[#items + 1] = { text = row(tostring(c.short or "?"), text), label = "yellow" }
    end
    if #commits == 0 then
      items[#items + 1] = { text = "  no commits", style = "dim" }
    end
  end
  if #names == 0 then
    items[1] = {
      text = "  No installed git plugins" .. (args.plugin and (" named " .. tostring(args.plugin)) or ""),
      style = "dim",
    }
  end
  return { items = items }
end

--- What Clean Unused would remove.
---@param res table `Manage.clean({ dry_run = true })`
---@return table view a `ClutchPaneView` without its title
local function clean(res)
  local view = { items = {} }
  local items = view.items
  if res.busy then
    items[1] = row("BUSY", one_line(res.busy))
    view.mark, view.headline = "fail", "Another operation is running"
    return view
  end
  for _, name in ipairs(list(res.removed)) do
    items[#items + 1] = row("would rm", tostring(name))
  end
  for _, f in ipairs(list(res.failed)) do
    items[#items + 1] = row("FAILED", tostring(f.name) .. ": " .. one_line(f.error))
  end
  if #list(res.failed) > 0 then
    view.mark, view.headline = "fail", count(#list(res.failed), "directory", "directories") .. " can't be removed"
  elseif #list(res.removed) > 0 then
    view.mark = "warn"
    view.headline = count(#list(res.removed), "unused plugin")
      .. ". Nothing was removed: Plugins: Clean Unused removes them"
  else
    view.mark, view.headline = "ok", "No unused plugins"
  end
  return view
end

---@param name string
---@return fun(args: table): string
local function titled(name)
  return function(args)
    return "Plugins: " .. name .. (args.plugin and (" · " .. tostring(args.plugin)) or "")
  end
end

--- The reports: what each is called, the action that makes it (`clutch.actions`), the arguments
--- that gets, what the pane says while it works, and how its answer becomes lines.
---@type table<string, {title: (fun(args: table): string), action: string, working: string, args: (fun(args: table): table), view: fun(res: table, args: table): table}>
M.REPORTS = {
  health = {
    title = titled("Health Check"),
    action = "clutch_health",
    working = "Checking",
    args = function()
      return {}
    end,
    view = health,
  },
  verify = {
    title = titled("Verify Integrity"),
    action = "clutch_verify",
    working = "Verifying",
    args = function(args)
      return { plugin = args.plugin }
    end,
    view = verify,
  },
  profile = {
    title = titled("Startup Profile"),
    action = "clutch_profile",
    working = "Reading load times",
    args = function()
      return {}
    end,
    view = profile,
  },
  log = {
    title = titled("Log"),
    action = "clutch_log",
    working = "Reading git logs",
    args = function(args)
      -- One plugin: more of its history. All of them: the latest few of each.
      return { plugin = args.plugin, limit = args.limit or (args.plugin and 15 or 5) }
    end,
    view = log,
  },
  clean = {
    title = titled("Clean Unused (dry run)"),
    action = "clutch_clean",
    working = "Looking for unused plugins",
    args = function()
      return { dry_run = true }
    end,
    view = clean,
  },
}

--- The reports' names, in the order the usage text lists them.
M.NAMES = { "health", "verify", "profile", "log", "clean" }

--- Ask the server to run one of the config's actions.
---@param name string
---@param args table
---@return table? result
---@return string? err
local function default_invoke(name, args)
  if type(rex) ~= "table" or type(rex.invoke) ~= "function" then
    return nil, "not running under `rex do`"
  end
  local ok, res, err = pcall(rex.invoke, name, args)
  if not ok then
    return nil, tostring(res)
  end
  if type(res) ~= "table" then
    return nil, tostring(err or "the action returned nothing")
  end
  return res, nil
end

--- The view of report `name` for the action's answer `res`.
---@param name string
---@param res table
---@param args? table
---@return ClutchPaneView
function M.view(name, res, args)
  local def = M.REPORTS[name]
  local view = def.view(res, args or {})
  view.title = def.title(args or {})
  return view
end

---@class ClutchReportEnv: ClutchPaneEnv
---@field invoke? fun(name: string, args: table): table?, string? run one of the config's actions (default: `rex.invoke`)

--- Show a report. Returns 0, 1 when the report found something wrong or couldn't be made, or 2
--- for a report that doesn't exist.
---@param o {report?: any, plugin?: any, limit?: any, pane?: boolean, keys?: boolean}
---@param env? ClutchReportEnv
---@return integer
function M.main(o, env)
  o, env = o or {}, env or {}
  local e = Pane.env(env)
  local def = type(o.report) == "string" and M.REPORTS[o.report] or nil
  if not def then
    e.write(
      "clutch.rex: no report "
        .. Pane.clean(tostring(o.report))
        .. " (reports: "
        .. table.concat(M.NAMES, ", ")
        .. ")\n"
    )
    return 2
  end
  local pane = o.pane == true
  local args = {
    plugin = (type(o.plugin) == "string" and o.plugin ~= "") and o.plugin or nil,
    limit = tonumber(o.limit),
  }
  local refocus = Pane.focuser(pane, e.focus)

  local title = def.title(args)
  refocus()
  if pane then
    e.write(Pane.start(title) .. "\n" .. Pane.DIM .. def.working .. "…" .. Pane.RESET .. "\n")
  end
  local res, err = (env.invoke or default_invoke)(def.action, def.args(args))
  if pane then
    -- The answer may have taken a while, and the first ask may have come too early.
    e.focus()
  end

  local view
  if res then
    view = M.view(o.report, res, args)
  else
    view = {
      title = title,
      items = { row("FAILED", one_line(err)) },
      mark = "fail",
      headline = "Could not make the report",
    }
  end
  Pane.view(view, { pane = pane, keys = o.keys == true }, env, refocus)
  return view.mark == "fail" and 1 or 0
end

return M
