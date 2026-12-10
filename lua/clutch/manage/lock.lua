local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Oplock = require("clutch.manage.oplock")
local Me = require("clutch.manage.me")
local Util = require("clutch.core.util")

---@class ClutchManageLock
local M = {}

---@type table<string, {branch: string, commit: string, url?: string}>
M.lock = {}
M._loaded = false

function M.reset()
  M.lock = {}
  M._loaded = false
end

---@return table<string, {branch: string, commit: string, url?: string}>
function M.load()
  if M._loaded then
    return M.lock
  end
  M.lock = {}
  M._loaded = true
  local content = Fs.read_file(Config.options.lockfile)
  if content and Util.trim(content) ~= "" then
    local decoded, err = Util.json_decode(content)
    if type(decoded) == "table" then
      M.lock = decoded
    else
      Util.log("warn", "Failed to parse lockfile " .. Config.options.lockfile .. ": " .. tostring(err))
    end
  end
  return M.lock
end

---@param plugin string|table
---@return {branch: string, commit: string, url?: string}?
function M.get(plugin)
  M.load()
  local name = type(plugin) == "string" and plugin or plugin.name
  return M.lock[name]
end

--- Rewrite `clutch-lock.json` deterministically (matching lazy.nvim's clean diff-friendly format).
---@return boolean ok
---@return string? err
function M.update()
  Oplock.ensure()
  M.load()

  -- Preserve disabled and ignored optional plugin entries; drop removed plugins. clutch.rex's
  -- own entry stays too: a development checkout (see below) keeps the one from the bootstrap copy.
  -- A configured remote plugin keeps its entry until the loop below reads a replacement commit
  -- from its checkout: one that isn't installed (its install failed, or its directory was
  -- removed) or whose directory isn't a readable repository (say, an empty directory) keeps its
  -- pin, so the next install or restore still gets the locked commit.
  for name in pairs(M.lock) do
    local is_disabled = Config.disabled and Config.disabled[name] ~= nil
    local is_ignored = Config.spec and Config.spec.ignore_installed and Config.spec.ignore_installed[name] ~= nil
    local plugin = Config.plugins[name]
    local is_remote = plugin ~= nil and not plugin._.is_local and not plugin.virtual
    if not is_disabled and not is_ignored and not is_remote and name ~= Me.NAME then
      M.lock[name] = nil
    end
  end

  local has_managed = false
  for _, plugin in pairs(Config.plugins) do
    if not plugin._.is_local and not plugin.virtual and M.lock[plugin.name] then
      has_managed = true
    end
    if not plugin._.is_local and not plugin.virtual and plugin._.installed and Git.is_repo(plugin.dir) then
      local info = Git.info(plugin.dir)
      if info and info.commit then
        has_managed = true
        M.lock[plugin.name] = {
          branch = info.branch or Git.get_branch(plugin),
          commit = info.commit,
          url = Git.get_origin(plugin.dir) or plugin.url,
        }
      end
    end
  end

  -- clutch.rex records its own commit when it lives in the plugin root, like lazy.nvim does.
  local me = Me.get()
  if me and Me.in_place(me) then
    local info = Git.info(me.dir)
    if info and info.commit then
      has_managed = true
      M.lock[me.name] = {
        branch = info.branch or Git.get_branch(me),
        commit = info.commit,
        url = Git.get_origin(me.dir) or me.url,
      }
    end
  end

  -- Don't create an empty lockfile if there are no remote plugins and no existing lockfile.
  if not has_managed and next(M.lock) == nil and not Fs.fast_file_exists(Config.options.lockfile) then
    return true, nil
  end

  local names = Util.tbl_keys(M.lock)
  table.sort(names)

  local lines = { "{" }
  for i, name in ipairs(names) do
    local entry = M.lock[name]
    local comma = i < #names and "," or ""
    local url = entry.url and string.format(', "url": %s', Util.json_encode(entry.url)) or ""
    lines[#lines + 1] = string.format(
      '  %s: { "branch": %s, "commit": %s%s }%s',
      Util.json_encode(name),
      Util.json_encode(entry.branch or "main"),
      Util.json_encode(entry.commit or ""),
      url,
      comma
    )
  end
  lines[#lines + 1] = "}\n"

  Oplock.ensure()
  return Fs.write_file(Config.options.lockfile, table.concat(lines, "\n"))
end

return M
