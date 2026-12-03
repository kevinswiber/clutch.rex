local Config = require("lazy.core.config")
local Fs = require("lazy.core.fs")
local Git = require("lazy.manage.git")
local Util = require("lazy.core.util")

---@class LazyManageLock
local M = {}

---@type table<string, {branch: string, commit: string}>
M.lock = {}
M._loaded = false

function M.reset()
  M.lock = {}
  M._loaded = false
end

---@return table<string, {branch: string, commit: string}>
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
---@return {branch: string, commit: string}?
function M.get(plugin)
  M.load()
  local name = type(plugin) == "string" and plugin or plugin.name
  return M.lock[name]
end

--- Rewrite `lazy-lock.json` deterministically (matching lazy.nvim's clean diff-friendly format).
---@return boolean ok
---@return string? err
function M.update()
  M.load()

  -- Preserve disabled and ignored optional plugin entries; drop removed plugins.
  for name in pairs(M.lock) do
    local is_disabled = Config.disabled and Config.disabled[name] ~= nil
    local is_ignored = Config.spec and Config.spec.ignore_installed and Config.spec.ignore_installed[name] ~= nil
    if not is_disabled and not is_ignored then
      M.lock[name] = nil
    end
  end

  local has_managed = false
  for _, plugin in pairs(Config.plugins) do
    if not plugin._.is_local and not plugin.virtual and plugin._.installed and Git.is_repo(plugin.dir) then
      local info = Git.info(plugin.dir)
      if info and info.commit then
        has_managed = true
        M.lock[plugin.name] = {
          branch = info.branch or Git.get_branch(plugin),
          commit = info.commit,
        }
      end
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
    lines[#lines + 1] = string.format(
      '  %q: { "branch": %q, "commit": %q }%s',
      name,
      entry.branch or "main",
      entry.commit or "",
      comma
    )
  end
  lines[#lines + 1] = "}\n"

  return Fs.write_file(Config.options.lockfile, table.concat(lines, "\n"))
end

return M
