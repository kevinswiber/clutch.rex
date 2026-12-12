-- Compiling the Lua files clutch.rex loads, so that Rex counts them as part of the config.
--
-- Rex gives every load of the config a hash and sends it to its clients with each reload (the
-- `keymap_changed` event). A client keeps the keymap it has while the hash stays the same. The
-- hash covers the config file and the modules Rex's own module searcher reads for `require`,
-- which looks only where `package.path` says. A file compiled with `loadfile`, `dofile`, or
-- `loadstring`, or found by another `package.loaders` entry, isn't in it. clutch.rex finds
-- plugin modules with its own entry and reads spec files by their paths, so a reload after an
-- install, an update, or an edit to a spec had the hash of the load before it, and the Rex app
-- kept its old keys until the config was reloaded from the app (docs/decisions.md 31).
--
-- So a file clutch.rex loads is compiled by that searcher: the second `package.loaders` entry,
-- called with `package.path` set to the file's own path for that one call. A path with no `?`
-- in it names one file, whatever the module's name. It also works after the config load (a
-- lazy plugin), where it changes nothing in the hash. Where there is no such searcher, or it
-- doesn't give a chunk, the file is compiled with `loadfile`, as before.
local Platform = require("clutch.core.platform")

---@class ClutchCoreSource
local M = {}

--- The host's searcher for Lua files: the second `package.loaders` entry (`package.searchers`
--- from Lua 5.2), which finds a module through `package.path`. Under Rex it is Rex's own.
--- clutch.rex's entry goes in after it (`Loader.install_package_loader`).
---@return (fun(name: string): any)?
function M.searcher()
  -- `package.searchers` on Lua 5.2+, where `package.loaders` is gone.
  ---@diagnostic disable-next-line: deprecated
  local loaders = package.loaders or package.searchers
  local found = type(loaders) == "table" and loaders[2] or nil
  return type(found) == "function" and found or nil
end

--- `file` compiled by the host's searcher, or nil when it gave no chunk: there is no searcher,
--- the path isn't one `package.path` can name (a `;` ends a path there, a `?` stands for the
--- module's name, and a relative one may be looked up somewhere else), the file can't be read,
--- or it doesn't compile (the searcher raises then).
---@param file string
---@return function?
local function search(file)
  local searcher = M.searcher()
  if not searcher or not Platform.is_abs(file) or file:find("[;?]") then
    return nil
  end
  local saved = package.path
  package.path = file
  -- The name only shows in the searcher's own messages; the path has no `?` to put it in.
  local ok, chunk = pcall(searcher, file)
  package.path = saved
  return ok and type(chunk) == "function" and chunk or nil
end

--- Compile the Lua file `file`, like `loadfile(file)`: the chunk, or nil and the reason. The
--- chunk is named as `loadfile` names it, and isn't run.
---@param file string
---@return function? chunk
---@return string? err
function M.load(file)
  local chunk = search(file)
  if chunk then
    return chunk
  end
  -- No chunk from the searcher: `loadfile` gives the reason, or the chunk when the searcher
  -- wasn't one to ask.
  return loadfile(file)
end

--- Have Rex count `file` as part of the config without taking the chunk: for a file that has
--- to be compiled another way (a plugin's metadata file, from the bytes that were checked).
--- The file is compiled and never run.
---@param file string
---@return boolean noted whether the searcher read it
function M.note(file)
  return search(file) ~= nil
end

return M
