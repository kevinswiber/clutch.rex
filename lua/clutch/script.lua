-- Entry point of bin/clutch.lua: run one clutch.rex operation outside Rex's time limits.
--
--   rex do <clutch.rex>/bin/clutch.lua cmd=sync [plugin=NAME] [json=true] [reload=false] [config=PATH]
--
-- The script runs where `rex do` runs, as a client of the Rex server. It loads the plugin spec
-- by running the user's Rex config file itself: `require("clutch").setup()` notices the script
-- (`Clutch._script`), parses the spec and options exactly as the config load does, then stops
-- the config with a sentinel error before any plugin loads. That way specs written inline, in
-- imported files, or with functions (build, cond, opts) all behave as they do in Rex, and
-- options such as `root` and `lockfile` come from the same setup() call.
local Clutch = require("clutch")
local Config = require("clutch.core.config")
local Git = require("clutch.manage.git")
local Job = require("clutch.manage.job")
local Loader = require("clutch.core.loader")
local Manage = require("clutch.manage")
local Oplock = require("clutch.manage.oplock")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Progress = require("clutch.manage.progress")
local Report = require("clutch.report")
local Source = require("clutch.core.source")
local Util = require("clutch.core.util")
local Watch = require("clutch.watch")

---@class ClutchScript
local M = {}

M.USAGE = table.concat({
  "usage: rex do <clutch.rex>/bin/clutch.lua cmd=COMMAND [plugin=NAME[,NAME...]] [options]",
  "",
  "commands: sync, install, update, self-update, clean, restore, build, check, status, verify, health",
  "  self-update     update clutch.rex itself (also part of update and sync)",
  "  revision        one plugin: action=review target=current|install|update|restore",
  "                  action=approve|skip token=TOKEN from the review, or action=revoke",
  "  watch           follow a background run's output until it ends (job=ID, default: the latest)",
  "  report          show what the running Rex server reports: report=status (plugin=NAME: one",
  "                  plugin in detail), health, verify, profile, log (limit=N commits of each",
  "                  plugin), clean (what clean would remove), or shell (every shell hook's",
  "                  state; plugin=NAME: that plugin's hooks, to read before approving them)",
  "options:",
  "  plugin=NAME     only these plugins (comma-separated)",
  [[                  for numeric, boolean or null names use --args '{"cmd":"update","plugin":"null"}']],
  "  preview=true    check: compare commits for one installed, unpinned plugin",
  "  show_build=true preview or revision review: show command arguments in foreground text only",
  "  force=true      update/restore/sync: discard local changes in plugin checkouts",
  "                  build: rebuild every plugin, not only those that need it",
  "  dry_run=true    clean: list what would be removed",
  "  json=true       print the result as JSON",
  "  reload=false    don't run `rex config reload` after a change",
  "  config=PATH     the Rex config file to read plugin specs from",
  "                  (default: $REX_CONFIG, else $XDG_CONFIG_HOME/rex/init.lua;",
  "                  on Windows %AppData%\\rex\\init.lua unless XDG_CONFIG_HOME is set)",
  "  job=ID          set by background runs: the id their status is recorded under",
  "                  watch: the run to follow",
  "  job_state=PATH  set by background runs: the state directory their id was reserved in",
  "  local_server=true set by background runs on Windows: their Rex server is on this machine",
  "  pane=true       watch, report: set by the floating pane the Plugins actions open",
  "  keys=true       watch, report: read single keys on a terminal set up to deliver them",
}, "\n")

-- Commands that install missing plugins.
local INSTALLS = { install = true, sync = true, restore = true }

-- Commands that don't record their result in the job status file.
local READ_ONLY = { status = true, verify = true, health = true }

local SENTINEL = "\0clutch.rex: spec captured\0"

--- The Rex config file the script reads specs from: `config=`, else `REX_CONFIG`, else
--- `init.lua` in the config directory `setup()` uses by default (`Config.stdpaths`), which on
--- Windows is `%AppData%\rex` and not an XDG one.
---@param args table
---@return string
function M.config_path(args)
  if type(args.config) == "string" and args.config ~= "" then
    return Util.norm(args.config)
  end
  local env = os.getenv("REX_CONFIG")
  if env and env ~= "" then
    return Util.norm(env)
  end
  return Util.join(Config.stdpaths().config, "init.lua")
end

--- A timer that never fires, with the methods of the ones Rex gives.
---@return RexTimer
local function idle_timer()
  local active = true
  return {
    cancel = function()
      active = false
    end,
    active = function()
      return active
    end,
  }
end

-- Functions that would keep a script running (event handlers, timers) or that only make
-- sense in Rex's own config load, and what stands in for each while the config file runs. A
-- config may use the timer it gets: a config load has `rex.after` since Rex 1.1.0-preview.2, and
-- one that asks first (`if rex.every then`) finds both timers here, on any Rex. `rex.on` returns
-- nothing in a config load either.
local STUBS = { on = function() end, every = idle_timer, after = idle_timer }

--- Run the user's config far enough to capture clutch.rex's spec and options.
---@param path string
---@return boolean ok
---@return string? err
function M.load_config(path)
  local chunk, lerr = loadfile(path)
  if not chunk then
    return false, "Could not read Rex config " .. path .. ": " .. tostring(lerr)
  end
  -- Rex puts the config directory first on package.path.
  local dir = Util.dirname(path)
  local saved_path = package.path
  package.path = dir .. "/?.lua;" .. dir .. "/?/init.lua;" .. package.path

  local saved = {}
  if type(rex) == "table" then
    for name, stub in pairs(STUBS) do
      saved[name] = rex[name]
      if rex[name] ~= nil then
        -- Stubbed while the config chunk runs, and put back below.
        ---@diagnostic disable-next-line: assign-type-mismatch
        rex[name] = stub -- luacheck: ignore 122
      end
    end
  end

  Clutch._script = { config = path, sentinel = SENTINEL, captured = false }
  local ok, err = pcall(chunk)
  local captured = Clutch._script.captured
  Clutch._script = nil

  if type(rex) == "table" then
    for name in pairs(STUBS) do
      rex[name] = saved[name] -- luacheck: ignore 122
    end
  end
  package.path = saved_path

  if captured then
    return true, nil
  end
  if not ok and err ~= SENTINEL then
    return false, "Rex config " .. path .. " failed: " .. tostring(err)
  end
  return false, "Rex config " .. path .. ' never called require("clutch").setup()'
end

---@param s any
---@return string[]?
local function plugin_list(s)
  if s == nil or s == "" then
    return nil
  end
  local out = {}
  for name in tostring(s):gmatch("[^,%s]+") do
    out[#out + 1] = name
  end
  return out
end

---@param args table
---@return table result
local function run(cmd, args)
  local plugins = plugin_list(args.plugin)
  local force = args.force == true
  if cmd == "sync" then
    return Manage.sync({ plugins = plugins, force = force })
  elseif cmd == "install" then
    return Manage.install({ plugins = plugins })
  elseif cmd == "update" then
    return Manage.update({ plugins = plugins, force = force })
  elseif cmd == "self-update" then
    return Manage.update({ plugins = { "clutch.rex" } })
  elseif cmd == "clean" then
    return Manage.clean({ dry_run = args.dry_run == true })
  elseif cmd == "restore" then
    return Manage.restore({ plugins = plugins, force = force })
  elseif cmd == "build" then
    return Manage.build({ plugins = plugins, force = force })
  elseif cmd == "revision" then
    return Manage.revision({
      plugin = args.plugin,
      action = args.action,
      target = args.target,
      token = args.token,
      grant = args.grant,
      site = args.site,
      job = Job.valid_id(args.job) and args.job or nil,
    })
  elseif cmd == "check" then
    if args.preview == true then
      return Manage.check({ plugins = args.plugin, preview = true })
    end
    return Manage.check({ plugins = plugins })
  elseif cmd == "status" then
    return Manage.status()
  elseif cmd == "verify" then
    return Manage.verify({ plugins = plugins })
  elseif cmd == "health" then
    return Manage.health()
  end
  error("unknown command " .. tostring(cmd), 0)
end

---@param list any
---@return integer
local function n(list)
  return type(list) == "table" and #list or 0
end

--- Whether `res` changed the plugin root (so the config should be reloaded).
---@param cmd string
---@param res table
---@return boolean
function M.changed(cmd, res)
  if cmd == "sync" then
    return M.changed("install", res.install or {})
      or M.changed("clean", res.clean or {})
      or M.changed("update", res.update or {})
      or M.changed("build", res.build or {})
  elseif cmd == "install" then
    return n(res.installed) > 0 or n(res.built) > 0
  elseif cmd == "update" or cmd == "self-update" then
    return n(res.updated) > 0 or n(res.built) > 0
  elseif cmd == "clean" then
    return not res.dry_run and n(res.removed) > 0
  elseif cmd == "restore" then
    return n(res.restored) > 0 or n(res.installed) > 0 or n(res.built) > 0
  elseif cmd == "revision" then
    return (res.saved == true and res.action ~= "skip") or n(res.built) > 0
  elseif cmd == "build" then
    return n(res.built) > 0
  end
  return false
end

--- Whether `res` reports a failure.
---@param cmd string
---@param res table
---@return boolean
function M.failed(cmd, res)
  if res.busy then
    return true
  end
  if cmd == "sync" then
    return M.failed("install", res.install or {})
      or M.failed("clean", res.clean or {})
      or M.failed("update", res.update or {})
      or M.failed("build", res.build or {})
  elseif cmd == "verify" or cmd == "health" then
    return res.ok == false
  elseif cmd == "status" then
    for _, p in ipairs(res.plugins or {}) do
      if p.error then
        return true
      end
    end
    return false
  end
  -- The lockfile or the shell loaders not being written is a failure of the operation, even
  -- when every checkout changed as asked (`changed` still decides the reload).
  return n(res.failed) > 0 or res.lock_error ~= nil or res.shell_error ~= nil
end

---@param lines string[]
---@param label string
---@param text string
local function add(lines, label, text)
  lines[#lines + 1] = ("  %-10s %s"):format(label, text)
end

---@param lines string[]
---@param label string
---@param names string[]?
local function add_names(lines, label, names)
  if n(names) > 0 then
    ---@cast names -?
    add(lines, label, table.concat(names, ", "))
  end
end

---@param lines string[]
---@param res table
local function add_failed(lines, res)
  for _, f in ipairs(res.failed or {}) do
    add(lines, "FAILED", tostring(f.name) .. ": " .. Util.trim(tostring(f.error)):gsub("\n", " "))
  end
end

---@param lines string[]
---@param res table
local function add_self_skipped(lines, res)
  if res.self_skipped then
    add(lines, "skipped", "clutch.rex: " .. tostring(res.self_skipped))
  end
end

---@param lines string[]
---@param res table
local function add_lock(lines, res)
  if res.lock_error then
    add(lines, "FAILED", "lockfile not updated: " .. tostring(res.lock_error))
  end
end

---@param lines string[]
---@param res table
local function add_shell(lines, res)
  local names = {}
  for _, item in ipairs(res.shell_changed or {}) do
    names[#names + 1] = item.name .. " (changed)"
  end
  for _, item in ipairs(res.shell_pending or {}) do
    names[#names + 1] = item.name
  end
  if #names > 0 then
    add(lines, "shell", "hooks need approval: " .. table.concat(names, ", ") .. " (Plugins: Shell Hooks)")
  end
  if res.shell_error then
    add(lines, "FAILED", "shell loaders not updated: " .. tostring(res.shell_error))
  end
end

local formatters = {}

function formatters.install(lines, res)
  for _, item in ipairs(res.installed or {}) do
    add(
      lines,
      "installed",
      item.name .. " " .. tostring(item.tag or item.branch or "") .. " @" .. tostring(item.commit)
    )
  end
  add_names(lines, "built", res.built)
  add_failed(lines, res)
  add_lock(lines, res)
  add_shell(lines, res)
end

--- " (discarded local changes, build failed)" for an updated or restored item.
---@param item table
---@return string
local function notes(item)
  local list = {}
  if item.discarded then
    list[#list + 1] = "discarded local changes"
  end
  if item.checkout_incomplete then
    if item.checkout_retry == "plain" then
      list[#list + 1] = "checkout stopped partway. Retry Update or Restore"
    elseif item.checkout_retry == "force" then
      list[#list + 1] =
        "checkout stopped partway. Save local edits, move any files Git reports in the way, then retry with force=true"
    else
      list[#list + 1] =
        "checkout stopped partway. A plain retry requires tracked files and index at the target. Otherwise save local edits and retry with force=true"
    end
  elseif item.discard_incomplete then
    list[#list + 1] = "files partly changed, held back until a run with force=true finishes"
  end
  if item.submodules then
    list[#list + 1] = "submodules set up"
  end
  if item.submodules_failed then
    list[#list + 1] = "submodules failed"
  end
  if item.build_failed then
    list[#list + 1] = "build failed"
  end
  return #list > 0 and (" (" .. table.concat(list, ", ") .. ")") or ""
end

function formatters.update(lines, res)
  for _, item in ipairs(res.updated or {}) do
    add(
      lines,
      "updated",
      ("%s %s -> %s %s%s"):format(item.name, tostring(item.from), tostring(item.to), item.subject or "", notes(item))
    )
  end
  add_names(lines, "built", res.built)
  add_names(lines, "pinned", res.pinned)
  if n(res.up_to_date) > 0 then
    add(lines, "current", tostring(#res.up_to_date) .. " up to date")
  end
  add_self_skipped(lines, res)
  add_failed(lines, res)
  add_lock(lines, res)
  add_shell(lines, res)
end

formatters["self-update"] = formatters.update

function formatters.clean(lines, res)
  if res.deferred then
    add(lines, "skipped", "Clean: " .. res.deferred)
  end
  add_names(lines, res.dry_run and "would rm" or "removed", res.removed)
  add_failed(lines, res)
  add_lock(lines, res)
  add_shell(lines, res)
end

function formatters.sync(lines, res)
  formatters.install(lines, res.install or {})
  formatters.clean(lines, res.clean or {})
  formatters.update(lines, res.update or {})
  local bld = res.build or {}
  add_names(lines, "built", bld.built)
  add_failed(lines, bld)
end

function formatters.restore(lines, res)
  for _, item in ipairs(res.installed or {}) do
    add(
      lines,
      "installed",
      item.name .. " " .. tostring(item.tag or item.branch or "") .. " @" .. tostring(item.commit)
    )
  end
  for _, item in ipairs(res.restored or {}) do
    add(lines, "restored", ("%s %s -> %s%s"):format(item.name, tostring(item.from), tostring(item.to), notes(item)))
  end
  if n(res.unchanged) > 0 then
    add(lines, "unchanged", tostring(#res.unchanged) .. " already at the locked commit")
  end
  add_self_skipped(lines, res)
  add_names(lines, "built", res.built)
  add_failed(lines, res)
  add_shell(lines, res)
end

function formatters.build(lines, res)
  add_names(lines, "built", res.built)
  if n(res.up_to_date) > 0 then
    add(
      lines,
      "current",
      tostring(#res.up_to_date) .. " already built for their commit · " .. table.concat(res.up_to_date, ", ")
    )
  end
  for _, name in ipairs(res.skipped or {}) do
    if res.skip_reasons and res.skip_reasons[name] then
      add(lines, "skipped", name .. " · " .. res.skip_reasons[name])
    end
  end
  add_failed(lines, res)
end

local STATUSES = { A = "added", D = "deleted", M = "modified", T = "type" }

-- Keep the machine-readable build kinds and the approval digest unchanged.
function M.build_label(kind)
  return (kind:gsub("argv", "Command with arguments"))
end

local operations = { install = "Install", update = "Update", restore = "Restore" }

-- What a review says about the program that Rex runs from the revision (`Preview.review`).
-- `SYMLINK` follows it when the program is one.
local PROGRAMS = {
  added = "New in this revision",
  changed = "Changed in this revision",
  unchanged = "The same in both commits. It can use other files",
  present = "Part of this revision",
  removed = "Removed in this revision. A build, a submodule, or a symbolic link has to supply it",
  absent = "This commit has no file of that name. A build, a submodule, or a symbolic link has to supply it",
  case = "A commit has this path in another letter case, so Clutch can't tell which file runs. "
    .. "Check it in the source repository",
}
local SYMLINK = ". It's a symbolic link, and Clutch doesn't check what it leads to"

-- The block that the spec asks for, also when the revision changes nothing. An approval covers its
-- program and its arguments.
local function show_block(lines, block)
  if not block then
    return
  elseif not block.program then
    add(lines, "block", "No program runs. The block in your Rex config isn't valid. " .. tostring(block.reason))
    return
  end
  add(
    lines,
    "block",
    ("Your Rex config names %s for Rex to run%s, as the block %s"):format(
      block.program,
      block.arguments and " with arguments" or "",
      block.name
    )
  )
  if block.arguments then
    add(lines, "arguments", "Hidden. Check them in your Rex config")
  end
  local change = PROGRAMS[block.change] or "Could not compare it. Check it in the source repository"
  add(lines, "program", change .. (block.link and SYMLINK or ""))
end

local function show_preview(lines, p)
  add(lines, "preview", p.name .. " on " .. p.host)
  if p.up_to_date then
    local status = "Up to date · Already approved"
    if p.build_status == "succeeded" then
      status = status .. " · Build succeeded"
    end
    add(lines, "status", status)
    if p.build_status == "required" then
      add(lines, "build", "Build required. Run Plugins: Build.")
    elseif p.build_status == "unknown" then
      add(lines, "build", "Build status unavailable. Check Plugins: Status.")
    end
    add(lines, "source", p.source)
    add(lines, "current", p.current)
    add(lines, "scope", "Committed revision only. Local edits excluded.")
    show_block(lines, p.block)
    return
  end
  if p.approved_for then
    add(lines, "status", "Already approved. Skip leaves earlier approvals in effect.")
    add(lines, "next", "Run " .. operations[p.approved_for] .. " separately. It checks the target again.")
  end
  add(lines, "source", p.source)
  add(lines, "current", p.current or "not installed")
  add(lines, "proposed", p.target)
  add(lines, "build type", M.build_label(p.build))
  if p.build_id then
    add(lines, "build hash", p.build_id)
    add(lines, "submodules", p.submodules and "enabled" or "disabled")
    add(
      lines,
      "scope",
      p.from_empty and "Compared to an empty tree. Local edits excluded."
        or "Committed changes only. Local edits excluded."
    )
  else
    add(lines, "scope", "Committed changes only. Excludes local edits. Update may resolve a newer commit.")
  end
  show_block(lines, p.block)
  if p.current == p.target and not p.from_empty then
    add(lines, "current", "Already at the proposed commit")
    return
  end
  add(lines, "files", "Selected text only. A build can use other files.")
  for _, change in ipairs(p.changes) do
    local mode = change.old_mode ~= change.new_mode and (" (" .. change.old_mode .. " -> " .. change.new_mode .. ")")
      or ""
    add(lines, STATUSES[change.status], change.path .. mode .. (change.note and " · " .. change.note or ""))
    if change.diff then
      add(lines, "from line", tostring(change.diff.first))
      for _, line in ipairs(change.diff.lines) do
        add(lines, "", line)
      end
    end
  end
  if p.truncated then
    add(lines, "incomplete", "Change list truncated. More paths may have changed.")
  elseif #p.changes == 0 then
    add(lines, "files", "No committed file changes")
  end
end

-- Render the exact preview carried by a completed review. The decision
-- pane never needs to extract values from the text of a summary.
function M.review_lines(preview)
  local lines = {}
  show_preview(lines, preview)
  local items = {}
  for i, line in ipairs(lines) do
    items[i] = { text = line, literal = true, indent = 13 } -- the text column in add()
  end
  return items
end

function formatters.revision(lines, res)
  if res.action == "build" then
    return formatters.build(lines, res)
  end
  if res.preview then
    show_preview(lines, res.preview)
    if res.token then
      add(lines, "review", res.target .. " on " .. res.host .. ". No permission granted.")
      add(lines, "token", res.token)
      add(lines, "next", "Use Approve or Skip with this token on the same host. Approval does not run the operation.")
    end
  elseif res.saved then
    local actions = { approve = "approved", skip = "skipped", revoke = "revoked" }
    add(lines, actions[res.action], res.name .. " on " .. res.host .. (res.commit and (" " .. res.commit) or ""))
    if res.action == "approve" then
      if res.target == "current" then
        if res.needs_build then
          add(lines, "build", "Run Plugins: Build for " .. res.name)
        else
          add(lines, "status", "No build needed")
        end
      else
        local operation = operations[res.target]
        add(lines, "next", "Run " .. operation .. " separately. It resolves the target again and requires approval.")
      end
    end
  end
  if res.shell_error then
    add(lines, "FAILED", "Decision saved, but the shell loaders could not be regenerated: " .. res.shell_error)
  end
  add_failed(lines, res)
end

function formatters.check(lines, res)
  if res.preview then
    show_preview(lines, res.preview)
    for _, item in ipairs(res.needs_build) do
      add(lines, "build", item.reason)
    end
    add_failed(lines, res)
    return
  end
  for _, item in ipairs(res.updates or {}) do
    add(
      lines,
      "outdated",
      ("%s %s -> %s (%s, %s behind)"):format(
        item.name,
        tostring(item.current),
        tostring(item.target),
        tostring(item.ref),
        tostring(item.behind)
      )
    )
  end
  if n(res.up_to_date) > 0 then
    add(lines, "current", tostring(#res.up_to_date) .. " up to date")
  end
  add_names(lines, "pinned", res.pinned)
  add_self_skipped(lines, res)
  for _, item in ipairs(res.needs_build or {}) do
    add(
      lines,
      "build",
      item.name .. ": needs build, " .. item.reason .. (item.error and (" (" .. item.error .. ")") or "")
    )
  end
  add_failed(lines, res)
end

function formatters.status(lines, res)
  if res.runtime_observed == false then
    add(
      lines,
      "scope",
      "Checkout and spec only. Check activation on the intended server with rex do clutch_status --json."
    )
  end
  for _, p in ipairs(res.plugins or {}) do
    local state = p.error and ("ERROR " .. p.error)
      or (not p.installed and "not installed")
      or (p.virtual and "virtual")
      or (p.lazy and "lazy" or "installed")
    if p.discard_incomplete then
      state = state
        .. (p.held_back and ", not loaded" or "")
        .. ", forced update unfinished (run it again with force=true)"
    elseif p.submodules_incomplete then
      state = state
        .. (p.held_back and ", not loaded" or "")
        .. ", submodules not set up (run cmd=update or cmd=restore)"
    elseif p.checkout_incomplete then
      state = state
        .. (p.held_back and ", not loaded" or "")
        .. ", checkout stopped partway (run cmd=update or cmd=restore)"
    elseif p.incomplete then
      state = state .. (p.held_back and ", not loaded" or "") .. ", " .. p.incomplete
    elseif p.needs_build then
      state = state .. (p.held_back and ", not loaded" or "") .. ", needs build: " .. p.needs_build
    end
    if p.revision then
      state = state .. ", " .. (p.revision_hold or "revision approved")
      if p.block_approval then
        state = state .. ", block not approved: " .. p.block_approval
      end
    end
    if p.approved_proposal then
      local a = p.approved_proposal
      state = state .. ", last approved " .. a.commit .. " for " .. operations[a.target] .. " (checks again)"
    end
    if p.dependency_hold then
      state = state .. ", held back. " .. p.dependency_hold
    end
    if p.build and p.build.error then
      state = state .. " (last build failed: " .. p.build.error:gsub("\n", " ") .. ")"
    end
    local note = ""
    if p.me then
      note = p.managed and " (updates itself)" or (" (does not update itself: " .. tostring(p.skip_reason) .. ")")
    end
    add(lines, p.name, state .. (p.commit and (" @" .. p.commit) or "") .. note)
    for _, message in ipairs(p.dependency_notes or {}) do
      add(lines, "dependency", message)
    end
  end
  add_names(lines, "disabled", res.disabled)
  for _, c in ipairs(res.to_clean or {}) do
    add(lines, "unused", c.name .. " (" .. c.dir .. ")")
  end
end

function formatters.verify(lines, res)
  for _, item in ipairs(res.verified or {}) do
    add(lines, "ok", item.name .. " @" .. tostring(item.short_commit))
  end
  for _, item in ipairs(res.issues or {}) do
    add(lines, "ISSUE", item.name .. ": " .. table.concat(item.problems or {}, "; "))
  end
  for _, item in ipairs(res.skipped or {}) do
    add(lines, "skipped", item.name .. ": " .. tostring(item.reason))
  end
end

function formatters.health(lines, res)
  for _, c in ipairs(res.checks or {}) do
    add(lines, c.level:upper(), c.label .. ": " .. tostring(c.detail))
  end
end

--- Human-readable summary of `res`.
---@param cmd string
---@param res table
---@return string
function M.format(cmd, res)
  local lines = {}
  if res.busy then
    add(lines, "BUSY", res.busy)
  else
    formatters[cmd](lines, res)
  end
  -- Noted changes no summary list shows (see `clutch.manage` `note_change`). An attempted step
  -- or a state difference gets a line only for a plugin no other change line names.
  local seen, built, named = {}, {}, {}
  for _, c in ipairs(type(res.changes) == "table" and res.changes or {}) do
    if c.list == "built" then
      built[c.name] = true
    end
    if c.list ~= "attempted" and c.list ~= "state" then
      named[c.name] = true
    end
  end
  for _, c in ipairs(type(res.changes) == "table" and res.changes or {}) do
    local key = tostring(c.list) .. "\0" .. tostring(c.name)
    if not seen[key] then
      seen[key] = true
      if c.list == "approval" and not res.saved then
        add(lines, "changed", tostring(c.name) .. " (revision decision saved)")
      elseif c.list == "held_back" and not built[c.name] then
        add(lines, "held back", tostring(c.name) .. " (its build hasn't finished; run Plugins: Build)")
      elseif c.list == "marked" then
        add(lines, "held back", tostring(c.name) .. " (its submodule mark couldn't be removed; run Plugins: Update)")
      elseif c.list == "pinned" then
        add(lines, "pinned", tostring(c.name) .. " (lockfile entry changed; strict_lockfile reads it)")
      elseif c.list == "attempted" and not named[c.name] then
        named[c.name] = true
        add(lines, "touched", ("%s (files may have changed in the %s)"):format(tostring(c.name), tostring(c.what)))
      elseif c.list == "state" and c.what and not named[c.name] then
        named[c.name] = true
        add(lines, "changed", ("%s (%s)"):format(tostring(c.name), tostring(c.what)))
      end
    end
  end
  if #lines == 0 then
    lines[1] = "  nothing to do"
  end
  return table.concat(lines, "\n")
end

---@param d table a `server.config_reload` diagnostic
---@return string
local function diagnostic_text(d)
  local msg = Util.trim(tostring(d.message or "?")):gsub("\n", " ")
  return (type(d.source) == "string" and d.source ~= "") and (d.source .. ": " .. msg) or msg
end

--- What a `server.config_reload` response says about the reload. The server answers even when
--- the config failed to load (it keeps the last config that worked) and reports the failure in
--- `diagnostics`: a diagnostic with severity `error` means part of the config was skipped, so
--- the reload failed. Any other severity is a warning.
---@param res any
---@return {reloaded: boolean, error?: string, warnings?: string[], generation?: integer}
function M.reload_outcome(res)
  -- The server always answers with `generation` and `diagnostics`. Anything else doesn't say
  -- whether the config loaded, so it can't count as a successful reload.
  if type(res) ~= "table" or type(res.generation) ~= "number" then
    return { reloaded = false, error = "the server's reply to the reload didn't say whether the config loaded" }
  end
  local errors, warnings = {}, {}
  for _, d in ipairs(type(res.diagnostics) == "table" and res.diagnostics or {}) do
    if type(d) == "table" then
      if d.severity == "error" then
        errors[#errors + 1] = diagnostic_text(d)
      else
        warnings[#warnings + 1] = diagnostic_text(d)
      end
    end
  end
  return {
    reloaded = #errors == 0,
    error = #errors > 0 and table.concat(errors, "; ") or nil,
    warnings = #warnings > 0 and warnings or nil,
    generation = type(res.generation) == "number" and res.generation or nil,
  }
end

--- Ask the Rex server this script talks to for a config reload.
---@return {reloaded: boolean, error?: string, warnings?: string[], generation?: integer}
function M.reload()
  if type(rex) ~= "table" or type(rex.call) ~= "function" then
    return { reloaded = false, error = "not running under `rex do`" }
  end
  -- Each config load leaves a small file for Rex to read, named after what it did for plugins
  -- (`Source.publish`). The load that follows writes the one it needs; the rest go here, where
  -- starting a command to list them costs nothing.
  Source.prune(Loader.did_dir())
  local ok, res, err = pcall(rex.call, "server.config_reload", {})
  if not ok then
    return { reloaded = false, error = tostring(res) }
  end
  if res == nil and err ~= nil then
    return { reloaded = false, error = tostring(err) }
  end
  return M.reload_outcome(res)
end

local main

--- Put the raised change `c` into the summary list of `res` that shows it (see `raised_result`).
local function add_raised(res, cmd, steps, c)
  local name = c.name
  for pname, plugin in pairs(Config.plugins) do
    if not name and plugin.dir == c.dir then
      name = pname
    end
  end
  name = name or Util.basename(c.dir)
  local list = c.list or (cmd == "restore" and "restored" or "updated")
  local entry
  if list == "removed" or list == "built" then
    entry = name
  elseif list == "installed" then
    entry = { name = name, commit = "?" }
  else
    local forced = c.partial and Git.discard_pending(c.dir)
    entry = {
      name = name,
      from = "?",
      to = "?",
      discard_incomplete = forced and true or nil,
      checkout_incomplete = c.partial and not forced or nil,
    }
  end
  local into = res
  if cmd == "sync" then
    into = res[steps[list] or "update"]
    if not steps[list] then
      list = "updated"
    end
  end
  into[list] = into[list] or {}
  into[list][#into[list] + 1] = entry
end

--- Kinds of change that no summary list holds: `M.format` shows them on their own lines.
local NOTE_ONLY = { approval = true, held_back = true, marked = true, pinned = true, attempted = true, state = true }

--- The result of an operation that raised `err` after it changed checkouts (see
--- `Git.partial_error`): a summary for `cmd` that fails, and reports those changes, so the run
--- records them and reloads (which holds a half-changed plugin back).
---@param cmd string
---@param err any
---@return table
local function raised_result(cmd, err)
  local failed = { { name = "clutch.rex", error = tostring(err) } }
  local changes = require("clutch.manage.git").partially_changed(err) or {}
  -- For Sync, each list goes in the step that makes it.
  local steps = { installed = "install", removed = "clean", built = "build" }
  local res = cmd == "sync" and { install = { failed = failed }, clean = {}, update = {}, build = {} }
    or { failed = failed }
  -- Every noted change, also those no summary list holds ("held_back", "marked", "pinned"):
  -- `M.format` shows those, and `main` reloads for any of them.
  res.changes = changes
  for _, c in ipairs(changes) do
    if not NOTE_ONLY[c.list] then
      add_raised(res, cmd, steps, c)
    end
  end
  return res
end

--- `cmd=watch`: follow a background run (see `clutch.watch`). A run the pane was opened for
--- names its state directory; otherwise the config says where runs are recorded.
---@param args table
---@param opts table
---@return integer
local function watch(args, opts)
  local out = opts.print or print
  if args.job ~= nil and not Job.valid_id(args.job) then
    out("clutch.rex: not a run id: " .. tostring(args.job))
    return 2
  end
  if type(args.job_state) == "string" and args.job_state ~= "" then
    Job.pin(Util.norm(args.job_state))
  else
    local ok, err = M.load_config(M.config_path(args))
    if not ok then
      out("clutch.rex: " .. tostring(err))
      return 1
    end
  end
  return Watch.main({
    id = args.job,
    back_client = args.back_client,
    desktop_record = args.desktop_record,
    pane = args.pane == true,
    host = args.host,
    keys = args.keys == true,
    -- Only a command's name is taken from the command line: the viewer prints its title.
    blocked = Job.COMMANDS[args.blocked] and args.blocked or nil,
  }, opts.watch)
end

--- `cmd=report`: show one of the server's read-only reports (see `clutch.report`).
---@param args table
---@param opts table
---@return integer
local function report(args, opts)
  return Report.main({
    back_client = args.back_client,
    desktop_record = args.desktop_record,
    report = args.report,
    checkouts = args.checkouts,
    plugin = args.plugin,
    limit = args.limit,
    pane = args.pane == true,
    host = args.host,
    keys = args.keys == true,
  }, opts.report)
end

---@class ClutchScriptOpts
---@field print? fun(s: string) where output goes (default: `print`)
---@field reload? fun(): table reloads the Rex config (default: `M.reload`)
---@field watch? ClutchWatchEnv what `cmd=watch` runs with (see `clutch.watch`)
---@field review? table the decision pane's viewer environment
---@field report? ClutchReportEnv what `cmd=report` runs with (see `clutch.report`)

--- Run the script. Returns the process exit status.
---@param args table rex.args
---@param opts? ClutchScriptOpts
---@return integer
function M.main(args, opts)
  local ok, code = pcall(main, args or {}, opts or {})
  Job.pin(nil)
  Progress.set(nil)
  if not ok then
    error(code, 0)
  end
  return code
end

---@param args table
---@param opts table
---@return integer
main = function(args, opts)
  local out = opts.print or print
  -- `rex do` has a console: the terminal's, the pane's, or a background run's hidden one.
  Process.has_console = true
  local cmd = args.cmd
  if
    cmd ~= "revision"
    and (
      args.action ~= nil
      or args.token ~= nil
      or args.target ~= nil
      or args.grant ~= nil
      or (cmd ~= "review" and args.site ~= nil)
    )
  then
    out("clutch.rex: revision decisions require cmd=revision plugin=NAME")
    return 2
  end
  local reviewing = cmd == "revision" and args.action == "review" and not args.preview
  if (args.preview or args.show_build) and not reviewing and (cmd ~= "check" or args.preview ~= true) then
    out("clutch.rex: preview requires cmd=check plugin=NAME preview=true")
    return 2
  end
  -- Across hosts the app can restore focus to the underlying pane after
  -- the server has focused the layer. Repeating that focus is a no-op.
  -- Start the layer unfocused and let the viewer make the first transition
  -- once the picker has closed. Only the viewer waits, never the action.
  if (cmd == "report" or cmd == "watch" or cmd == "review") and args.pane == true then
    if not Platform.windows and os.getenv("CLUTCH_PANE_KEYS") == "1" then
      args.keys = true
    end
    if args.defer_focus == true then
      rex.sleep(0.3)
    end
  end
  if cmd == "desktop" then
    local request = assert(Util.json_decode(io.read("*a")))
    local destination = require("clutch.desktop").launch(request)
    out(assert(Util.json_encode(destination)))
    return 0
  elseif cmd == "home" then
    return require("clutch.desktop").home()
  elseif cmd == "watch" then
    return watch(args, opts)
  elseif cmd == "review" then
    if args.pane ~= true or not Job.valid_id(args.job) or type(args.job_state) ~= "string" or args.job_state == "" then
      out("clutch.rex: open a plugin review from the Command Palette")
      return 2
    end
    Job.pin(Util.norm(args.job_state))
    return require("clutch.review").main(args, opts.review)
  elseif cmd == "report" then
    return report(args, opts)
  end
  if type(cmd) ~= "string" or not Job.COMMANDS[cmd] then
    out(M.USAGE)
    return 2
  end
  -- A script called directly can receive a number in place of a name.
  -- Stringifying it can select a different plugin (e.g. 1e3 becomes 1000).
  if args.plugin ~= nil and (type(args.plugin) ~= "string" or not args.plugin:find("[^,%s]")) then
    out("clutch.rex: expected a plugin name. Use --args with a JSON string for the name.")
    return 2
  end

  local started = os.time()
  local log = os.getenv("CLUTCH_JOB_LOG")
  -- This run's status lives in its own file (Job.run_path), which no other run writes. A run
  -- started by Job.start was given its id, reserved in the launcher's state directory, and
  -- already published as the latest there; it keeps recording in that directory, whatever its
  -- own config load says. A run started by hand reserves its id once the config has said where
  -- the state directory is, and publishes itself.
  local announced = Job.valid_id(args.job)
  local id = announced and args.job or nil
  local record = announced or not READ_ONLY[cmd]
  if announced and type(args.job_state) == "string" and args.job_state ~= "" then
    Job.pin(Util.norm(args.job_state))
  end

  local config = M.config_path(args)
  local ok, err = M.load_config(config)
  if ok and record and not id then
    local rerr
    id, rerr = Job.reserve()
    if not id then
      -- The operation still runs; only Last Background Run won't show it.
      out("clutch.rex: not recording this run: " .. tostring(rerr))
      record = false
    end
  end
  if not ok then
    out("clutch.rex: " .. tostring(err))
    if announced then
      -- An announced run's id is `args.job`; a recorded run always has an id.
      ---@cast id string
      Job.write_run(
        id,
        Job.describe({
          cmd = cmd,
          state = "finished",
          ok = false,
          started_at = started,
          finished_at = os.time(),
          log = log,
          summary = "  failed     " .. tostring(err),
        }, args, true, false)
      )
    end
    return 1
  end

  if record then
    ---@cast id string
    Job.write_run(
      id,
      Job.describe({ cmd = cmd, state = "running", started_at = started, log = log }, args, announced, true)
    )
    if not announced or Platform.windows then
      Job.record_own_pid(id, announced and args.local_server == true)
      if not announced then
        Job.publish(id)
      end
      Job.prune_runs(id)
    end
  end

  if args.json ~= true then
    -- Each slow step as it starts, for whoever follows the output (see `clutch.watch`).
    Progress.set(function(verb, text)
      out(Progress.line(verb, text))
      io.stdout:flush()
    end)
  end
  if record then
    -- While this run holds the operation lock it says so, so that a start refused meanwhile can
    -- show this run instead of only saying that something is running (`Job.lock_holder`). It
    -- takes that back before it lets the lock go.
    ---@cast id string
    Oplock.on_acquire = function(identity)
      Job.note_lock(id, identity)
    end
    Oplock.on_release = function(identity)
      Job.clear_lock(identity)
    end
  end
  local rok, res = pcall(run, cmd, args)
  Progress.set(nil)
  Oplock.on_acquire, Oplock.on_release = nil, nil
  if not rok then
    res = raised_result(cmd, res)
  end

  -- The rule (decision 19, invariant 4): reload when anything a config load reads changed,
  -- whether the operation returned or raised, failed or not. A noted change (`res.changes`, from
  -- the summary or the raised error) is enough; the summary's lists decide the rest.
  local noted = type(res) == "table" and type(res.changes) == "table" and #res.changes or 0
  local changed = M.changed(cmd, res) or noted > 0
  local failed = (not rok) or M.failed(cmd, res)
  local will_reload = changed and args.reload ~= false
  if INSTALLS[cmd] and not res.invalid_selection then
    -- So the reload below doesn't start another `install.missing` run for plugins that failed.
    pcall(Job.record_missing_attempt)
  end

  local status = Job.describe({
    id = id,
    cmd = cmd,
    operation_ok = not failed,
    -- Until the reload's outcome is known, the run isn't finished: if this process dies during
    -- the reload, Last Background Run shows the reload as pending rather than a success.
    state = will_reload and "reloading" or "finished",
    ok = not failed,
    changed = changed,
    started_at = started,
    finished_at = os.time(),
    config = config,
    log = log,
    summary = M.format(cmd, res),
    reload = will_reload,
  }, args, announced, true)
  if cmd == "revision" then
    status.review = not failed and res.display or nil
    status.action, status.plugin, status.target =
      res.action or args.action, res.name or args.plugin, res.target or args.target
    res.display = nil
  elseif cmd == "build" then
    local scope = args.plugin and ("Named build · " .. require("clutch.pane").reveal(args.plugin))
      or (status.force and "Rebuild all plugins" or "Pending builds across all plugins")
    status.summary = "  scope      " .. scope .. "\n" .. status.summary
  end

  -- Report before reloading: the reload can start the next background run, which becomes the
  -- latest and takes over the log.
  if record then
    ---@cast id string
    Job.write_run(id, status)
  end
  if args.json ~= true then
    out(("clutch.rex %s (config %s)"):format(cmd, config))
    out(status.summary)
    -- Even a foreground check saves its summary. Never attach arguments to it.
    if res.preview and args.show_build == true and args.job == nil and args.job_state == nil and not log then
      local plugin = Config.plugins[res.preview.name]
      out("  command    " .. require("clutch.manage.preview").build(plugin.build, true))
    end
  end
  io.stdout:flush()
  local reload
  if will_reload then
    reload = (opts.reload or M.reload)()
    status.reloaded = reload.reloaded == true
    status.reload_error = reload.error
    status.reload_warnings = reload.warnings
    if not status.reloaded then
      failed = true
      status.ok = false
    end
    status.state = "finished"
    if record then
      ---@cast id string
      Job.write_run(id, status)
    end
  end

  if args.json == true then
    out(Util.json_encode({
      cmd = cmd,
      ok = not failed,
      changed = changed,
      config = config,
      root = Config.options.root,
      result = res,
      reload = reload,
    }, { indent = true }))
  elseif reload then
    out(
      reload.reloaded and "Reloaded the Rex config." or ("Could not reload the Rex config: " .. tostring(reload.error))
    )
    for _, w in ipairs(reload.warnings or {}) do
      out("  warning    " .. w)
    end
  elseif changed then
    out("Not reloading the Rex config (reload=false).")
  end
  return failed and 1 or 0
end

return M
