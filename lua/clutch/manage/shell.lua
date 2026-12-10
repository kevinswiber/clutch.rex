local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")

---@class ClutchManageShell
local M = {}

M.SHELLS = { "zsh", "bash", "fish" }

---@return string
function M.loader_dir()
  return Util.join(Config.options.root, "shell")
end

---@return string
function M.trust_path()
  return Util.join(Config.options.state_dir, "shell-trust.json")
end

---@param shell_name "zsh"|"bash"|"fish"
---@return string
function M.loader_path(shell_name)
  return Util.join(M.loader_dir(), "init." .. shell_name)
end

---@param path string
---@return string?
function M.sha256(path)
  local shasum = Process.which("shasum")
  if shasum then
    local res = Process.exec({ shasum, "-a", "256", path }, { timeout = 5 })
    if res and res.ok then
      local hash = res.stdout:match("^([%da-fA-F]+)")
      if hash and #hash == 64 then
        return hash:lower()
      end
    end
  end
  local sha256sum = Process.which("sha256sum")
  if sha256sum then
    local res = Process.exec({ sha256sum, path }, { timeout = 5 })
    if res and res.ok then
      local hash = res.stdout:match("^([%da-fA-F]+)")
      if hash and #hash == 64 then
        return hash:lower()
      end
    end
  end
  return nil
end

local function is_safe_rel_path(rel)
  if type(rel) ~= "string" or rel == "" then
    return false
  end
  if rel:sub(1, 1) == "/" or rel:sub(1, 1) == "~" or rel:find("\\", 1, true) then
    return false
  end
  for seg in rel:gmatch("[^/]+") do
    if seg == ".." then
      return false
    end
  end
  return true
end

local function rel_from_dir(dir, abs_path)
  local prefix = Util.norm(dir) .. "/"
  local norm_abs = Util.norm(abs_path)
  if norm_abs:sub(1, #prefix) == prefix then
    return norm_abs:sub(#prefix + 1)
  end
  return nil
end

--- Discover shell hook files inside an installed plugin directory.
---@param plugin table
---@return table<"zsh"|"bash"|"fish", {rel: string, path: string}[]>
function M.discover(plugin)
  local found = { zsh = {}, bash = {}, fish = {} }
  if not plugin or not plugin.dir or plugin.virtual or not plugin._.installed then
    return found
  end

  local seen = { zsh = {}, bash = {}, fish = {} }
  local function add(sh, rel, abs_path)
    if not is_safe_rel_path(rel) then
      return
    end
    abs_path = Util.norm(abs_path)
    if not seen[sh][rel] and Fs.fast_file_exists(abs_path) then
      seen[sh][rel] = true
      found[sh][#found[sh] + 1] = { rel = rel, path = abs_path }
    end
  end

  -- 1. Explicit declarations from sandboxed `clutch.lua` metadata (if any).
  if type(plugin._.pkg_shell) == "table" then
    for _, sh in ipairs(M.SHELLS) do
      local rel = plugin._.pkg_shell[sh]
      if type(rel) == "string" and is_safe_rel_path(rel) then
        add(sh, rel, Util.join(plugin.dir, rel))
      end
    end
  end

  -- 2. Standard directory conventions: shell/zsh/*.zsh, shell/bash/*.bash, shell/fish/(conf.d/)?*.fish
  if Fs.is_dir(Util.join(plugin.dir, "shell")) then
    local conventions = {
      zsh = { { dir = Util.join(plugin.dir, "shell", "zsh"), pat = "*.zsh" } },
      bash = { { dir = Util.join(plugin.dir, "shell", "bash"), pat = "*.bash" } },
      fish = {
        { dir = Util.join(plugin.dir, "shell", "fish", "conf.d"), pat = "*.fish" },
        { dir = Util.join(plugin.dir, "shell", "fish"), pat = "*.fish" },
      },
    }
    for _, sh in ipairs(M.SHELLS) do
      for _, rule in ipairs(conventions[sh]) do
        for _, abs_path in ipairs(Fs.list_files(rule.dir, rule.pat)) do
          local rel = rel_from_dir(plugin.dir, abs_path)
          if rel then
            add(sh, rel, abs_path)
          end
        end
      end
    end
  end
  for _, sh in ipairs(M.SHELLS) do
    table.sort(found[sh], function(a, b)
      return a.rel < b.rel
    end)
  end

  return found
end

---@return table
function M.load_trust()
  local content = Fs.read_file(M.trust_path())
  if content and Util.trim(content) ~= "" then
    local decoded = Util.json_decode(content)
    if type(decoded) == "table" then
      return decoded
    end
  end
  return {}
end

---@param trust table
---@return boolean ok
---@return string? err
function M.save_trust(trust)
  local encoded, err = Util.json_encode(trust, { indent = true })
  if not encoded then
    return false, err or "Failed to encode shell trust store"
  end
  return Fs.write_file(M.trust_path(), encoded .. "\n")
end

---@param plugin table
---@param sh "zsh"|"bash"|"fish"
---@return boolean|nil explicit true/false from user spec, or nil if unspecified
local function spec_shell_pref(plugin, sh)
  if plugin.shell == true then
    return true
  elseif plugin.shell == false then
    return false
  elseif type(plugin.shell) == "table" then
    if plugin.shell[sh] == true then
      return true
    elseif plugin.shell[sh] == false then
      return false
    end
  end
  return nil
end

--- Compute shell hook status across all configured plugins.
---@param opts? {plugins?: string[]|string}
---@return table
function M.status(opts)
  local wanted = nil
  if opts and opts.plugins then
    wanted = {}
    if type(opts.plugins) == "string" then
      wanted[opts.plugins] = true
    elseif type(opts.plugins) == "table" then
      for _, n in ipairs(opts.plugins) do
        wanted[n] = true
      end
    end
  end

  local trust = M.load_trust()
  local plugins = {}
  local pending = {}
  local changed = {}

  local names = Util.tbl_keys(Config.plugins)
  table.sort(names)

  for _, name in ipairs(names) do
    if not wanted or wanted[name] then
      local plugin = Config.plugins[name]
      if plugin._.installed and plugin._.cond ~= false then
        local discovered = M.discover(plugin)
        local has_any = false
        local shells_out = {}
        local plugin_pending = {}
        local plugin_changed = {}

        for _, sh in ipairs(M.SHELLS) do
          local hooks = discovered[sh]
          if #hooks > 0 then
            has_any = true
            local pref = spec_shell_pref(plugin, sh)
            local trusted_sh = trust[name] and trust[name][sh] or {}
            local hook_entries = {}

            for _, h in ipairs(hooks) do
              local digest = M.sha256(h.path)
              local state
              if pref == false then
                state = "disabled"
              elseif pref == true then
                state = "enabled"
              else
                local stored = trusted_sh[h.rel]
                if not stored then
                  state = "pending"
                  plugin_pending[#plugin_pending + 1] = sh
                elseif digest and stored == digest then
                  state = "approved"
                else
                  state = "changed"
                  plugin_changed[#plugin_changed + 1] = sh
                end
              end
              hook_entries[#hook_entries + 1] = {
                rel = h.rel,
                path = h.path,
                sha256 = digest,
                state = state,
              }
            end
            shells_out[sh] = hook_entries
          end
        end

        if has_any then
          plugins[#plugins + 1] = {
            name = name,
            shells = shells_out,
            pending = plugin_pending,
            changed = plugin_changed,
          }
          if #plugin_pending > 0 then
            pending[#pending + 1] = { name = name, shells = plugin_pending, entries = shells_out }
          end
          if #plugin_changed > 0 then
            changed[#changed + 1] = { name = name, shells = plugin_changed, entries = shells_out }
          end
        end
      end
    end
  end

  return {
    loader_dir = M.loader_dir(),
    loaders = {
      zsh = M.loader_path("zsh"),
      bash = M.loader_path("bash"),
      fish = M.loader_path("fish"),
    },
    snippets = {
      zsh = 'source "${XDG_DATA_HOME:-$HOME/.local/share}/rex/clutch/shell/init.zsh"',
      bash = 'source "${XDG_DATA_HOME:-$HOME/.local/share}/rex/clutch/shell/init.bash"',
      fish = 'source "$HOME/.local/share/rex/clutch/shell/init.fish"',
    },
    plugins = plugins,
    pending = pending,
    changed = changed,
  }
end

--- Query whether a plugin's shell hooks are currently active (`enabled` or `approved`).
---@param plugin_name string
---@param shell_name? "zsh"|"bash"|"fish"
---@return boolean active
---@return "enabled"|"approved"|"pending"|"changed"|"disabled"|"none" state
---@return table? entry
function M.plugin_state(plugin_name, shell_name)
  local st = M.status({ plugins = plugin_name })
  local entry = st.plugins and st.plugins[1] or nil
  if not entry then
    return false, "none", nil
  end
  local shells = shell_name and { shell_name } or M.SHELLS
  local saw_enabled, saw_approved, saw_pending, saw_changed, saw_disabled = false, false, false, false, false
  for _, sh in ipairs(shells) do
    for _, h in ipairs(entry.shells[sh] or {}) do
      if h.state == "enabled" then
        saw_enabled = true
      elseif h.state == "approved" then
        saw_approved = true
      elseif h.state == "changed" then
        saw_changed = true
      elseif h.state == "pending" then
        saw_pending = true
      elseif h.state == "disabled" then
        saw_disabled = true
      end
    end
  end
  if saw_changed then
    return false, "changed", entry
  elseif saw_enabled then
    return true, "enabled", entry
  elseif saw_approved then
    return true, "approved", entry
  elseif saw_pending then
    return false, "pending", entry
  elseif saw_disabled then
    return false, "disabled", entry
  end
  return false, "none", entry
end

local function posix_quote(s)
  return "'" .. s:gsub("'", "'\\''") .. "'"
end

local function fish_quote(s)
  return "'" .. s:gsub("[\\']", "\\%0") .. "'"
end

--- Regenerate managed `<root>/shell/init.{zsh,bash,fish}` from enabled and approved hooks.
---@return table status
function M.sync_loaders()
  local st = M.status()
  local active = { zsh = {}, bash = {}, fish = {} }

  for _, p in ipairs(st.plugins) do
    for _, sh in ipairs(M.SHELLS) do
      for _, h in ipairs(p.shells[sh] or {}) do
        if h.state == "enabled" or h.state == "approved" then
          active[sh][#active[sh] + 1] = { plugin = p.name, path = h.path, rel = h.rel }
        end
      end
    end
  end

  -- Only create loader files if at least one plugin ships shell hooks or the loader dir already exists.
  if #st.plugins == 0 and not Fs.is_dir(M.loader_dir()) then
    return st
  end

  local header = "# Managed by clutch.rex. Do not edit by hand; manage via `Plugins: Shell Hooks` or `rex do clutch_shell`.\n"

  -- init.zsh
  local zsh_lines = { header }
  for _, item in ipairs(active.zsh) do
    local q = posix_quote(item.path)
    zsh_lines[#zsh_lines + 1] = "# plugin: " .. item.plugin .. " (" .. item.rel .. ")"
    zsh_lines[#zsh_lines + 1] = "if [[ -r " .. q .. " ]]; then source " .. q .. "; fi"
  end
  Fs.write_file(M.loader_path("zsh"), table.concat(zsh_lines, "\n") .. "\n")

  -- init.bash
  local bash_lines = { header }
  for _, item in ipairs(active.bash) do
    local q = posix_quote(item.path)
    bash_lines[#bash_lines + 1] = "# plugin: " .. item.plugin .. " (" .. item.rel .. ")"
    bash_lines[#bash_lines + 1] = "if [ -r " .. q .. " ]; then . " .. q .. "; fi"
  end
  Fs.write_file(M.loader_path("bash"), table.concat(bash_lines, "\n") .. "\n")

  -- init.fish
  local fish_lines = { header }
  for _, item in ipairs(active.fish) do
    local q = fish_quote(item.path)
    fish_lines[#fish_lines + 1] = "# plugin: " .. item.plugin .. " (" .. item.rel .. ")"
    fish_lines[#fish_lines + 1] = "if test -r " .. q .. "; source " .. q .. "; end"
  end
  Fs.write_file(M.loader_path("fish"), table.concat(fish_lines, "\n") .. "\n")

  return st
end

--- Approve and SHA-256-pin shell hooks for a plugin (all shells or one specific shell).
---@param plugin_name string
---@param shell_name? "zsh"|"bash"|"fish"
---@return boolean ok
---@return string? err
function M.approve(plugin_name, shell_name)
  local plugin = Config.plugins[plugin_name]
  if not plugin then
    return false, "Plugin not found: " .. tostring(plugin_name)
  end
  if not plugin._.installed then
    return false, "Plugin is not installed: " .. tostring(plugin_name)
  end
  local discovered = M.discover(plugin)
  local trust = M.load_trust()
  trust[plugin_name] = trust[plugin_name] or {}

  local shells = shell_name and { shell_name } or M.SHELLS
  local count = 0
  for _, sh in ipairs(shells) do
    local hooks = discovered[sh] or {}
    if #hooks > 0 then
      trust[plugin_name][sh] = trust[plugin_name][sh] or {}
      for _, h in ipairs(hooks) do
        local digest = M.sha256(h.path)
        if not digest then
          return false, "Could not compute SHA-256 for " .. h.path
        end
        trust[plugin_name][sh][h.rel] = digest
        count = count + 1
      end
    end
  end
  if count == 0 then
    return false, "No shell hooks found for plugin `" .. plugin_name .. "`"
  end
  local ok, err = M.save_trust(trust)
  if not ok then
    return false, err
  end
  M.sync_loaders()
  return true, nil
end

--- Revoke trust for a plugin's shell hooks (all shells or one specific shell) and regenerate loaders.
---@param plugin_name string
---@param shell_name? "zsh"|"bash"|"fish"
---@return boolean ok
---@return string? err
function M.revoke(plugin_name, shell_name)
  local trust = M.load_trust()
  if trust[plugin_name] then
    if shell_name then
      trust[plugin_name][shell_name] = nil
      if next(trust[plugin_name]) == nil then
        trust[plugin_name] = nil
      end
    else
      trust[plugin_name] = nil
    end
  end
  local ok, err = M.save_trust(trust)
  if not ok then
    return false, err
  end
  M.sync_loaders()
  return true, nil
end

return M
