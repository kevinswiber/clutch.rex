local Config = require("clutch.core.config")
local Host = require("clutch.host")
local Job = require("clutch.manage.job")
local Manage = require("clutch.manage")
local UI = require("clutch.ui")

---@class ClutchActions
local M = {}

function M.register()
  if not Config.options.actions or Config.options.actions.enabled == false then
    return
  end
  if type(rex) ~= "table" or type(rex.action) ~= "function" then
    return
  end

  local category = Config.options.actions.category or "Plugins"

  -- Select once, before even the first picker or background start. API calls
  -- (including a viewer asking for data) always stay where they were invoked.
  local function register(spec)
    local run = spec.run
    spec.run = function(ctx, args)
      if ctx and ctx.server ~= nil and (ctx.origin == "palette" or ctx.origin == "key") then
        if not UI.is_interactive(ctx) then
          error("Cannot choose a plugin host here. Run the command with rex do on the intended host.", 0)
        end
        ctx = UI.choose_host(ctx, spec.title)
        if not ctx then
          return
        end
      end
      return run(ctx, args)
    end
    rex.action(spec)
  end

  register({
    name = "clutch",
    title = "Plugins: Manage…",
    description = "Open the interactive plugin manager menu.",
    category = category,
    keywords = "plugins clutch install update sync clean",
    args = Host.args,
    run = function(ctx, args)
      if args and args.host_op then
        return Host.serve(ctx, args)
      end
      if UI.is_interactive(ctx) then
        UI.show_home(ctx)
        return
      end
      return Manage.status()
    end,
  })

  register({
    name = "clutch_status",
    title = "Plugins: Status",
    description = "List every plugin: loaded, lazy, missing, or broken, and what it is checked out at.",
    category = category,
    keywords = "plugins clutch status list",
    run = function(ctx)
      if UI.is_interactive(ctx) then
        UI.report("status", nil, ctx)
        return
      end
      return Manage.status()
    end,
  })

  -- The read-only reports (status, health, verify, profile, log, a clean dry run) answer with
  -- their data.
  -- Started from the palette or a key they open the report viewer instead (`UI.report`), which
  -- asks the same action for that data from its pane: there `ctx.origin` is "api", so the action
  -- answers. Keep it that way: an action that opened a pane for every caller would loop.

  -- Long operations run as a background `bin/clutch.lua` script: an action has 30 seconds, and
  -- Rex stops whatever it started when it returns. They return { started = true, log = ... }.
  local function long_action(spec)
    register({
      name = spec.name,
      title = spec.title,
      description = spec.description,
      category = category,
      keywords = spec.keywords,
      args = spec.args,
      run = function(ctx, args)
        args = args or {}
        if args.action ~= nil or args.token ~= nil or args.target ~= nil or args.grant ~= nil or args.site ~= nil then
          error("Revision decisions require clutch_revision", 0)
        end
        if spec.cmd ~= "check" and (args.preview or args.show_build) then
          error("Preview Update requires clutch_check with preview=true", 0)
        end
        if spec.sync and spec.sync(args) then
          if UI.is_interactive(ctx) then
            UI.report(spec.report, nil, ctx)
            return
          end
          return spec.sync_run(args)
        end
        local res = Host.start(ctx, spec.cmd, spec.script_args(args))
        if UI.is_interactive(ctx) then
          UI.show_started(spec.title, res, ctx)
        end
        return res
      end,
    })
  end

  local function plugin_args(args)
    return { plugin = args.plugin, force = args.force == true or nil, reload = args.reload }
  end

  long_action({
    name = "clutch_install",
    cmd = "install",
    title = "Plugins: Install",
    description = "Install missing plugins declared in your Rex config (runs in the background).",
    keywords = "plugins clutch install clone",
    args = { plugin = "string?", reload = "boolean?" },
    script_args = plugin_args,
  })

  long_action({
    name = "clutch_update",
    cmd = "update",
    title = "Plugins: Update",
    description = "Fetch and update installed git plugins (runs in the background).",
    keywords = "plugins clutch update upgrade pull",
    args = { plugin = "string?", force = "boolean?", reload = "boolean?" },
    script_args = plugin_args,
  })

  long_action({
    name = "clutch_self_update",
    cmd = "self-update",
    title = "Plugins: Update clutch.rex",
    description = "Update clutch.rex itself and reload the config (runs in the background).",
    keywords = "plugins clutch update upgrade self clutch.rex",
    args = { reload = "boolean?" },
    script_args = function(args)
      return { reload = args.reload }
    end,
  })

  long_action({
    name = "clutch_sync",
    cmd = "sync",
    title = "Plugins: Sync",
    description = "Install missing, clean unused, and update installed plugins (runs in the background).",
    keywords = "plugins clutch sync install update clean",
    args = { plugin = "string?", force = "boolean?", reload = "boolean?" },
    script_args = plugin_args,
  })

  long_action({
    name = "clutch_clean",
    cmd = "clean",
    title = "Plugins: Clean Unused",
    description = "Remove plugin directories no longer referenced by your config.",
    keywords = "plugins clutch clean remove prune",
    args = { dry_run = "boolean?", reload = "boolean?" },
    -- A dry run only lists directories, so it answers right away.
    sync = function(args)
      return args.dry_run == true
    end,
    sync_run = function()
      return Manage.clean({ dry_run = true })
    end,
    report = "clean",
    script_args = function(args)
      return { reload = args.reload }
    end,
  })

  long_action({
    name = "clutch_restore",
    cmd = "restore",
    title = "Plugins: Restore from Lockfile",
    description = "Checkout exact plugin commits recorded in clutch-lock.json (runs in the background).",
    keywords = "plugins clutch restore lockfile rollback",
    args = { plugin = "string?", force = "boolean?", reload = "boolean?" },
    script_args = plugin_args,
  })

  long_action({
    name = "clutch_check",
    cmd = "check",
    title = "Plugins: Check for Updates",
    description = "Fetch remotes and list available updates without changing checkouts (runs in the background).",
    keywords = "plugins clutch check updates outdated",
    args = { plugin = "string?", preview = "boolean?" },
    script_args = function(args)
      return { plugin = args.plugin, preview = args.preview == true or nil }
    end,
  })

  register({
    name = "clutch_revision",
    title = "Plugins: Review Plugin Revisions…",
    description = "Review, approve, skip or revoke an exact Git revision and build on this host.",
    category = category,
    keywords = "plugins clutch approval revision trust build",
    args = {
      plugin = "string?",
      action = "string?",
      target = "string?",
      token = "string?",
      grant = "string?",
      site = "string?",
    },
    run = function(ctx, args)
      args = args or {}
      if UI.is_interactive(ctx) and not args.plugin then
        return UI.show_revisions(ctx)
      end
      local res = Host.start(ctx, "revision", args)
      if UI.is_interactive(ctx) then
        UI.show_started("Plugins: Revision", res, ctx, args)
      end
      return res
    end,
  })

  long_action({
    name = "clutch_build",
    cmd = "build",
    title = "Plugins: Build",
    description = "Run build hooks that haven't succeeded for the plugin's current commit (runs in the background).",
    keywords = "plugins clutch build compile",
    args = { plugin = "string?", force = "boolean?", reload = "boolean?" },
    script_args = plugin_args,
  })

  register({
    name = "clutch_job",
    title = "Plugins: Last Background Run",
    description = "Show the last Plugins run and log, or pass id for a private, structured result without the log.",
    category = category,
    keywords = "plugins clutch job log result background",
    args = { id = "string?", job = "string?" },
    run = function(ctx, args)
      if args and (args.id ~= nil or args.job ~= nil) then
        if args.id ~= nil and args.job ~= nil then
          return { state = "invalid", error = "Specify one Clutch job ID" }
        end
        return Job.result(args.id or args.job)
      end
      if UI.is_interactive(ctx) then
        UI.show_job(ctx)
        return
      end
      local res = Job.last() or { state = "none" }
      res.output = res.log and Job.read_log(res.log) or nil
      return res
    end,
  })

  register({
    name = "clutch_log",
    title = "Plugins: Log",
    description = "Show recent git commits for installed plugins.",
    category = category,
    keywords = "plugins clutch log commits history",
    args = { plugin = "string?", limit = "number?" },
    run = function(ctx, args)
      local plugin = args and args.plugin or nil
      local limit = args and args.limit or nil
      if UI.is_interactive(ctx) then
        UI.report("log", { plugin = plugin, limit = limit }, ctx)
        return
      end
      return Manage.log({ plugins = plugin, limit = limit })
    end,
  })

  register({
    name = "clutch_shell",
    title = "Plugins: Shell Hooks",
    description = "Read, approve, or revoke the shell hooks plugins ship (zsh, bash, fish, PowerShell).",
    category = category,
    keywords = "plugins clutch shell hooks zsh bash fish powershell pwsh",
    args = { action = "string?", plugin = "string?", shell = "string?" },
    run = function(ctx, args)
      local act = args and args.action or nil
      if act == "approve" or act == "revoke" then
        local res = Host.call(ctx, act, { plugin = args.plugin, shell = args.shell })
        if not res.ok then
          error(res.error or ("Failed to " .. act .. " shell hooks"), 0)
        end
        return Host.call(ctx, "shell", { plugin = args.plugin })
      elseif act == "sync" then
        return Host.call(ctx, "shell_sync")
      elseif act == "review" then
        -- One plugin's hooks with their text: what the report viewer shows (`report=shell
        -- plugin=NAME`), so they can be read before they are approved.
        if type(args.plugin) ~= "string" or args.plugin == "" then
          error("action=review needs plugin=NAME", 0)
        end
        return Host.call(ctx, "review", { plugin = args.plugin })
      end
      if UI.is_interactive(ctx) then
        UI.show_shell(ctx)
        return
      end
      return Manage.shell_status({ plugins = args and args.plugin or nil })
    end,
  })

  register({
    name = "clutch_verify",
    title = "Plugins: Verify Integrity",
    description = "Verify installed plugins match exact clutch-lock.json SHAs, allowed URLs, and signatures.",
    category = category,
    keywords = "plugins clutch verify security integrity sha lockfile",
    args = { plugin = "string?" },
    run = function(ctx, args)
      local plugin = args and args.plugin or nil
      if UI.is_interactive(ctx) then
        UI.report("verify", { plugin = plugin }, ctx)
        return
      end
      return Manage.verify({ plugins = plugin })
    end,
  })

  register({
    name = "clutch_health",
    title = "Plugins: Health Check",
    description = "Diagnose git, plugin specs, missing repos, dirty trees, and lockfile drift.",
    category = category,
    keywords = "plugins clutch health doctor check",
    run = function(ctx)
      if UI.is_interactive(ctx) then
        UI.report("health", nil, ctx)
        return
      end
      return Manage.health({ ctx = ctx })
    end,
  })

  register({
    name = "clutch_profile",
    title = "Plugins: Startup Profile",
    description = "Inspect setup time, checkout checks and per-plugin load times.",
    category = category,
    keywords = "plugins clutch profile timing benchmark",
    run = function(ctx)
      if UI.is_interactive(ctx) then
        UI.report("profile", nil, ctx)
        return
      end
      return Manage.profile()
    end,
  })

  register({
    name = "clutch_reload",
    title = "Plugins: Reload Rex Config",
    description = "Ask the selected Rex server to reload init.lua.",
    category = category,
    keywords = "plugins clutch reload config",
    run = function(ctx)
      if UI.is_interactive(ctx) then
        return UI.reload(ctx)
      end
      return Manage.reload_config()
    end,
  })

  if type(Config.options.actions.key) == "string" and Config.options.actions.key ~= "" then
    if type(rex.bind) == "function" then
      rex.bind(Config.options.actions.key, "clutch")
    end
  end
end

return M
