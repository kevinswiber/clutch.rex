local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")

---@class ClutchCoreFs
local M = {}

---@param path string
---@return boolean
function M.is_dir(path)
  if type(path) ~= "string" or path == "" then
    return false
  end
  local res = Process.exec({ "/bin/test", "-d", path }, { timeout = 3 })
  return res ~= nil and res.ok
end

---@param path string
---@return boolean
function M.is_file(path)
  if type(path) ~= "string" or path == "" then
    return false
  end
  local res = Process.exec({ "/bin/test", "-f", path }, { timeout = 3 })
  return res ~= nil and res.ok
end

---@param path string
---@return boolean
function M.is_symlink(path)
  if type(path) ~= "string" or path == "" then
    return false
  end
  local res = Process.exec({ "/bin/test", "-L", path }, { timeout = 3 })
  return res ~= nil and res.ok
end

---@param path string
---@return boolean
function M.exists(path)
  if type(path) ~= "string" or path == "" then
    return false
  end
  local res = Process.exec({ "/bin/test", "-e", path }, { timeout = 3 })
  return res ~= nil and res.ok
end

--- Fast file existence check without spawning a subprocess.
--- Returns true only if `path` can be opened and read as a regular file.
---@param path string
---@return boolean
function M.fast_file_exists(path)
  local f = io.open(path, "r")
  if not f then
    return false
  end
  local ok = pcall(function()
    return f:read(0)
  end)
  f:close()
  if not ok then
    return false
  end
  -- On macOS/Linux, reading 0 bytes from a directory may succeed or return nil;
  -- check if reading 1 byte fails with EISDIR.
  local f2 = io.open(path, "r")
  if not f2 then
    return false
  end
  local data, rerr = f2:read(1)
  f2:close()
  if data == nil and rerr and tostring(rerr):lower():find("directory", 1, true) then
    return false
  end
  return true
end

--- Whether an `io.open` error means there is nothing at the path. C Lua and LuaJIT give errno
--- (ENOENT is 2); Rex's GopherLua always gives 1, with Go's lowercase message.
---@param err any
---@param code any
---@return boolean
function M.is_missing(err, code)
  if code == 2 then
    return true
  end
  local suffix = "no such file or directory"
  local msg = tostring(err or ""):lower()
  return code ~= nil and msg:sub(-#suffix) == suffix
end

--- Whether something is at `path`, telling "nothing there" apart from "there but unreadable",
--- with one `io.open` and no process (the config load can use it). Returns true for a readable
--- file; true and an error for anything else that is there (unreadable, a directory, an I/O
--- error); false when nothing is there.
---@param path string
---@return boolean present
---@return string? err set when something is there but can't be read as a file
function M.present(path)
  local f, err, code = io.open(path, "rb")
  if not f then
    if M.is_missing(err, code) then
      return false, nil
    end
    return true, tostring(err)
  end
  local data, rerr = f:read(0)
  if data == nil and rerr ~= nil then
    f:close()
    return true, path .. ": " .. tostring(rerr)
  end
  -- `read(0)` gives nil at end of file without an error; a directory fails on a real read.
  data, rerr = f:read(1)
  f:close()
  if data == nil and rerr ~= nil then
    return true, path .. ": " .. tostring(rerr)
  end
  return true, nil
end

--- Read all of `path`, or say why not. Unlike `read_file`, nothing there (`missing` true) is
--- told apart from a file that is there but can't be read in full: the bytes read are checked
--- against the file's size, so a short read is an error, not a shorter file.
---@param path string
---@return string? data
---@return string? err
---@return boolean? missing true when there is nothing at `path`
function M.read_all(path)
  local f, err, code = io.open(path, "rb")
  if not f then
    if M.is_missing(err, code) then
      return nil, tostring(err), true
    end
    return nil, tostring(err), false
  end
  local ok, data, rerr = pcall(f.read, f, "*a")
  local size = ok and data ~= nil and f:seek("end") or nil
  f:close()
  if not ok then
    return nil, path .. ": " .. tostring(data), false
  end
  if data == nil then
    return nil, path .. ": " .. tostring(rerr or "read failed"), false
  end
  if size ~= #data then
    return nil, ("%s: read %d bytes of %s"):format(path, #data, tostring(size)), false
  end
  return data, nil, false
end

---@param path string
---@return string?
---@return string?
function M.read_file(path)
  local f, err = io.open(path, "r")
  if not f then
    return nil, err
  end
  local data, rerr = f:read("*a")
  f:close()
  if data == nil then
    return nil, rerr
  end
  return data, nil
end

--- Atomically write content to path using a temp file + rename. Missing parent directories are
--- created, unless `opts.parents` is false: then a missing directory fails the write and nothing
--- is created (for files under a checkout's `.git`, which another process may have removed).
---@param path string
---@param content string
---@param opts? {parents?: boolean}
---@return boolean
---@return string?
function M.write_file(path, content, opts)
  local dir = Util.dirname(path)
  if dir ~= "" and dir ~= "." and not (opts and opts.parents == false) then
    local ok, merr = M.mkdir_p(dir)
    if not ok then
      return false, merr
    end
  end
  local tmp = path .. ".tmp." .. tostring(os.time()) .. "." .. tostring(math.random(100000, 999999))
  local f, err = io.open(tmp, "wb")
  if not f then
    return false, err
  end
  local wok, werr = f:write(content)
  local cok, cerr = f:close()
  if not wok or not cok then
    os.remove(tmp)
    return false, werr or cerr or "Failed to write file"
  end
  local rok, rerr = os.rename(tmp, path)
  if not rok then
    os.remove(tmp)
    return false, rerr
  end
  return true, nil
end

--- `M.write_file` into a directory that must already exist (see there).
---@param path string
---@param content string
---@return boolean
---@return string?
function M.write_in_dir(path, content)
  return M.write_file(path, content, { parents = false })
end

---@param path string
---@return boolean
---@return string?
function M.mkdir_p(path)
  local res, err = Process.exec({ "/bin/mkdir", "-p", path }, { timeout = 5 })
  if not res or not res.ok then
    return false, err or (res and res.stderr) or ("Failed to create directory: " .. path)
  end
  return true, nil
end

--- Create one directory, without `-p`: fails if anything (directory, file, or symlink) is
--- already at `path`, so at most one caller can create it.
---@param path string
---@return boolean
---@return string?
function M.mkdir(path)
  local res, err = Process.exec({ "/bin/mkdir", path }, { timeout = 5 })
  if not res or not res.ok then
    return false, err or (res and res.stderr) or ("Failed to create directory: " .. path)
  end
  return true, nil
end

--- Remove an empty directory. Fails, leaving it alone, if it is not empty or not a directory.
---@param path string
---@return boolean
---@return string?
function M.rmdir(path)
  local res, err = Process.exec({ "/bin/rmdir", path }, { timeout = 5 })
  if not res or not res.ok then
    return false, err or (res and res.stderr) or ("Failed to remove directory: " .. path)
  end
  return true, nil
end

--- Move directory `src` to `dest` without ever replacing something already at `dest`.
---
--- rename(2) silently replaces an empty directory (or a file), and checking first leaves a race.
--- So `dest` is claimed first with a plain `mkdir`, which fails if anything is there. Then the
--- rename replaces that empty directory, which is ours. If something was written into it in
--- between, the rename fails (ENOTEMPTY); both are left in place. `src` is never removed here.
---
--- Rex's GopherLua implements `os.rename` with Go's `os.Rename`, which refuses any existing
--- directory as the target, even an empty one. When the rename fails and our claim can still be
--- removed with `rmdir` (so it is still empty), it is removed and the rename tried once more. Go
--- checks for an existing directory itself, but a file or symlink created in that short window
--- would be replaced; under plain Lua (rename(2)) the first attempt is atomic.
---@param src string
---@param dest string
---@return boolean ok
---@return string? err
function M.rename_noreplace(src, dest)
  local ok, merr = M.mkdir(dest)
  if not ok then
    if M.exists(dest) or M.is_symlink(dest) then
      return false, dest .. " already exists; not replacing it"
    end
    return false, "Could not create " .. dest .. ": " .. tostring(merr)
  end
  local rok, rerr = os.rename(src, dest)
  if rok then
    return true, nil
  end
  -- `rmdir` fails, leaving it alone, if anything was written into the claim.
  if M.rmdir(dest) then
    rok, rerr = os.rename(src, dest)
    if rok then
      return true, nil
    end
  end
  return false, ("Could not move %s to %s: %s"):format(src, dest, tostring(rerr))
end

--- Remove a file or directory recursively with safety guards.
---@param path string
---@return boolean
---@return string?
function M.rm_rf(path)
  path = Util.norm(path)
  local home = Util.norm(Platform.home())
  if path == "" or path == "/" or path == "." or path == ".." or (home ~= "" and path == home) then
    return false, "Refusing to delete unsafe path: " .. tostring(path)
  end
  local res, err = Process.exec({ "/bin/rm", "-rf", path }, { timeout = 30 })
  if not res or not res.ok then
    return false, err or (res and res.stderr) or ("Failed to remove: " .. path)
  end
  return true, nil
end

--- Replace `to` with the directory `from` by renaming, never deleting `to` before `from` is in
--- place: an existing `to` is first renamed to `aside` (a sibling path), and renamed back if
--- moving `from` fails. On success `aside` is removed. On failure `from` is left where it was.
--- If the process dies between the two renames, `to` is missing and `aside` holds it.
---
--- `guard`, if given, runs before each rename and the removal, and raises to stop the swap (the
--- operation lock's `ensure`). Whatever it stops leaves things where they are: once `to` was
--- moved aside, `aside` stays for whoever recovers it (`Me.recover`), and nothing is renamed back.
--- `published`, if given, runs right after `from` is in place at `to`, before the guard that
--- precedes removing `aside`, so the caller learns of the swap even when that guard raises.
---@param from string
---@param to string
---@param aside string
---@param guard? fun()
---@param published? fun()
---@return boolean ok
---@return string? err
function M.swap_dir(from, to, aside, guard, published)
  guard = guard or function() end
  local had_old = M.exists(to) or M.is_symlink(to)
  if had_old then
    guard()
    local ok, err = os.rename(to, aside)
    if not ok then
      return false, "Could not move " .. to .. " aside: " .. tostring(err)
    end
  end
  guard()
  local ok, err = os.rename(from, to)
  if not ok then
    if had_old then
      guard()
      os.rename(aside, to)
    end
    return false, "Could not move " .. from .. " into place: " .. tostring(err)
  end
  if published then
    published()
  end
  if had_old then
    guard()
    M.rm_rf(aside)
  end
  return true, nil
end

--- List direct children of a directory with their entry type.
--- Uses /usr/bin/find so it works identically on macOS and Linux with any filename.
---@param dir string
---@return {name: string, path: string, type: "directory"|"file"|"link", broken?: boolean}[] `broken`: a link whose target is missing
function M.list_dir(dir)
  dir = Util.norm(dir)
  if not M.is_dir(dir) then
    return {}
  end
  local entries = {}
  local seen = {}
  local function scan(flag, kind)
    local res = Process.exec(
      { "/usr/bin/find", dir, "-mindepth", "1", "-maxdepth", "1", "-type", flag },
      { timeout = 5 }
    )
    if not res or not res.ok then
      return
    end
    for line in res.stdout:gmatch("[^\n]+") do
      local p = Util.norm(line)
      local name = Util.basename(p)
      if name ~= "" and not seen[name] then
        seen[name] = true
        entries[#entries + 1] = { name = name, path = p, type = kind }
      end
    end
  end
  -- Check links first so symlinks to dirs are tagged as links.
  scan("l", "link")
  if #entries > 0 then
    -- With -L, find follows links, so `-type l` only matches links whose target is missing
    -- (or that loop). A second process, but only when the directory has links at all.
    local broken = Process.exec(
      { "/usr/bin/find", "-L", dir, "-mindepth", "1", "-maxdepth", "1", "-type", "l" },
      { timeout = 5 }
    )
    local names = {}
    for line in ((broken and broken.stdout) or ""):gmatch("[^\n]+") do
      names[Util.basename(Util.norm(line))] = true
    end
    for _, entry in ipairs(entries) do
      if names[entry.name] then
        entry.broken = true
      end
    end
  end
  scan("d", "directory")
  scan("f", "file")
  table.sort(entries, function(a, b)
    return a.name < b.name
  end)
  return entries
end

--- List regular files matching a glob pattern (e.g. "*.lua") directly in `dir`.
---@param dir string
---@param pattern? string
---@return string[]
function M.list_files(dir, pattern)
  dir = Util.norm(dir)
  if not M.is_dir(dir) then
    return {}
  end
  local argv = { "/usr/bin/find", dir, "-mindepth", "1", "-maxdepth", "1", "-type", "f" }
  if pattern then
    argv[#argv + 1] = "-name"
    argv[#argv + 1] = pattern
  end
  local res = Process.exec(argv, { timeout = 5 })
  if not res or not res.ok then
    return {}
  end
  local files = {}
  for line in res.stdout:gmatch("[^\n]+") do
    local p = Util.norm(line)
    if p ~= "" then
      files[#files + 1] = p
    end
  end
  table.sort(files)
  return files
end

--- Discover Lua spec modules under search roots for `{ import = modname }`.
--- Matches `lazy.nvim` behavior: imports `<mod>.lua`, `<mod>/init.lua`, and `<mod>/*.lua`
--- (as well as `<mod>/<submod>/init.lua`).
---@param search_roots string[]
---@param modname string
---@return {modname: string, path: string}[]
function M.lsmod(search_roots, modname)
  local rel = modname:gsub("%.", "/")
  local results = {}
  local seen = {}

  local function add(name, path)
    if not seen[name] then
      seen[name] = true
      results[#results + 1] = { modname = name, path = path }
    end
  end

  for _, root in ipairs(search_roots) do
    root = Util.norm(root)
    local single = Util.join(root, rel .. ".lua")
    if M.fast_file_exists(single) then
      add(modname, single)
    end

    local dir = Util.join(root, rel)
    if M.is_dir(dir) then
      local init_file = Util.join(dir, "init.lua")
      if M.fast_file_exists(init_file) then
        add(modname, init_file)
      end
      for _, entry in ipairs(M.list_dir(dir)) do
        if entry.type == "file" and entry.name:sub(-4) == ".lua" and entry.name ~= "init.lua" then
          local sub = entry.name:sub(1, -5)
          add(modname .. "." .. sub, entry.path)
        elseif entry.type == "directory" or entry.type == "link" then
          local sub_init = Util.join(entry.path, "init.lua")
          if M.fast_file_exists(sub_init) then
            add(modname .. "." .. entry.name, sub_init)
          end
        end
      end
    end
  end

  table.sort(results, function(a, b)
    return a.modname < b.modname
  end)
  return results
end

return M
