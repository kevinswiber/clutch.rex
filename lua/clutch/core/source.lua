-- Making Rex count what clutch.rex loads and does as part of the config.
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
-- So a file clutch.rex loads is compiled by that searcher (`M.load`): the second
-- `package.loaders` entry, called with `package.path` set to the file's own path for that one
-- call. A path with no `?` in it names one file, whatever the module's name. It also works
-- after the config load (a lazy plugin), where it changes nothing in the hash. Where there is
-- no such searcher, or it doesn't give a chunk, the file is compiled with `loadfile`, as before.
--
-- Files aren't all of it. Whether a plugin gets the actions and keys its spec declares, or is
-- loaded at all, depends on whether it is installed, built, and wanted (`cond`), and none of
-- that is in a file Rex reads. So the loader and the handlers record what they do for each
-- plugin (`M.did`), and at the end Rex's searcher reads a file that stands for the record
-- (`M.publish`): the hash takes in nothing but files. The file is named after the record's
-- SHA-256 and holds only that, so the loads that share a state directory (two servers, a
-- server and `rex config check`) each read their own, and nothing a spec passes to a key or a
-- setting is written to disk.
local Fs = require("clutch.core.fs")
local Sha256 = require("clutch.core.sha256")
local Util = require("clutch.core.util")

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
--- the path isn't one `package.path` can name (a `;` ends a path there and a `?` stands for the
--- module's name), the file can't be read, or it doesn't compile (the searcher raises then).
---
--- A relative path (a plugin given as `./name`) goes to the searcher as it is. Rex's searcher
--- looks it up in the working directory, where `loadfile` and `io.open` look too, so it is the
--- same file either way.
---@param file string
---@return function?
local function search(file)
  local searcher = M.searcher()
  if not searcher or file:find("[;?]") then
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

--- What this config load did for plugins, one line each (`M.did`).
---@type string[]
M._did = {}

--- How many of those lines Rex has been given (`M.publish`).
M._published = 0

--- Forget what the last config load did. `setup()` starts with this.
function M.reset()
  M._did = {}
  M._published = 0
end

--- `text` in quotes with nothing in it that ends a line or a field: a control character, a
--- quote, and a backslash are each written as `\ddd`. Two texts never come out the same.
---@param text string
---@return string
local function quote(text)
  return '"' .. text:gsub('[%c"\\]', function(c)
    return ("\\%03d"):format(c:byte())
  end) .. '"'
end

--- `value` as text that is the same whenever the value is: a table's entries in the order of
--- their keys, and a function as the word (one function can't be told from another).
---@param value any
---@param inside? table<table, boolean> the tables this value is inside of
---@return string
local function describe(value, inside)
  local kind = type(value)
  if kind == "string" then
    return quote(value)
  elseif kind == "number" or kind == "boolean" or kind == "nil" then
    return tostring(value)
  elseif kind ~= "table" then
    return kind
  end
  inside = inside or {}
  if inside[value] then
    return "..."
  end
  inside[value] = true
  local parts = {}
  for k, v in pairs(value) do
    parts[#parts + 1] = describe(k, inside) .. "=" .. describe(v, inside)
  end
  inside[value] = nil
  table.sort(parts)
  return "{" .. table.concat(parts, ",") .. "}"
end

--- Record something the config load did for a plugin that depends on more than the files Rex
--- reads: an `init` or a load that ran, a mode, a setting, an action, or a key that was
--- registered. `...` is what it was done with (a name, a key, the arguments). Call it when the
--- thing happens: the order of the lines is part of the record (`M.digest`).
---@param what string a word: `init`, `load`, `mode`, `set`, `action`, `key`
---@param plugin string the plugin's name
---@param ... any
function M.did(what, plugin, ...)
  local fields = { what, quote(plugin) }
  for i = 1, select("#", ...) do
    fields[#fields + 1] = describe((select(i, ...)))
  end
  M._did[#M._did + 1] = table.concat(fields, "\t")
end

--- Whether `M.did` recorded something that Rex hasn't been given yet.
---@return boolean
function M.pending()
  return #M._did > M._published
end

local HEADER = table.concat({
  "-- The SHA-256 of what clutch.rex did for each plugin in one load of the Rex config.",
  "--",
  "-- clutch.rex has Rex read this file while the config loads, so that the hash Rex gives the",
  "-- config changes when a load does something else for plugins: a Rex app fetches its keys",
  "-- again only when that hash changed. The file is named after the same SHA-256. Nothing runs",
  "-- it, and it is safe to delete.",
  "",
}, "\n")

--- How many times `M.publish` puts its file there for the searcher: a run that tidies the
--- directory up (`M.prune`) can remove it between this load's write and Rex's read.
M.PUBLISH_TRIES = 3

--- The SHA-256 of what `M.did` recorded so far, in the order it happened. The order is part of
--- what a load did: Rex tries the bindings of a key in the order they were registered, so two
--- plugins that bind the same key swap when a `priority` changes, with nothing else different.
---
--- A load of the same config does things in the same order: plugins start by priority and
--- name, and where the handlers walk a table with `pairs` (the lazy plugins, a plugin's modes),
--- Rex's Lua goes in the order the table was filled.
---@return string
function M.digest()
  return Sha256.hex(table.concat(M._did, "\n"))
end

--- What is in the file at `path`, or nil.
---@param path string
---@return string?
local function contents(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local text = f:read("*a")
  f:close()
  return text
end

--- Remove the records in `dir`: every file named like one. A run does this before it asks
--- Rex for a reload (`Script.reload`), so that the directory holds what the loads since then
--- did and not everything that ever happened. Never while the config loads: listing a
--- directory starts a command. A load whose record goes this way before Rex read it writes it
--- again (`M.PUBLISH_TRIES`), and one that needs it later does so at its next load.
---@param dir string
---@return integer removed
function M.prune(dir)
  local removed = 0
  for _, file in ipairs(Fs.list_files(dir, "*.lua")) do
    local name = Util.basename(file)
    -- 64 hexadecimal digits and `.lua`.
    if #name == 68 and name:match("^%x+%.lua$") and os.remove(file) then
      removed = removed + 1
    end
  end
  return removed
end

--- Give Rex what `M.did` recorded so far. The hash takes in files only, so the searcher reads
--- a file that stands for the record: `<dir>/<SHA-256 of the record>.lua`, which holds that
--- SHA-256 in a comment and nothing of the record itself.
---
--- A name says what is in its file, so no load ever changes a file another one reads: two
--- loads that did the same write the same bytes, and two that didn't write two files. The file
--- is written only when it isn't there (or says something else). Nothing is removed here.
---@param dir string
---@return boolean ok
---@return string? err why Rex's hash doesn't have the record
function M.publish(dir)
  local digest = M.digest()
  local path = Util.join(dir, digest .. ".lua")
  local text = HEADER .. "-- " .. digest .. "\n"

  for _ = 1, M.PUBLISH_TRIES do
    if contents(path) ~= text then
      -- The directory is there after the first load: only that one starts a command to make it.
      local ok, err = Fs.write_file(path, text, { parents = false })
      if not ok then
        ok, err = Fs.write_file(path, text)
      end
      -- A load that did the same may have put the file there in the meantime.
      if not ok and contents(path) ~= text then
        return false, "could not write " .. path .. ": " .. tostring(err)
      end
    end
    if M.note(path) then
      M._published = #M._did
      return true, nil
    end
  end
  return false, "Rex's module searcher did not read " .. path
end

return M
