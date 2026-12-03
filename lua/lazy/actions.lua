local Config = require("lazy.core.config")
local Manage = require("lazy.manage")
local UI = require("lazy.ui")

---@class LazyActions
local M = {}

function M.register()
  if not Config.options.actions or Config.options.actions.enabled == false then
    return
  end
  if type(rex) ~= "table" or type(rex.action) ~= "function" then
    return
  end

  local category = Config.options.actions.category or "Plugins"

  rex.action({
    name = "lazy",
    title = "Plugins: Manage…",
    description = "Open the interactive plugin manager menu.",
    category = category,
    keywords = "plugins lazy install update sync clean",
    run = function(ctx)
      if UI.is_interactive(ctx) then
        UI.show_home()
        return
      end
      return Manage.status()
    end,
  })

  rex.action({
    name = "lazy_status",
    title = "Plugins: Status",
    description = "Inspect installed, loaded, lazy, and cleanable Rex plugins.",
    category = category,
    keywords = "plugins lazy status list",
    run = function(ctx)
      if UI.is_interactive(ctx) then
        UI.show_status()
        return
      end
      return Manage.status()
    end,
  })

  rex.action({
    name = "lazy_install",
    title = "Plugins: Install",
    description = "Install missing plugins declared in your Rex config.",
    category = category,
    keywords = "plugins lazy install clone",
    args = { plugin = "string?", reload = "boolean?" },
    run = function(ctx, args)
      local res = Manage.install({ plugins = args and args.plugin or nil })
      if UI.is_interactive(ctx) then
        UI.show_install_result(res)
      elseif args and args.reload == true then
        res.reload = Manage.reload_config()
      end
      return res
    end,
  })

  rex.action({
    name = "lazy_update",
    title = "Plugins: Update",
    description = "Fetch and update installed git plugins.",
    category = category,
    keywords = "plugins lazy update upgrade pull",
    args = { plugin = "string?", force = "boolean?", reload = "boolean?" },
    run = function(ctx, args)
      local res = Manage.update({
        plugins = args and args.plugin or nil,
        force = args and args.force == true,
      })
      if UI.is_interactive(ctx) then
        UI.show_update_result(res)
      elseif args and args.reload == true then
        res.reload = Manage.reload_config()
      end
      return res
    end,
  })

  rex.action({
    name = "lazy_sync",
    title = "Plugins: Sync",
    description = "Install missing plugins, clean unused ones, and update all installed plugins.",
    category = category,
    keywords = "plugins lazy sync install update clean",
    args = { plugin = "string?", force = "boolean?", reload = "boolean?" },
    run = function(ctx, args)
      local res = Manage.sync({
        plugins = args and args.plugin or nil,
        force = args and args.force == true,
      })
      if UI.is_interactive(ctx) then
        UI.show_sync_result(res)
      elseif args and args.reload == true then
        res.reload = Manage.reload_config()
      end
      return res
    end,
  })

  rex.action({
    name = "lazy_clean",
    title = "Plugins: Clean Unused",
    description = "Remove plugin directories no longer referenced by your config.",
    category = category,
    keywords = "plugins lazy clean remove prune",
    args = { dry_run = "boolean?" },
    run = function(ctx, args)
      local res = Manage.clean({ dry_run = args and args.dry_run == true })
      if UI.is_interactive(ctx) then
        UI.show_clean_result(res)
      end
      return res
    end,
  })

  rex.action({
    name = "lazy_restore",
    title = "Plugins: Restore from Lockfile",
    description = "Checkout exact plugin commits recorded in lazy-lock.json.",
    category = category,
    keywords = "plugins lazy restore lockfile rollback",
    args = { plugin = "string?", force = "boolean?", reload = "boolean?" },
    run = function(ctx, args)
      local res = Manage.restore({
        plugins = args and args.plugin or nil,
        force = args and args.force == true,
      })
      if UI.is_interactive(ctx) then
        UI.show_restore_result(res)
      elseif args and args.reload == true then
        res.reload = Manage.reload_config()
      end
      return res
    end,
  })

  rex.action({
    name = "lazy_check",
    title = "Plugins: Check for Updates",
    description = "Check remote repositories for available plugin updates without modifying local checkouts.",
    category = category,
    keywords = "plugins lazy check updates outdated",
    args = { plugin = "string?" },
    run = function(ctx, args)
      local res = Manage.check({ plugins = args and args.plugin or nil })
      if UI.is_interactive(ctx) then
        UI.show_check_result(res)
      end
      return res
    end,
  })

  rex.action({
    name = "lazy_build",
    title = "Plugins: Build",
    description = "Run declared build hooks for installed plugins.",
    category = category,
    keywords = "plugins lazy build compile",
    args = { plugin = "string?" },
    run = function(ctx, args)
      local res = Manage.build({ plugins = args and args.plugin or nil })
      if UI.is_interactive(ctx) then
        UI.show_build_result(res)
      end
      return res
    end,
  })

  rex.action({
    name = "lazy_log",
    title = "Plugins: Log",
    description = "Show recent git commits for installed plugins.",
    category = category,
    keywords = "plugins lazy log commits history",
    args = { plugin = "string?", limit = "number?" },
    run = function(ctx, args)
      local plugin = args and args.plugin or nil
      local limit = args and args.limit or nil
      if UI.is_interactive(ctx) and plugin then
        UI.show_plugin_log(plugin, limit)
        return
      end
      local logs = Manage.log({ plugins = plugin, limit = limit })
      if UI.is_interactive(ctx) then
        local lines = {}
        for name, commits in pairs(logs) do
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
        UI.show_report("Plugins: Recent Commits", lines, false)
      end
      return logs
    end,
  })

  rex.action({
    name = "lazy_shell",
    title = "Plugins: Shell Hooks",
    description = "Inspect, approve, revoke, or sync managed shell hook loaders (zsh, bash, fish).",
    category = category,
    keywords = "plugins lazy shell hooks zsh bash fish",
    args = { action = "string?", plugin = "string?", shell = "string?" },
    run = function(ctx, args)
      local act = args and args.action or nil
      if act == "approve" then
        local ok, err = Manage.shell_approve(args.plugin, args.shell)
        if not ok then
          error(err or "Failed to approve shell hooks", 0)
        end
        return Manage.shell_status({ plugins = args.plugin })
      elseif act == "revoke" then
        local ok, err = Manage.shell_revoke(args.plugin, args.shell)
        if not ok then
          error(err or "Failed to revoke shell hooks", 0)
        end
        return Manage.shell_status({ plugins = args.plugin })
      elseif act == "sync" then
        return Manage.shell_sync()
      end
      if UI.is_interactive(ctx) then
        UI.show_shell()
        return
      end
      return Manage.shell_status({ plugins = args and args.plugin or nil })
    end,
  })

  rex.action({
    name = "lazy_verify",
    title = "Plugins: Verify Integrity",
    description = "Verify installed plugins match exact lazy-lock.json SHAs, allowed URLs, and signatures.",
    category = category,
    keywords = "plugins lazy verify security integrity sha lockfile",
    args = { plugin = "string?" },
    run = function(ctx, args)
      local res = Manage.verify({ plugins = args and args.plugin or nil })
      if UI.is_interactive(ctx) then
        UI.show_verify(res)
      end
      return res
    end,
  })

  rex.action({
    name = "lazy_health",
    title = "Plugins: Health Check",
    description = "Diagnose git, plugin specs, missing repos, dirty trees, and lockfile drift.",
    category = category,
    keywords = "plugins lazy health doctor check",
    run = function(ctx)
      local res = Manage.health()
      if UI.is_interactive(ctx) then
        UI.show_health(res)
      end
      return res
    end,
  })

  rex.action({
    name = "lazy_profile",
    title = "Plugins: Startup Profile",
    description = "Inspect lazy.setup() and per-plugin load timings.",
    category = category,
    keywords = "plugins lazy profile timing benchmark",
    run = function(ctx)
      local res = Manage.profile()
      if UI.is_interactive(ctx) then
        UI.show_profile(res)
      end
      return res
    end,
  })

  rex.action({
    name = "lazy_reload",
    title = "Plugins: Reload Rex Config",
    description = "Ask the local Rex server to reload init.lua.",
    category = category,
    keywords = "plugins lazy reload config",
    run = function(ctx)
      local res = Manage.reload_config()
      if UI.is_interactive(ctx) and not res.reloaded then
        UI.show_report("Reload Rex Config", {
          {
            title = "Reload failed",
            subtitle = res.error,
            icon = "exclamationmark.triangle",
          },
        }, false)
      end
      return res
    end,
  })

  if type(Config.options.actions.key) == "string" and Config.options.actions.key ~= "" then
    if type(rex.bind) == "function" then
      rex.bind(Config.options.actions.key, "lazy")
    end
  end
end

return M
