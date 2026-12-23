-- The report viewer: `rex do <clutch.rex>/bin/clutch.lua cmd=report report=NAME [plugin=NAME]`.
--
-- Shows one read-only report: status (every plugin, or one in detail), health, verify, profile,
-- log, clean (what Clean Unused would remove), or shell (every shell hook's state, or one
-- plugin's hooks to read before approving them). The report itself is made by the Rex server, where the loaded plugins, their load
-- errors, and their timings are: the viewer asks the report's action for it (`rex.invoke`,
-- which a script may use for the config's actions) and turns the answer into lines. So it needs
-- a server whose config set clutch.rex up with its actions on, and it never changes anything.
-- For Log in a Windows pane, the server selects the repositories and the viewer runs Git.
--
-- The **Plugins:** actions open it in a floating pane (`pane=true`, see `clutch.ui`), where
-- `clutch.pane` shows the lines: wrapped to the pane, scrolling when there are more than fit.
-- Run by hand it prints them as they are.
local Pane = require("clutch.pane")
local Review = require("clutch.review")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")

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
  if type(res.checkout_checks_ms) == "number" then
    items[#items + 1] = row("checks", fmt_ms(res.checkout_checks_ms) .. " of setup spent verifying plugin checkouts")
  end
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
    if args.log_errors and args.log_errors[name] then
      items[#items + 1] = row("FAILED", one_line(args.log_errors[name]))
    elseif #commits == 0 then
      items[#items + 1] = { text = "  no commits", style = "dim" }
    end
  end
  if #names == 0 then
    items[1] = {
      text = "  No installed git plugins" .. (args.plugin and (" named " .. tostring(args.plugin)) or ""),
      style = "dim",
    }
  end
  if args.log_errors and next(args.log_errors) then
    return { items = items, mark = "fail", headline = "Could not read all git logs" }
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
  if res.deferred then
    items[1] = row("SKIPPED", one_line(res.deferred))
    view.mark, view.headline = "warn", "Clean deferred"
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

--- `text` and spaces up to `width` columns.
---@param text string
---@param width integer
---@return string
local function pad(text, width)
  return text .. string.rep(" ", math.max(0, width - Pane.width(text)))
end

--- The widest a name may make the table's name column. A longer name pushes its own row out.
local NAME_COLUMNS = 24

--- A load error in two parts: what went wrong, and the stack traceback Lua added to it (its
--- lines, without "stack traceback:"; none when there is no traceback).
---@param err any
---@return string message
---@return string[] trace
local function error_parts(err)
  local text = tostring(err)
  local at = text:find("\n%s*stack traceback:")
  if not at then
    return one_line(text), {}
  end
  local trace = {}
  for raw in text:sub(at + 1):gmatch("[^\n]+") do
    local line = one_line(raw)
    if line ~= "" and line ~= "stack traceback:" then
      trace[#trace + 1] = line
    end
  end
  return one_line(text:sub(1, at - 1)), trace
end

--- `Builds.needs_build`'s reason when the build ran and failed: then the failure says it all.
local BUILD_FAILED = "the last build failed"

--- Why a plugin's checkout is incomplete, in `Git.incomplete_reason`'s own words: they say how
--- to finish it (run it again, and when that takes `force=true`), for an update and a restore
--- alike. Unfinished submodules name no fix there, so theirs is added.
---@param p table one of `Manage.status().plugins`
---@return string
local function incomplete_reason(p)
  local reason = one_line(p.incomplete)
  if p.submodules_incomplete then
    reason = reason .. " (run Plugins: Update or Plugins: Restore)"
  end
  return reason
end

--- What being held back means for a plugin, before `cause`: it was kept from loading, or it
--- loaded and the loader reads no more of its modules (`Loader.held_back_now`). Nothing for a
--- plugin that isn't held back.
---@param p table
---@param cause string
---@return string
local function held(p, cause)
  if not p.held_back then
    return cause
  end
  return (p.loaded and "loaded, but reads no more of its modules: " or "not loaded: ") .. cause
end

--- A plugin stays held back until the config loads again, also after what held it back is gone
--- (the build ran, the checkout was finished): what to say then.
---@param p table
---@return string
local function held_over(p)
  return "what held it back is gone"
    .. (type(p.held_back_reason) == "string" and (" (" .. one_line(p.held_back_reason) .. ")") or "")
    .. ": run Plugins: Reload Rex Config"
end

local function runtime_differs(p)
  return type(p.runtime_commit) == "string" and type(p.full_commit) == "string" and p.runtime_commit ~= p.full_commit
end

--- One plugin's state as the Status table shows it: the label, how it ranks (problems first),
--- the label's color, and for a problem what is wrong.
---@param p table one of `Manage.status().plugins`
---@return string label
---@return integer rank
---@return string color
---@return string? reason
local function plugin_state(p)
  if p.error then
    -- Without the traceback: the plugin's own status has it.
    return "ERROR", 1, "red", (error_parts(p.error))
  elseif p.broken then
    return "broken", 2, "red", one_line(p.broken)
  elseif not p.installed then
    return "missing", 3, "yellow", nil
  elseif p.incomplete then
    return p.held_back and "held back" or "incomplete", 4, "yellow", held(p, incomplete_reason(p))
  elseif p.revision_hold then
    return "held back", 5, "yellow", held(p, one_line(p.revision_hold))
  elseif p.needs_build then
    local reason = "needs build: " .. one_line(p.needs_build)
    if p.build and p.build.error then
      reason = reason .. " (" .. one_line(p.build.error) .. ")"
    end
    return p.held_back and "held back" or "unbuilt", 5, "yellow", held(p, reason)
  elseif p.dependency_hold then
    return "held back", 5, "yellow", nil
  elseif runtime_differs(p) then
    local reason = "The running config verified a different commit. Check the last reload."
    return p.held_back and "held back" or "check reload", 5, "yellow", held(p, reason)
  elseif p.held_back then
    -- `held_back` is the running config's state; the checkout and the build were just read
    -- from disk and are fine. The plugin is no healthier for that until the config reloads.
    return "held back", 5, "yellow", held(p, held_over(p))
  elseif p.loaded then
    return "loaded", 6, "green", nil
  elseif p.lazy and p.cond ~= false then
    return "lazy", 7, "plain", nil
  elseif p.cond == false then
    return "cond=false", 9, "dim", nil
  end
  return "installed", 8, "plain", nil
end

--- What a plugin is checked out at: its tag, else its branch and commit.
---@param p table
---@return string?
local function version(p)
  if p.tag then
    return one_line(p.tag)
  elseif p.branch and p.commit then
    return one_line(p.branch) .. "@" .. one_line(p.commit)
  elseif p.commit then
    return one_line(p.commit)
  end
  return nil
end

--- Status: every plugin in one table (state, name, what it is checked out at, and what else
--- there is to know), problems first with what is wrong under them; then what the config
--- disables and what Clean Unused would remove.
---@param res table `Manage.status()`
---@return table view a `ClutchPaneView` without its title
local function status_table(res)
  local plugins, width = {}, 0
  for i, p in ipairs(list(res.plugins)) do
    local label, rank, color, reason = plugin_state(p)
    local name = Pane.clean(one_line(p.name))
    plugins[#plugins + 1] = { at = i, p = p, name = name, label = label, rank = rank, color = color, reason = reason }
    width = math.max(width, Pane.width(name))
  end
  local disabled, unused = {}, {}
  for _, name in ipairs(list(res.disabled)) do
    disabled[#disabled + 1] = Pane.clean(one_line(name))
  end
  for _, c in ipairs(list(res.to_clean)) do
    unused[#unused + 1] = { name = Pane.clean(one_line(c.name)), dir = one_line(c.dir) }
    width = math.max(width, Pane.width(unused[#unused].name))
  end
  width = math.min(width, NAME_COLUMNS)
  -- Wrapped lines go under the column after the name.
  local indent = 13 + width + 2
  table.sort(plugins, function(a, b)
    if a.rank ~= b.rank then
      return a.rank < b.rank
    end
    return a.at < b.at
  end)

  local items, counts, order = {}, {}, {}
  local dependency_notes, block_approvals = false, false
  for _, e in ipairs(plugins) do
    local p = e.p
    if not counts[e.label] then
      counts[e.label] = 0
      order[#order + 1] = e.label
    end
    counts[e.label] = counts[e.label] + 1
    local notes = { version(p) }
    notes[#notes + 1] = (p.virtual and "virtual") or (p.dev and "dev") or (p.local_plugin and "local") or nil
    notes[#notes + 1] = p.pin and "pinned" or nil
    notes[#notes + 1] = Review.proposal_label(p)
    notes[#notes + 1] = p.dirty and "dirty" or nil
    notes[#notes + 1] = (p.loaded and type(p.load_time_ms) == "number") and fmt_ms(p.load_time_ms) or nil
    notes[#notes + 1] = (p.me and p.managed == false) and "does not update itself" or nil
    local text = pad(e.name, width) .. "  " .. table.concat(notes, " · ")
    items[#items + 1] = { text = (row(e.label, text):gsub(" +$", "")), label = e.color, indent = indent }
    if e.reason then
      items[#items + 1] = { text = string.rep(" ", 13) .. e.reason, indent = 13 }
    end
    -- A checkout or build problem may take precedence in plugin_state.
    -- Still show every actionable dependency request in this report.
    if p.dependency_hold then
      items[#items + 1] = { text = string.rep(" ", 13) .. held(p, one_line(p.dependency_hold)), indent = 13 }
    end
    for _, message in ipairs(list(p.dependency_notes)) do
      dependency_notes = true
      items[#items + 1] = { text = string.rep(" ", 13) .. one_line(message), indent = 13 }
    end
    -- The plugin itself can be fine, or wait for something else.
    if p.block_approval then
      block_approvals = true
      items[#items + 1] = { text = string.rep(" ", 13) .. one_line(p.block_approval), indent = 13 }
    end
  end
  if #plugins > 0 and (#disabled > 0 or #unused > 0) then
    items[#items + 1] = ""
  end
  for _, name in ipairs(disabled) do
    items[#items + 1] = { text = row("disabled", name), label = "dim" }
  end
  for _, c in ipairs(unused) do
    items[#items + 1] = { text = row("unused", pad(c.name, width) .. "  " .. c.dir), label = "dim", indent = indent }
  end

  local where = {}
  if type(res.root) == "string" then
    where[#where + 1] = "plugins in " .. one_line(res.root)
  end
  if type(res.lockfile) == "string" then
    where[#where + 1] = "lockfile " .. one_line(res.lockfile)
  end
  if #where > 0 then
    items[#items + 1] = ""
    items[#items + 1] = { text = "  " .. table.concat(where, " · "), style = "dim" }
  end

  local view = { items = items }
  if #plugins == 0 then
    table.insert(items, 1, { text = "  No plugins in the config", style = "dim" })
    return view
  end
  local parts = {}
  for _, label in ipairs(order) do
    parts[#parts + 1] = label == "ERROR" and count(counts[label], "error") or (counts[label] .. " " .. label)
  end
  view.headline = count(#plugins, "plugin") .. ": " .. table.concat(parts, ", ")
  if #disabled > 0 then
    view.headline = view.headline .. " · " .. #disabled .. " disabled"
  end
  if #unused > 0 then
    view.headline = view.headline .. " · " .. #unused .. " unused"
  end
  local worst = plugins[1].rank
  view.mark = (worst <= 2 and "fail") or ((worst <= 5 or dependency_notes or block_approvals) and "warn") or "ok"
  return view
end

--- Status of one plugin: everything `Manage.status()` knows about it, a fact to a line.
---@param res table `Manage.status()`
---@param name string
---@return table view a `ClutchPaneView` without its title
local function status_plugin(res, name)
  local p
  for _, candidate in ipairs(list(res.plugins)) do
    if candidate.name == name then
      p = candidate
    end
  end
  local items = {}
  ---@param label string
  ---@param text string
  ---@param color? string
  local function fact(label, text, color)
    items[#items + 1] = { text = row(label, text), label = color or "dim" }
  end
  if not p then
    for _, other in ipairs(list(res.disabled)) do
      if other == name then
        fact("state", "disabled in the config")
        return { items = items }
      end
    end
    for _, c in ipairs(list(res.to_clean)) do
      if c.name == name then
        fact("state", "unused: no longer in the config. Plugins: Clean Unused removes it")
        fact("directory", one_line(c.dir))
        return { items = items }
      end
    end
    return { items = items, mark = "fail", headline = "No plugin named " .. one_line(name) }
  end

  local view = { items = items }
  local why = load_reason(p.load_reason)
  if not p.installed then
    fact("state", "not installed", "yellow")
    view.mark, view.headline = "warn", "Not installed"
  elseif p.loaded then
    -- Held back after it loaded: what it has read keeps working, and it reads nothing more.
    fact(
      "state",
      "loaded"
        .. (type(p.load_time_ms) == "number" and (" in " .. fmt_ms(p.load_time_ms)) or "")
        .. (why ~= "" and (" (" .. why .. ")") or "")
        .. (p.held_back and ", but held back: it reads no more of its modules" or ""),
      p.held_back and "yellow" or "green"
    )
  elseif p.held_back then
    fact("state", "not loaded: held back", "yellow")
  elseif p.cond == false then
    fact("state", "not loaded: cond is false")
  elseif p.lazy then
    fact("state", "lazy: not loaded yet")
  else
    fact("state", "installed, not loaded")
  end
  if p.error then
    local message, trace = error_parts(p.error)
    fact("ERROR", message, "red")
    for _, line in ipairs(trace) do
      items[#items + 1] = { text = string.rep(" ", 13) .. line, style = "dim", indent = 15 }
    end
    view.mark, view.headline = "fail", "Failed to load"
  end
  if p.broken then
    fact("broken", one_line(p.broken), "red")
    view.mark, view.headline = "fail", "Its directory can't be used"
  end
  -- What being held back did: kept it from loading, or stopped it reading more.
  local blocked = p.held_back and (p.loaded and "Reads no more of its modules" or "Not loaded") or nil
  if p.incomplete then
    fact("checkout", incomplete_reason(p), "yellow")
    if p.discard_incomplete or p.checkout_incomplete then
      items[#items + 1] = {
        text = string.rep(" ", 13)
          .. "force=true discards uncommitted changes to its tracked files: save what you want to keep first",
        style = "dim",
        indent = 13,
      }
    end
    if not view.mark then
      view.mark = "warn"
      view.headline = blocked and (blocked .. ": the checkout is incomplete") or "The checkout is incomplete"
    end
  end
  if p.revision then
    fact(
      "revision",
      p.revision_hold and one_line(p.revision_hold) or "approved on this installation",
      p.revision_hold and "yellow" or "green"
    )
    local proposal = Review.proposal_label(p)
    if proposal then
      fact("next", proposal, "yellow")
    end
  end
  if p.needs_build then
    if not (p.build and p.build.error and p.needs_build == BUILD_FAILED) then
      fact("build", "needs to run: " .. one_line(p.needs_build), "yellow")
    end
    if not view.mark then
      view.mark, view.headline = "warn", blocked and (blocked .. ": needs a build") or "Needs a build"
    end
  end
  if p.dependency_hold then
    fact("dependencies", one_line(p.dependency_hold), "yellow")
  elseif p.held_back and not p.incomplete and not p.needs_build and not p.revision_hold then
    fact("held back", held_over(p), "yellow")
    if not view.mark then
      view.mark, view.headline = "warn", blocked .. " until the Rex config reloads"
    end
  end
  for _, message in ipairs(list(p.dependency_notes)) do
    fact("dependencies", one_line(message), "yellow")
  end
  if (p.dependency_hold or #list(p.dependency_notes) > 0) and not view.mark then
    view.mark, view.headline = "warn", "Check plugin dependencies"
  end
  if p.build and p.build.error then
    fact("build", "last run failed: " .. one_line(p.build.error), "red")
  elseif p.build and p.build.commit and not p.needs_build then
    fact(
      "build",
      "last ran at " .. one_line(p.build.commit) .. (p.build.adopted and " (assumed: not run by clutch.rex)" or "")
    )
  end
  -- Read from disk. The last config load can have decided the same, which the next line then says.
  if p.block_approval and not (type(p.block) == "table" and p.block.reason == p.block_approval) then
    fact("block", one_line(p.block_approval), "yellow")
  end
  if p.block_approval and not view.mark then
    view.mark, view.headline = "warn", p.needs_block_approval and "Its block needs approval" or "Check its block"
  end
  -- What the last config load did with its block program. Health asks Rex whether it runs.
  if type(p.block) == "table" and p.block.declared then
    fact(
      "block",
      one_line(p.block.name)
        .. " declared ("
        .. one_line(p.block.program)
        .. "). Plugins: Health Check says whether it runs"
    )
  elseif type(p.block) == "table" then
    fact("block", "not declared: " .. one_line(p.block.reason), p.block.problem and "yellow" or nil)
  end

  if p.commit then
    fact(
      "commit",
      one_line(p.commit)
        .. (p.branch and (" on " .. one_line(p.branch)) or "")
        .. (p.tag and (", tag " .. one_line(p.tag)) or "")
        .. (p.dirty and ", with uncommitted changes" or "")
    )
  elseif p.branch then
    fact("branch", one_line(p.branch))
  end
  if runtime_differs(p) then
    fact("runtime", one_line(p.runtime_commit) .. " (different from the checkout)", "yellow")
    if not view.mark then
      view.mark, view.headline = "warn", "Check the last reload"
    end
  end
  if p.locked_commit then
    local differs = type(p.full_commit) == "string" and p.full_commit:sub(1, #p.locked_commit) ~= p.locked_commit
    fact("locked", one_line(p.locked_commit) .. (differs and " (the checkout is at another commit)" or ""))
  end
  if p.pin then
    fact("pinned", "Update leaves it where it is")
  end
  if p.virtual then
    fact("source", "virtual: it has no directory")
  elseif p.url then
    fact("source", one_line(p.url) .. (p.dev and " (dev)" or ""))
  elseif p.dev or p.local_plugin then
    fact("source", (p.dev and "dev" or "local") .. ": a directory clutch.rex doesn't manage")
  end
  if p.dir and not p.virtual then
    fact("directory", one_line(p.dir))
  end
  local needs = {}
  for _, dep in ipairs(list(p.dependencies)) do
    needs[#needs + 1] = one_line(dep)
  end
  if #needs > 0 then
    fact("requires", table.concat(needs, ", "))
  end
  if p.me then
    fact(
      "updates",
      p.managed and "itself, with Update or Update clutch.rex" or ("not itself: " .. one_line(p.skip_reason))
    )
  end
  return view
end

--- Status: every plugin, or one of them in detail.
---@param res table `Manage.status()`
---@param args table
---@return table view a `ClutchPaneView` without its title
local function status(res, args)
  if args.plugin then
    return status_plugin(res, args.plugin)
  end
  return status_table(res)
end

--- A shell hook's state: how it ranks (what needs you first), its color, and what it means for
--- your shells.
local HOOK_STATES = {
  error = { 1, "red", "its SHA-256 couldn't be computed, so whether it changed is unknown" },
  changed = { 2, "yellow", "it differs from what you approved: your shells don't load it until you approve it again" },
  pending = { 3, "yellow", "not approved yet: your shells don't load it" },
  approved = { 4, "green", "approved copy ready for the shell loader" },
  enabled = { 5, "green", "`shell` in your config turns it on: loaded as it is, without approval" },
  disabled = { 6, "dim", "`shell` in your config turns it off: never loaded" },
}

---@param state any
---@return {[1]: integer, [2]: string, [3]: string}
local function hook_state(state)
  return HOOK_STATES[state] or { 7, "plain", "" }
end

--- Where each shell reads its startup commands from.
local SHELLS = { "zsh", "bash", "fish", "powershell" }
local STARTUP_FILES =
  { zsh = "~/.zshrc", bash = "~/.bashrc", fish = "~/.config/fish/config.fish", powershell = "$PROFILE" }

--- The label of a hook in state `state`.
---@param state any
---@return string
local function hook_label(state)
  return state == "error" and "ERROR" or one_line(state)
end

--- Shell Hooks: every plugin's hooks and whether your shells load them, what each state there
--- means, and the line that makes a shell load the approved ones.
---@param res table `Manage.shell_status()`
---@return table view a `ClutchPaneView` without its title
local function shell_overview(res)
  local hooks, width = {}, 0
  for _, p in ipairs(list(res.plugins)) do
    local name = Pane.clean(one_line(p.name))
    for _, sh in ipairs(SHELLS) do
      for _, h in ipairs(list(type(p.shells) == "table" and p.shells[sh] or nil)) do
        hooks[#hooks + 1] =
          { at = #hooks + 1, name = name, shell = sh, rel = one_line(h.rel), state = h.state, error = h.error }
        width = math.max(width, Pane.width(name))
      end
    end
  end
  width = math.min(width, NAME_COLUMNS)
  local indent = 13 + width + 2
  table.sort(hooks, function(a, b)
    local ra, rb = hook_state(a.state)[1], hook_state(b.state)[1]
    if ra ~= rb then
      return ra < rb
    end
    return a.at < b.at
  end)

  local items, seen, order = {}, {}, {}
  local waiting, errors = 0, 0
  for _, h in ipairs(hooks) do
    local text = pad(h.name, width) .. "  " .. ("%-4s  %s"):format(h.shell, h.rel)
    items[#items + 1] = { text = row(hook_label(h.state), text), label = hook_state(h.state)[2], indent = indent }
    if h.error then
      items[#items + 1] = { text = string.rep(" ", 13) .. one_line(h.error), indent = 13 }
    end
    waiting = waiting + ((h.state == "pending" or h.state == "changed") and 1 or 0)
    errors = errors + (h.state == "error" and 1 or 0)
    if not seen[h.state] and HOOK_STATES[h.state] then
      seen[h.state] = true
      order[#order + 1] = h.state
    end
  end
  if #hooks == 0 then
    items[#items + 1] = { text = "  No installed plugin has shell hooks", style = "dim" }
  else
    -- What the states in the table mean.
    items[#items + 1] = ""
    for _, state in ipairs(order) do
      items[#items + 1] = { text = row(hook_label(state), HOOK_STATES[state][3]), label = "dim", style = "dim" }
    end
  end

  -- The line to copy sits on a row of its own, so that it is one row in most panes.
  local snippets = type(res.snippets) == "table" and res.snippets or {}
  local lines = {}
  for _, sh in ipairs(SHELLS) do
    if type(snippets[sh]) == "string" then
      lines[#lines + 1] = { text = "  " .. sh .. " (" .. STARTUP_FILES[sh] .. ")", style = "dim" }
      lines[#lines + 1] = { text = "    " .. one_line(snippets[sh]), indent = 4 }
    end
  end
  if #lines > 0 then
    items[#items + 1] = ""
    items[#items + 1] = { text = "  A shell loads its hooks once its startup file has this line:", style = "bold" }
    for _, line in ipairs(lines) do
      items[#items + 1] = line
    end
  end

  local view = { items = items }
  if errors > 0 then
    view.mark, view.headline = "fail", count(errors, "hook") .. " couldn't be checked"
  elseif waiting > 0 then
    view.mark = "warn"
    view.headline = count(waiting, "hook waits", "hooks wait")
      .. " for approval: choose its plugin in Plugins: Shell Hooks to read and approve it"
  elseif #hooks > 0 then
    view.mark, view.headline = "ok", count(#hooks, "hook") .. ", none waiting for approval"
  end
  return view
end

--- Shell Hooks of one plugin: each hook with its state, where it is, its SHA-256, and its text
--- with line numbers, to read before approving it.
---@param res table `Manage.shell_review(name)`
---@param name string
---@return table view a `ClutchPaneView` without its title
local function shell_review(res, name)
  local items = {}
  ---@param text string
  ---@param style? string
  local function under(text, style)
    items[#items + 1] = { text = string.rep(" ", 13) .. text, style = style, indent = 13 }
  end
  local waiting, errors, encoding = 0, 0, false
  for i, h in ipairs(list(res.hooks)) do
    if i > 1 then
      items[#items + 1] = ""
    end
    local state = hook_state(h.state)
    items[#items + 1] = {
      text = row(hook_label(h.state), ("%-4s  %s"):format(one_line(h.shell), one_line(h.rel))),
      label = state[2],
    }
    if state[3] ~= "" then
      under(state[3], "dim")
    end
    items[#items + 1] = { text = row("file", one_line(h.path)), label = "dim" }
    if h.sha256 then
      items[#items + 1] = { text = row("sha256", one_line(h.sha256)), label = "dim" }
    end
    waiting = waiting + ((h.state == "pending" or h.state == "changed") and 1 or 0)
    encoding = encoding or h.encoding_error ~= nil
    if h.error or h.unreadable then
      errors = errors + 1
      items[#items + 1] = {
        text = row("ERROR", one_line(h.error or ("could not read it: " .. tostring(h.unreadable)))),
        label = "red",
      }
    end
    if h.format then
      items[#items + 1] = { text = row("format", one_line(h.format)), label = "dim" }
    end
    if type(h.hidden) == "number" and h.hidden > 0 then
      items[#items + 1] = {
        text = row(
          "warning",
          count(h.hidden, "character that doesn't show is", "characters that don't show are")
            .. " written out here, as \\x1b or \\u{202e}"
        ),
        label = "yellow",
      }
    end
    local lines = list(h.lines)
    for n, line in ipairs(lines) do
      items[#items + 1] = { text = ("  %10d %s"):format(n, tostring(line)), label = "dim" }
    end
    if not h.unreadable and #lines == 0 then
      under("(empty)", "dim")
    end
    if type(h.more) == "number" and h.more > 0 then
      items[#items + 1] = {
        text = row("warning", count(h.more, "more line") .. " not shown: read the rest in the file"),
        label = "yellow",
      }
    end
  end

  if #list(res.hooks) == 0 then
    items[#items + 1] = { text = "  " .. one_line(name) .. " has no shell hooks, or isn't installed", style = "dim" }
  end
  -- An approval is held to what this view showed. When that couldn't be written down, say so.
  if res.unrecorded then
    items[#items + 1] = ""
    items[#items + 1] = {
      text = row(
        "ERROR",
        "what you read here couldn't be recorded ("
          .. one_line(res.unrecorded)
          .. "), so these hooks can't be approved until it can"
      ),
      label = "red",
    }
  end

  local view = { items = items }
  if encoding then
    view.mark, view.headline = "fail", "Fix the PowerShell script encoding and review again before approval"
  elseif errors > 0 then
    view.mark = "fail"
    view.headline = count(errors, "hook") .. " couldn't be read or checked: open this again, then approve"
  elseif res.unrecorded then
    view.mark, view.headline = "fail", "Couldn't record what you read: open this again, then approve"
  elseif waiting > 0 then
    view.mark = "warn"
    view.headline = count(waiting, "hook waits", "hooks wait")
      .. " for approval: Plugins: Shell Hooks > "
      .. one_line(name)
      .. " > Approve"
  elseif #list(res.hooks) > 0 then
    view.mark, view.headline = "ok", "Nothing waits for approval"
  end
  return view
end

--- Shell Hooks: every hook's state, or one plugin's hooks to read.
---@param res table
---@param args table
---@return table view a `ClutchPaneView` without its title
local function shell(res, args)
  if args.plugin then
    return shell_review(res, args.plugin)
  end
  return shell_overview(res)
end

---@param name string
---@return fun(args: table): string
local function titled(name)
  return function(args)
    return Pane.host_title("Plugins: " .. name .. (args.plugin and (" · " .. tostring(args.plugin)) or ""), args.host)
  end
end

--- The reports: what each is called, the action that makes it (`clutch.actions`), the arguments
--- that gets, what the pane says while it works, and how its answer becomes lines.
---@type table<string, {title: (fun(args: table): string), action: string, working: string, args: (fun(args: table): table), view: fun(res: table, args: table): table}>
M.REPORTS = {
  status = {
    title = titled("Status"),
    action = "clutch_status",
    working = "Reading plugin states",
    args = function()
      -- The action answers with every plugin; the view picks the one asked for.
      return {}
    end,
    view = status,
  },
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
  shell = {
    title = titled("Shell Hooks"),
    action = "clutch_shell",
    working = "Reading shell hooks",
    args = function(args)
      -- One plugin: its hooks with their text. All of them: only their states.
      return args.plugin and { action = "review", plugin = args.plugin } or {}
    end,
    view = shell,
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
M.NAMES = { "status", "health", "verify", "profile", "log", "clean", "shell" }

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

-- Rex decodes the launcher's JSON argument. Only that argument can select local paths.
local function pane_logs(repos, limit)
  if not Util.is_list(repos) then
    return nil, "Invalid checkout list for Log"
  end
  local seen = {}
  for _, repo in ipairs(repos) do
    if
      type(repo) ~= "table"
      or type(repo.name) ~= "string"
      or repo.name == ""
      or seen[repo.name]
      or not Platform.is_abs(repo.dir)
    then
      return nil, "Invalid checkout for Log"
    end
    seen[repo.name] = true
  end
  local ok, logs, errors = pcall(require("clutch.manage.git").logs, repos, limit)
  if not ok then
    return nil, tostring(logs)
  end
  return logs, nil, errors
end

--- Show a report. Returns 0, 1 when the report found something wrong or couldn't be made, or 2
--- for a report that doesn't exist.
---@param o {back_client?: string, desktop_record?: string, host?: string, report?: any, plugin?: any, limit?: any, pane?: boolean, keys?: boolean, checkouts?: any}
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
    host = o.host,
  }
  local refocus = Pane.focuser(pane, e.focus)

  local title = def.title(args)
  refocus()
  if pane then
    e.write(Pane.start(title) .. "\n" .. Pane.DIM .. def.working .. "…" .. Pane.RESET .. "\n")
  end
  local request = def.args(args)
  local res, err
  if pane and o.report == "log" and o.checkouts ~= nil and Process.find_git() then
    res, err, args.log_errors = pane_logs(o.checkouts, request.limit)
  else
    res, err = (env.invoke or default_invoke)(def.action, request)
  end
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
  if Pane.view(view, { pane = pane, keys = o.keys == true }, env, refocus) then
    Pane.navigate_back(o)
  end
  return view.mark == "fail" and 1 or 0
end

return M
