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

--- Whether `path` is a relative path and nothing else. On Windows a colon makes it something
--- else: `C:x` is relative to drive C's own working directory, and `a:b` names a stream of the
--- file `a`.
---@param path any
---@return boolean
function M.is_plain_rel(path)
  if type(path) ~= "string" or path == "" or M.is_abs(path) then
    return false
  end
  return not (M.windows and path:find(":", 1, true) ~= nil)
end

--- `path` in the form two paths are compared in: as it is, except on Windows, where a drive's
--- letter and every name come in either case (`c:\users` is `C:\Users`), so there in lower case.
--- For paths only. Plugin names are compared without regard to case on every system
--- (`clutch.core.spec`'s `fold_name`), and whether a directory is a plugin's is asked of the
--- filesystem.
---@param path string
---@return string
function M.fold(path)
  return M.windows and path:lower() or path
end

--- `path` the way Windows' own commands take it: with backslashes (they read a forward slash
--- as the start of an option). The library's own paths use forward slashes on every system,
--- which Rex and git accept on Windows too.
---@param path string
---@return string
function M.native(path)
  return (path:gsub("/", "\\"))
end

--- What is at `path`: "directory", "file", or nil when nothing is there (or nothing that can
--- be opened: a link whose target is gone, a file another program holds for itself). One
--- `io.open` and no process, so the config load can use it. Rex's `io.open` opens a directory
--- as it does a file, and only reading it fails. Used on Windows, which has no `/bin/test`.
---@param path string
---@return "directory"|"file"|nil
function M.kind(path)
  if type(path) ~= "string" or path == "" then
    return nil
  end
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local data, err = f:read(1)
  f:close()
  if data == nil and err ~= nil then
    return "directory"
  end
  return "file"
end

return M
