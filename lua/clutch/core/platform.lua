--- What differs between the operating systems Rex runs on. The rest of the library asks here
--- instead of testing for an operating system itself.
---@class ClutchCorePlatform
local M = {}

--- True on Windows, where Lua's directory separator is a backslash.
M.windows = package.config:sub(1, 1) == "\\"

--- The user's home directory, or "" when the environment doesn't name one. `HOME` everywhere
--- but Windows. There `USERPROFILE` comes first: Windows always sets it, while `HOME` is set
--- only by some shells and may name another directory.
---@return string
function M.home()
  local names = M.windows and { "USERPROFILE", "HOME" } or { "HOME" }
  for _, name in ipairs(names) do
    local value = os.getenv(name)
    if value and value ~= "" then
      return value
    end
  end
  return ""
end

--- Whether `path` is absolute: a leading `/` everywhere, and on Windows also a drive (`C:/x`,
--- `C:\x`) or a leading backslash (`\x`, `\\server\share`). A drive without a slash (`C:x`) is
--- relative to that drive's working directory, so it isn't.
---@param path any
---@return boolean
function M.is_abs(path)
  if type(path) ~= "string" or path == "" then
    return false
  end
  local first = path:sub(1, 1)
  if first == "/" then
    return true
  end
  if not M.windows then
    return false
  end
  return first == "\\" or path:match("^%a:[/\\]") ~= nil
end

return M
