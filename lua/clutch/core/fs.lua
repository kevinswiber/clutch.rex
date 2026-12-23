local Native = require("clutch.core.native")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local Win = require("clutch.core.win")

-- On Windows the checks open the path (`Platform.kind`, no process) and the changes run
-- commands built into `cmd.exe` (`clutch.core.win`); everywhere else both use the system's
-- own tools, found by `Process.which` in `/bin` or `/usr/bin` (Alpine has no `/bin/test`).
-- What takes a process is first asked of the native helper (`clutch.core.native`), when there
-- is one; what takes none stays in Lua.
--
-- Rex 1.1 can answer a question itself (`rex.fs`), so on macOS and Linux the checks and listings
-- ask it before the helper. The one change it makes for us is `M.mkdir`'s directory, and only on
-- a Rex that was seen to do it exclusively (docs/decisions.md 50).

---@class ClutchCoreFs
local M = {}

--- Stands in for `rex.fs` when set: tests put their own here, or false for a Rex without it.
---@type table|false|nil
M._rex_fs = nil

--- The longest path, in bytes, that Rex is asked about. macOS takes 1023 and Linux 4095. Near those
--- limits a directory can be listed while the paths of what is in it are too long for `test`.
local REX_PATH_BYTES = 1000

--- The function of `rex.fs` that does `op`, when it can be used for `path`. Never on Windows, for a
--- relative path, which Rex refuses in `init.lua`, or for a long one (`REX_PATH_BYTES`).
---@param op "exists"|"stat"|"list"|"mkdir"
---@param path string
---@return function?
local function rex_function(op, path)
  if Platform.windows or not Platform.is_abs(path) or #path > REX_PATH_BYTES then
    return nil
  end
  local api = M._rex_fs
  if api == nil and type(rex) == "table" then
    api = rex.fs
  end
  local fn = type(api) == "table" and api[op]
  return type(fn) == "function" and fn or nil
end

--- Whether Rex finds anything at `path`, links followed: false when nothing is there (or only a link
--- whose target is gone), nil when Rex can't say.
---
--- While the config loads, Rex adds a warning to it for each call of `rex.fs` that fails, whatever we
--- do with the answer, and the user sees them all. Only `exists` never adds one. So it is asked before
--- any other, and nothing else is asked about a path where it finds nothing or can't say.
---@param path string
---@return boolean?
local function rex_finds(path)
  local exists = rex_function("exists", path)
  if not exists then
    return nil
  end
  local ran, found, err = pcall(exists, path)
  if ran and err == nil and type(found) == "boolean" then
    return found
  end
  return nil
end

--- Ask Rex about `path`. Nil when Rex can't be asked (`rex_function`), or when what it says isn't
--- an answer: the caller then asks the helper or the system's tools. False when nothing is there,
--- and only then, so that "no permission" is never taken for it.
---@param op "stat"|"list"
---@param path string
---@param opts? table Rex before 1.1.0-preview.3 ignores these without a word (`honored`)
---@return table|false|nil
local function ask_rex(op, path, opts)
  local ask = rex_function(op, path)
  local there = ask and rex_finds(path)
  if not ask or not there then
    return there
  end
  local ran, found, err = pcall(ask, path, opts)
  if not ran then
    return nil
  elseif type(found) == "table" then
    return err == nil and found or nil
  elseif found == nil and err == path .. ": not found" then
    return false
  end
  return nil
end

--- What Rex says is at `path`, links followed: its type, false when nothing is there (or only a
--- link whose target is gone), nil when it can't say (`ask_rex`).
---@param path string
---@return "file"|"directory"|"other"|false|nil
local function rex_type(path)
  local found = ask_rex("stat", path)
  if not found then
    return found
  end
  local kind = found.kind
  return (kind == "file" or kind == "directory" or kind == "other") and kind or nil
end

local REX_KINDS = { file = true, directory = true, other = true, link = true }

--- What Rex lists in `dir`, as Rex gives it. Nil when there is no `dir`, when it can't be listed, or
--- when what Rex says can't be a listing: that has entries from 1 on without a gap, each name once,
--- and a kind of `link` only on what is marked as a link. Also nil for a directory that can be read
--- but not searched. Rex lists the names there, while `test` can't look at any of them, and `find`
--- fails, or fails only when there is a directory in it: that depends on whose `find` it is. That is
--- looked at first, since a listing that fails adds a warning to a config load (`rex_finds`).
---@param dir string
---@return RexFsEntry[]?
local function rex_entries(dir)
  local found = rex_type(dir .. "/.") == "directory" and ask_rex("list", dir)
  if not found then
    return nil
  end
  local count, seen = 0, {}
  for _ in pairs(found) do
    count = count + 1
  end
  for i = 1, count do
    local entry = found[i] -- nil when a key is anything but 1 to `count`
    local name = type(entry) == "table" and entry.name
    if
      type(name) ~= "string"
      or name == ""
      or name == "."
      or name == ".."
      or name:find("[/%z]")
      or seen[name]
      or not REX_KINDS[entry.kind]
      or (entry.link ~= nil and entry.link ~= true)
      or (entry.kind == "link" and not entry.link)
    then
      return nil
    end
    seen[name] = true
  end
  return found
end

--- Whether a function of `rex.fs` does what the option we need asks for: `follow = false` for
--- `stat`, `exclusive = true` for `mkdir`. The builds before 1.1.0-preview.3 have both functions and
--- ignore both options without a word, so each function is tried where the answer is known, for its
--- own option only (docs/decisions.md 50). True or false once an answer said so, and kept: the
--- function stays the same as long as this Lua state does. Nil while none did, so it's tried again.
---@type table<function, boolean?>
local honored = {}

--- A link on macOS and on Linux. On a system where it is missing, or something else, Rex's `stat`
--- isn't trusted with links, and its listings are used.
local KNOWN_LINK = "/dev/stdin"

--- Whether Rex's `stat` can look at a link instead of following it. Told to, it says `link` for
--- one. It never says that when it follows links, so no other answer counts.
---@return boolean
local function rex_sees_links()
  local stat = rex_function("stat", KNOWN_LINK)
  if not stat then
    return false
  end
  if honored[stat] == nil then
    local found = ask_rex("stat", KNOWN_LINK, { follow = false })
    if found then
      honored[stat] = found.kind == "link"
    end
  end
  return honored[stat] == true
end

--- What Rex says is at `path` itself, without following a link there: its type, false when nothing
--- is there, nil when it can't say.
---
--- `stat` says it where anything answers, on a Rex that can look at a link (`rex_sees_links`). Where
--- nothing does, `stat` would fail and add a warning to a config load (`rex_finds`), so the listing of
--- the directory above tells a dead link from nothing. On an older Rex the listing says it all.
--- When the listing lacks the name, the filesystem may still take it for one that is spelled
--- otherwise. So that is false only where no other name in it can be what `path` leads to.
---@param path string
---@return "file"|"directory"|"other"|"link"|false|nil
local function rex_itself(path)
  local parent, name = path:match("^(.*)/([^/]+)$")
  if not parent or name == "." or name == ".." then
    return nil -- `x/`, `x/.` and `x/..` are what a link leads to, never the link
  end
  local there = rex_finds(path)
  if there == nil then
    return nil
  elseif there and rex_sees_links() then
    local found = ask_rex("stat", path, { follow = false })
    if not found then
      return found
    end
    return REX_KINDS[found.kind] and found.kind or nil
  end
  parent = parent == "" and "/" or parent
  if not there then
    local above = rex_type(parent)
    if above == nil then
      return nil
    elseif above ~= "directory" then
      return false
    end
  end
  local entries = rex_entries(parent)
  if not entries then
    return nil
  end
  local misspelled = there
  for _, entry in ipairs(entries) do
    if entry.name == name then
      return entry.link and "link" or entry.kind
    end
    misspelled = misspelled or entry.kind == "link" -- a dead link, which nothing answers for either
  end
  if misspelled then
    return nil
  end
  return false
end

--- Whether `mkdir`, Rex's own, fails for a name that is taken when it is told to. It is told to
--- create `/`: that is always there, so no Rex creates anything, and one that ignores the option
--- returns true. Neither answer adds a warning to a config load. Any other than those two says
--- nothing, and `mkdir` isn't used.
---@param mkdir function
---@return boolean
local function rex_is_exclusive(mkdir)
  if honored[mkdir] == nil then
    local ran, made, err = pcall(mkdir, "/", { exclusive = true })
    if ran and made == nil and err == "/: already exists" then
      honored[mkdir] = true
    elseif ran and made == true then
      honored[mkdir] = false
    end
  end
  return honored[mkdir] == true
end

--- Create one directory with Rex, for one caller only. Nil when Rex can't be used for it, and when
--- it says that it failed for any reason but a name that is taken: the next way then tries, and
--- gives its own reason.
---
--- Rex creates missing parents, which `M.mkdir` doesn't. So it is asked only where the parent is
--- there, and that look is the last thing before the call: a parent removed in between comes back.
---@param path string
---@return boolean? made
---@return string? err
local function rex_mkdir(path)
  local mkdir = rex_function("mkdir", path)
  local parent = path:match("^(.*)/[^/]+$")
  if not mkdir or not parent or not rex_is_exclusive(mkdir) then
    return nil, nil
  end
  if rex_type(parent == "" and "/" or parent) ~= "directory" then
    return nil, nil
  end
  local ran, made, err = pcall(mkdir, path, { exclusive = true })
  if ran and made == true and err == nil then
    return true, nil
  elseif ran and made == nil and err == path .. ": already exists" then
    return false, "Failed to create directory: " .. err
  elseif ran and made == nil and type(err) == "string" and err:sub(1, #path + 2) == path .. ": " then
    return nil, nil
  end
  -- It may have created the directory. Then that is nobody's: another try would only find it taken.
  honored[mkdir] = false
  return false, ("Failed to create directory: %s: no clear answer from Rex (%s)"):format(path, tostring(err or made))
end

local ENTRY_TYPES = { file = true, directory = true, link = true, other = true }

--- What the native helper says is at `path`: its type, or false when the helper can't say or
--- nothing is there (the same answer `test` gives for both; the code tells them apart). Nil
--- without a helper, or when what it says isn't a type.
---@param path string
---@param follow boolean whether a link at `path` is followed
---@return string|false|nil
---@return string? code with false, the protocol's code for why
local function stat_type(path, follow)
  local found, _, code = Native.call("fs.stat", path, follow and "follow" or "nofollow")
  if not found then
    return found, code
  end
  if not ENTRY_TYPES[found[1]] then
    Native.reject("what it said is at a path isn't a type")
    return nil
  end
  return found[1]
end

--- Ask the native helper to change what is at `path`.
---@param op string
---@param path string
---@param failure string what a failure starts with, as it does without the helper
---@return boolean? done nil: there is no helper to do it
---@return string? err
local function native_change(op, path, failure)
  local done, nerr = Native.call(op, path)
  if done == nil then
    return nil, nil
  elseif not done then
    return false, failure .. ": " .. tostring(nerr)
  end
  return true, nil
end

--- Whether Windows reads `path` as another one: it drops the dots and spaces a name ends in.
--- `x.` and `x` can both be there (made by WSL, say), and a command given the first one works on
--- the second.
---@param path string
---@return boolean
local function misread(path)
  if Platform.windows then
    for part in path:gmatch("[^/\\]+") do
      if part ~= "." and part ~= ".." and part:find("[. ]$") then
        return true
      end
    end
  end
  return false
end

--- Why a path that is `misread` isn't removed.
---@param path string
---@return string
local function misread_error(path)
  return ("Refusing to delete %s: Windows reads a name that ends in a dot or a space as another one"):format(path)
end

--- Whether `test -<flag> <path>` holds. Without an answer from Rex or the native helper it is run
--- with the `test` this system has (`Process.which("test")`: `/bin/test`, or `/usr/bin/test` on
--- Alpine). With no `test` at all the answer is no, as it was when `/bin/test` could not be started.
---@param flag "-d"|"-f"|"-L"|"-e"
---@param path string
---@return boolean
local function test_check(flag, path)
  local there
  if flag == "-L" then
    there = rex_itself(path)
  else
    there = rex_type(path)
  end
  if there == nil then
    there = stat_type(path, flag ~= "-L")
  end
  if there ~= nil then
    if flag == "-e" then
      return there ~= false
    end
    return there == (flag == "-d" and "directory" or flag == "-f" and "file" or "link")
  end
  local test = Process.which("test")
  if not test then
    return false
  end
  local res = Process.exec({ test, flag, path }, { timeout = 3 })
  return res ~= nil and res.ok
end

---@param path string
---@return boolean
function M.is_dir(path)
  if type(path) ~= "string" or path == "" then
    return false
  end
  if Platform.windows then
    return Platform.kind(path) == "directory"
  end
  return test_check("-d", path)
end

---@param path string
---@return boolean
function M.is_file(path)
  if type(path) ~= "string" or path == "" then
    return false
  end
  if Platform.windows then
    return Platform.kind(path) == "file"
  end
  return test_check("-f", path)
end

--- Whether `path` itself is a symbolic link. On Windows a junction counts too: it is how a
--- directory is linked there without special rights.
---@param path string
---@return boolean
---@return string? err on Windows, why that can't be told: then nothing may open, replace, or
--- remove what is at `path` as if it were no link
function M.is_symlink(path)
  if type(path) ~= "string" or path == "" then
    return false
  end
  if Platform.windows then
    local there, code = stat_type(path, false)
    if there then
      return there == "link", nil
    elseif code == "not_found" then
      return false, nil
    end
    local entry, err = Win.stat(path)
    return entry ~= nil and entry.type == "link", err
  end
  return test_check("-L", path)
end

---@param path string
---@return boolean
function M.exists(path)
  if type(path) ~= "string" or path == "" then
    return false
  end
  if Platform.windows then
    return Platform.kind(path) ~= nil
  end
  return test_check("-e", path)
end

--- Fast file existence check without spawning a subprocess.
--- Returns true only if `path` can be opened and read as a regular file.
---@param path string
---@return boolean
function M.fast_file_exists(path)
  if Platform.windows then
    return Platform.kind(path) == "file"
  end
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

--- Windows' two messages for a path that names nothing, in English. Rex asks Windows for
--- English and gets the system's language where English isn't installed, so `missing_texts`
--- also learns the two from the system itself.
local WINDOWS_MISSING = {
  "the system cannot find the file specified.",
  "the system cannot find the path specified.",
}

---@type string[]?
local missing_texts

--- What `io.open` says on this Windows for a name that isn't there, and for one under a
--- directory that isn't there: asked once, of two names next to this file that can't exist. The
--- text after the path is the system's message, in whatever language it speaks.
---@return string[]
local function windows_missing_texts()
  if missing_texts then
    return missing_texts
  end
  missing_texts = {}
  for _, text in ipairs(WINDOWS_MISSING) do
    missing_texts[#missing_texts + 1] = text
  end
  local here = debug.getinfo(1, "S").source:gsub("^@", "")
  local name = ("%s.none-%d-%d"):format(here, os.time(), math.random(100000, 999999))
  for _, path in ipairs({ name, name .. "/x" }) do
    local f, err = io.open(path, "rb")
    if f then
      f:close()
    else
      local at, to = tostring(err):find(path, 1, true)
      local text = at and tostring(err):sub(to + 1):lower() or ""
      if text:match("%a") then
        missing_texts[#missing_texts + 1] = text
      end
    end
  end
  return missing_texts
end

--- Whether an `io.open` error means there is nothing at the path. C Lua and LuaJIT give errno
--- (ENOENT is 2); Rex's GopherLua always gives 1, with Go's lowercase message, or on Windows
--- with the system's own (`windows_missing_texts`).
---@param err any
---@param code any
---@return boolean
function M.is_missing(err, code)
  if code == 2 then
    return true
  end
  if code == nil then
    return false
  end
  local msg = tostring(err or ""):lower()
  local suffix = "no such file or directory"
  if msg:sub(-#suffix) == suffix then
    return true
  end
  if Platform.windows then
    for _, text in ipairs(windows_missing_texts()) do
      if msg:sub(-#text) == text then
        return true
      end
    end
  end
  return false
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
---@param max_bytes? integer read at most this many bytes plus one to detect overflow
---@return string? data
---@return string? err
---@return boolean? missing true when there is nothing at `path`
function M.read_all(path, max_bytes)
  local f, err, code = io.open(path, "rb")
  if not f then
    if M.is_missing(err, code) then
      return nil, tostring(err), true
    end
    return nil, tostring(err), false
  end
  local ok, data, rerr = pcall(f.read, f, max_bytes and max_bytes + 1 or "*a")
  if max_bytes and ok and data == nil and not rerr then
    data = "" -- a counted read at EOF
  end
  local size = ok and data ~= nil and f:seek("end") or nil
  f:close()
  if not ok then
    return nil, path .. ": " .. tostring(data), false
  end
  if data == nil then
    return nil, path .. ": " .. tostring(rerr or "read failed"), false
  end
  if max_bytes and (#data > max_bytes or (size and size > max_bytes)) then
    return nil, ("%s exceeds %d bytes"):format(path, max_bytes), false
  end
  if size ~= #data then
    return nil, ("%s: read %d bytes of %s"):format(path, #data, tostring(size)), false
  end
  return data, nil, false
end

--- Read all of `path` when that is at most `max` bytes, or say why not. Takes no more memory
--- than the file had bytes when it was opened, and one: that one says that the file grew.
---@param path string
---@param max integer
---@return string? data
---@return string? err
function M.read_at_most(path, max)
  local f, err = io.open(path, "rb")
  if not f then
    return nil, tostring(err)
  end
  local ok, data, rerr = pcall(function()
    local size, serr = f:seek("end")
    if not size or size > max then
      return nil, serr or size .. " bytes"
    end
    local at, aerr = f:seek("set")
    if not at then
      return nil, aerr
    end
    local data, rerr = f:read(size + 1)
    if data == nil and rerr == nil and size == 0 then
      data = ""
    end
    if data ~= nil and #data ~= size then
      return nil, ("read %d bytes of %d"):format(#data, size)
    end
    return data, rerr
  end)
  f:close()
  if not ok or data == nil then
    return nil, path .. ": " .. tostring(not ok and data or rerr or "read failed")
  end
  return data, nil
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

--- How often a rename that failed on Windows is tried again, and the seconds between two tries.
M.RENAME_TRIES, M.RENAME_PAUSE = 10, 0.05

--- `os.rename`. On Windows a rename fails while another program has the file open, or a file
--- under the directory: a reader for the instant it reads, a virus scanner for the instant it
--- looks at a new clone. So a rename that fails there is tried again for half a second, unless
--- it can't succeed (nothing at `src`, or a directory at `dest`, which is never replaced).
---
--- `guard`, if given, runs before each further try and raises to stop it (the operation lock's
--- `ensure`): the caller checked before the first try, and half a second is long enough to
--- lose the lock in.
---@param src string
---@param dest string
---@param guard? fun()
---@return boolean? ok
---@return string? err
function M.rename(src, dest, guard)
  local ok, err = os.rename(src, dest)
  if ok or not Platform.windows then
    return ok, err
  end
  for _ = 1, M.RENAME_TRIES do
    if Platform.kind(src) == nil or Platform.kind(dest) == "directory" then
      break
    end
    Win.pause(M.RENAME_PAUSE)
    if guard then
      guard()
    end
    ok, err = os.rename(src, dest)
    if ok then
      return true, nil
    end
  end
  return ok, err
end

--- Atomically write content to path using a temp file + rename. Missing parent directories are
--- created, unless `opts.parents` is false: then a missing directory fails the write and nothing
--- is created (for files under a checkout's `.git`, which another process may have removed).
---
--- `opts.guard` is the rename's (`M.rename`): a file an operation rewrites under its lock (the
--- lockfile, the build records, the shell approvals and loaders) passes the lock's `ensure`, so
--- a rename that Windows makes it try again can't land after the lock went to another
--- operation, over what that one wrote. When the guard raises, the temp file is removed and the
--- error goes on to the caller.
---@param path string
---@param content string
---@param opts? {parents?: boolean, guard?: fun()}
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
  local ran, rok, rerr = pcall(M.rename, tmp, path, opts and opts.guard)
  if not ran then
    os.remove(tmp)
    error(rok, 0)
  end
  if not rok then
    os.remove(tmp)
    return false, rerr
  end
  return true, nil
end

--- `M.write_file` into a directory that must already exist (see there), with its `guard`.
---@param path string
---@param content string
---@param guard? fun()
---@return boolean
---@return string?
function M.write_in_dir(path, content, guard)
  return M.write_file(path, content, { parents = false, guard = guard })
end

---@param path string
---@return boolean
---@return string?
function M.mkdir_p(path)
  local made, nerr = native_change("fs.mkdirs", path, "Failed to create directory")
  if made ~= nil then
    return made, nerr
  end
  if Platform.windows then
    return Win.mkdir_p(path)
  end
  local mkdir = Process.which("mkdir")
  if not mkdir then
    return false, "Could not find mkdir to create directory: " .. path
  end
  local res, err = Process.exec({ mkdir, "-p", path }, { timeout = 5 })
  if not res or not res.ok then
    return false, err or (res and res.stderr) or ("Failed to create directory: " .. path)
  end
  return true, nil
end

--- Where GNU's `mkdir` is on a system whose own `mkdir` is the uutils one: Ubuntu, since 25.10,
--- installs GNU's tools next to them under a `gnu` prefix.
M.GNU_MKDIR = { "/usr/bin/gnumkdir", "/bin/gnumkdir" }

--- Perl's `mkdir` is the system call and nothing else.
local PERL_MKDIR = 'mkdir($ARGV[0]) or do { print STDERR "mkdir: cannot create directory $ARGV[0]: $!\n"; exit 1 }'

--- Why `M.mkdir` creates nothing on a system with no `mkdir` it can trust.
M.NO_MKDIR = "This system's mkdir (uutils coreutils) can tell two callers at once that each of them "
  .. "created the same directory. clutch.rex needs GNU mkdir (`gnumkdir`, from the gnu-coreutils "
  .. "package) or perl to create a directory that is its own; install one of them."

--- Why it creates nothing while it can't find out which `mkdir` the system has.
M.UNKNOWN_MKDIR = "Could not find out which mkdir this system has (`mkdir --version` did not "
  .. "say), and there is no GNU mkdir (`gnumkdir`) or perl to use in its place."

---@type string[]|false|nil the command `M.mkdir` runs (false: there is none to trust); kept once known
local mkdir_command

--- Which `mkdir` the system has: "uutils", "system" for one known to be exclusive, or nil when
--- its answer doesn't say. Nothing is created either way. Known, each as measured:
---
---   GNU       exit 0     mkdir (GNU coreutils) 9.7
---   uutils    exit 0     mkdir (uutils coreutils) 0.10.0
---   macOS     exit 64    mkdir: illegal option -- -            usage: mkdir [-pv] [-m mode] ...
---   BusyBox   exit 1     mkdir: unrecognized option: version   BusyBox v1.38.0 ... Usage: mkdir ...
---
--- (the other BSDs answer like macOS, some with "unknown option"). Anything else has not said
--- which one it is, and is not taken for one that can be trusted: a command that couldn't be
--- started, ran out of time, or ended without a word, and also one that printed something else
--- (the loader's complaint about a missing library, an older uutils' bare `mkdir 0.0.27`).
---@param mkdir string the system's `mkdir` (`Process.which("mkdir")`)
---@return "uutils"|"system"|nil
local function which_mkdir(mkdir)
  local res = Process.exec({ mkdir, "--version" }, { timeout = 3 })
  if not res or res.timed_out then
    return nil
  end
  local said = (res.stdout or "") .. (res.stderr or "")
  local lower = said:lower()
  if lower:find("uutils", 1, true) then
    return "uutils"
  end
  if res.code == 0 then
    return said:find("mkdir (GNU coreutils)", 1, true) and "system" or nil
  end
  -- The option was refused, by a mkdir that names itself in how it refuses.
  if not lower:find("usage: mkdir", 1, true) then
    return nil
  end
  if
    lower:find("illegal option", 1, true)
    or lower:find("unknown option", 1, true)
    or said:find("BusyBox", 1, true)
  then
    return "system"
  end
  return nil
end

--- A `mkdir` that is exclusive on any system: GNU's under its other name, else perl's.
---@return string[]?
local function other_mkdir()
  for _, gnu in ipairs(M.GNU_MKDIR) do
    if M.fast_file_exists(gnu) then
      return { gnu }
    end
  end
  local perl = Process.which("perl")
  return perl and { perl, "-e", PERL_MKDIR } or nil
end

--- The command that creates one directory and fails when anything already has its name; the
--- path follows it. That is the system's `mkdir` (`Process.which("mkdir")`), except where it
--- is the uutils one (Ubuntu since 25.10). That one looks whether the path exists, then
--- creates it, and reports success when the creation failed over a directory, so of two
--- callers at once both can be told they made it (measured; docs/decisions.md 29). There
--- GNU's `mkdir` does it, or perl's.
---
--- The system's `mkdir` is used only once it has said it is another one. The answer is kept,
--- so that is one process per Lua state; while there is no answer, GNU's or perl's is used
--- and the next call asks again.
---@return string[]? argv
---@return string? err
function M.mkdir_command()
  if mkdir_command == nil then
    local mkdir = Process.which("mkdir")
    local which = mkdir and which_mkdir(mkdir) or nil
    if which == "system" then
      mkdir_command = { mkdir }
    elseif which == "uutils" then
      mkdir_command = other_mkdir() or false
    else
      local other = other_mkdir()
      if not other then
        return nil, M.UNKNOWN_MKDIR
      end
      return other, nil
    end
  end
  if not mkdir_command then
    return nil, M.NO_MKDIR
  end
  return mkdir_command, nil
end

--- Forget which command `M.mkdir_command` found, so the next call looks again (tests).
function M.forget_mkdir()
  mkdir_command = nil
end

--- Create one directory, without `-p`: fails if anything (directory, file, or symlink) is
--- already at `path`, so at most one caller can create it. Never run `mkdir` for that anywhere
--- else: not every system's `mkdir` keeps the promise (`M.mkdir_command`).
---
--- Nor does every `rex.fs.mkdir`: before 1.1.0-preview.3 it returns true for a directory that is
--- already there, whatever it is told. So `rex_mkdir` finds out first (docs/decisions.md 50).
---
--- It fails without a parent too. With Rex that is a look beforehand, and a parent that another
--- process removes in the few microseconds after it is made again. With `opts.parents` false Rex
--- isn't asked, so nothing is: for a directory under a checkout's `.git` (see `M.write_file`).
---@param path string
---@param opts? {parents?: boolean}
---@return boolean
---@return string?
function M.mkdir(path, opts)
  local made, nerr
  if not (opts and opts.parents == false) then
    made, nerr = rex_mkdir(path)
  end
  if made == nil then
    made, nerr = native_change("fs.mkdir", path, "Failed to create directory")
  end
  if made ~= nil then
    return made, nerr
  end
  if Platform.windows then
    return Win.mkdir(path)
  end
  local command, cerr = M.mkdir_command()
  if not command then
    return false, cerr
  end
  local argv = {}
  for i, word in ipairs(command) do
    argv[i] = word
  end
  argv[#argv + 1] = path
  local res, err = Process.exec(argv, { timeout = 5 })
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
  if misread(path) then
    return false, misread_error(path)
  end
  local removed, nerr = native_change("fs.rmdir", path, "Failed to remove directory")
  if removed ~= nil then
    return removed, nerr
  end
  if Platform.windows then
    return Win.rmdir(path)
  end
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
---
--- On Windows none of that is needed when `dest` is in `src`'s directory, as it is for every
--- move the library makes: the system's own rename refuses a name that is taken (`Win.rename`).
--- It is tried again for a moment when it fails with nothing at `dest` (see `M.rename`).
---
--- With a native helper it is one system call that refuses a name that is taken, on every
--- system; the steps above are for a filesystem that has no such call. On Windows that too is
--- tried again for a moment.
---
--- `guard`, if given, runs before every try after the first and raises to stop it (the
--- operation lock's `ensure`; the caller checked before the first).
---
--- `unknown` says that the helper stopped before it answered: `src` may have moved or not, and
--- what has either name now can't tell which, so neither is the caller's to change.
---@param src string
---@param dest string
---@param guard? fun()
---@return boolean ok
---@return string? err
---@return boolean? unknown
function M.rename_noreplace(src, dest, guard)
  local tries = Platform.windows and M.RENAME_TRIES or 0
  for try = 0, tries do
    if try > 0 then
      Win.pause(M.RENAME_PAUSE)
      if guard then
        guard()
      end
    end
    local moved, nerr, code = Native.call("fs.rename", src, dest, "noreplace")
    if moved then
      return true, nil
    elseif moved == nil then
      break
    elseif code == "exists" then
      return false, dest .. " already exists; not replacing it"
    elseif try == tries or (code ~= "busy" and code ~= "permission") then
      -- Only those two say that nothing moved and that it may go better in a moment.
      return false, ("Could not move %s to %s: %s"):format(src, dest, tostring(nerr)), code == "lost"
    end
  end
  if Platform.windows and Util.dirname(src) == Util.dirname(dest) then
    local ok, err
    for try = 0, M.RENAME_TRIES do
      if try > 0 then
        Win.pause(M.RENAME_PAUSE)
        if guard then
          guard()
        end
      end
      ok, err = Win.rename(src, Util.basename(dest))
      if ok then
        return true, nil
      end
      local there, unknown = Win.stat(dest)
      if there then
        return false, dest .. " already exists; not replacing it"
      end
      if unknown or Platform.kind(src) == nil then
        break
      end
    end
    return false, ("Could not move %s to %s: %s"):format(src, dest, tostring(err))
  end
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
    if guard then
      guard()
    end
    rok, rerr = os.rename(src, dest)
    if rok then
      return true, nil
    end
  end
  return false, ("Could not move %s to %s: %s"):format(src, dest, tostring(rerr))
end

--- Make `dest` a second name (a hard link) for the file `src`. Fails when `dest` exists. The
--- link may be there after a failure all the same, when what made it stopped before it said so.
---@param src string
---@param dest string
---@return boolean
function M.hardlink(src, dest)
  local linked = Native.call("fs.link", src, dest)
  if linked ~= nil then
    return linked ~= false
  end
  if Platform.windows then
    return Win.hardlink(src, dest)
  end
  -- `link` makes the name it is given, and so does BusyBox's `ln` with `-T`, for a system whose
  -- BusyBox has no `link`. A plain `ln` would put the link inside a directory of that name.
  local link = Process.which("link")
  local res = Process.exec(link and { link, src, dest } or { "/bin/ln", "-T", src, dest }, { timeout = 5 })
  return res ~= nil and res.ok == true
end

--- `path` with its `.` and `..` parts taken out by name alone, for comparing only: a link in
--- the path can make the real directory another one, so nothing is removed by this form.
---@param path string
---@return string
local function without_dots(path)
  if not path:find("/%.") then
    return path
  end
  local parts = {}
  for part in (path .. "/"):gmatch("([^/]*)/") do
    local last = parts[#parts]
    if part == "." then
      -- names the directory before it
    elseif part == ".." and #parts > 1 and last ~= ".." and last ~= "" then
      parts[#parts] = nil
    elseif part == ".." and #parts == 1 and last ~= "" and last ~= ".." and not last:match("^%a:$") then
      parts[1] = "."
    else
      parts[#parts + 1] = part
    end
  end
  return Util.norm(table.concat(parts, "/"))
end

--- Whether `path` is one `M.rm_rf` never removes: nothing, the root, the directory it is run
--- in or the one above, the home directory, and on Windows a whole drive, a share, and the home
--- directory in other letter case (Windows compares names without regard to case).
---@param path string
---@return boolean
local function unsafe_to_remove(path)
  local home = Util.norm(Platform.home())
  if path == "" or path == "/" or path == "." or path == ".." or (home ~= "" and path == home) then
    return true
  end
  if Platform.windows then
    return path:match("^%a:/?$") ~= nil
      or path:match("^//[^/]+/?[^/]*$") ~= nil
      or (home ~= "" and path:lower() == home:lower())
  end
  return false
end

--- Remove a file or directory recursively with safety guards. The guards go by name, as the
--- path is written and with its `.` and `..` parts taken out: they stop a mistake in a path the
--- library built, not a path that reaches the same directory through a link or another name.
---@param path string
---@return boolean
---@return string?
function M.rm_rf(path)
  path = Util.norm(path)
  if unsafe_to_remove(path) or unsafe_to_remove(without_dots(path)) then
    return false, "Refusing to delete unsafe path: " .. tostring(path)
  end
  if misread(path) then
    return false, misread_error(path)
  end
  local removed, nerr = native_change("fs.remove", path, "Failed to remove")
  if removed ~= nil then
    return removed, nerr
  end
  if Platform.windows then
    return Win.remove(path)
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
--- Nothing moves when it can't be told whether something is at `to`.
--- If the process dies between the two renames, `to` is missing and `aside` holds it.
---
--- `guard`, if given, runs before each rename (and before each further try of one, see
--- `M.rename`) and the removal, and raises to stop the swap (the operation lock's `ensure`). Whatever it stops leaves things where they are: once `to` was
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
  local had_old, unknown = M.exists(to), nil
  if not had_old then
    had_old, unknown = M.is_symlink(to)
  end
  if unknown then
    return false, "Could not move " .. from .. " into place: " .. unknown
  end
  if had_old then
    guard()
    local ok, err = M.rename(to, aside, guard)
    if not ok then
      return false, "Could not move " .. to .. " aside: " .. tostring(err)
    end
  end
  guard()
  local ok, err = M.rename(from, to, guard)
  if not ok then
    if had_old then
      guard()
      M.rename(aside, to, guard)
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

---@class ClutchFsEntry
---@field name string
---@field path string
---@field type "directory"|"file"|"link"
---@field broken? boolean a link whose target is missing

--- What a link may lead to.
local TARGETS = { file = true, directory = true, link = true, other = true, missing = true, unknown = true }

--- Whether these three can describe something in a directory. A name that is empty, `..` or has a
--- separator in it would make a path to somewhere else.
---@param name string
---@param kind string
---@param target string?
---@return boolean
local function is_entry(name, kind, target)
  return name ~= ""
    and name ~= "."
    and name ~= ".."
    and not name:find(Platform.windows and "[/\\%z]" or "[/%z]")
    and ENTRY_TYPES[kind] == true
    and (kind == "link" and TARGETS[target] == true or kind ~= "link" and target == "")
end

--- Whether a path made from an entry's name leads to that entry. The library's paths hold no
--- backslash (`Util.norm`), and Windows reads a name that ends in a dot or a space as another
--- one (`misread`). A listing leaves such names out, so nobody acts on the wrong thing.
---@param name string
---@return boolean
local function reachable(name)
  return not name:find("\\", 1, true) and not misread(name)
end

--- What the native helper lists in `dir`, by name; nothing when it can't be listed, and nil
--- without a helper, or when what it says can't be a listing.
---@param dir string
---@return ClutchFsEntry[]?
local function native_list(dir)
  -- `find` doesn't go through a link it is given, so without a helper nothing is in one; `dir`
  -- does on Windows.
  local found = Native.call("fs.list", dir, Platform.windows and "follow" or "nofollow")
  if not found then
    return found == false and {} or nil
  end
  -- The whole answer first: paths are made from these names, and some are removed.
  for i = 1, #found, 3 do
    if not is_entry(found[i], found[i + 1], found[i + 2]) then
      Native.reject("what it listed isn't a directory's entries")
      return nil
    end
  end
  local entries = {}
  for i = 1, #found, 3 do
    local name, kind = found[i], found[i + 1]
    -- What is neither file, directory nor link is left out, as it is by `find`.
    if kind ~= "other" and reachable(name) then
      entries[#entries + 1] = {
        name = name,
        path = Util.join(dir, name),
        type = kind,
        broken = found[i + 2] == "missing" or nil,
      }
    end
  end
  table.sort(entries, function(a, b)
    return a.name < b.name
  end)
  return entries
end

--- What Rex lists in `dir` (which `Util.norm` made), by name and exactly as `find` would have it.
--- Nil when Rex can't say, and when there is a name in it that comes out of the lines `find` prints
--- as something else, so that the caller asks as it does without `rex.fs`: one with a newline is two
--- lines, and one with a backslash is a path to somewhere else after `Util.norm`.
---@param dir string
---@param links? boolean whether to find out which links are broken (one question for each that may be)
---@return ClutchFsEntry[]?
local function rex_list(dir, links)
  -- `find` doesn't go through a link it is given, and Rex does. Callers delete what is listed, so
  -- the names must be from `dir` itself: it is no link before Rex lists it, and still none after.
  local itself = rex_itself(dir)
  if itself == "link" then
    return {}
  elseif itself ~= "directory" or dir:find("\n", 1, true) then
    return nil
  end
  local found = rex_entries(dir)
  if not found or rex_itself(dir) ~= "directory" then
    return nil
  end
  local entries = {}
  for _, entry in ipairs(found) do
    local name = entry.name
    if name:find("[\n\\]") then
      return nil
    end
    local path = Util.join(dir, name)
    local broken
    if links and entry.kind == "link" then
      -- The target is gone, can't be reached, or leads back here. Which of the last two `find`
      -- calls broken also depends on whose `find` it is.
      if rex_type(path) ~= false then
        return nil
      end
      broken = true
    end
    -- What is neither file, directory nor link is left out, as it is by `find`.
    if entry.link or entry.kind ~= "other" then
      entries[#entries + 1] = { name = name, path = path, type = entry.link and "link" or entry.kind, broken = broken }
    end
  end
  table.sort(entries, function(a, b)
    return a.name < b.name
  end)
  return entries
end

--- A glob with `*` and `?` as a Lua pattern.
---@param glob string
---@return string
local function glob_pattern(glob)
  return "^" .. glob:gsub("[%^%$%(%)%%%.%[%]%+%-]", "%%%0"):gsub("%*", ".*"):gsub("%?", ".") .. "$"
end

--- List direct children of a directory with their entry type.
--- Without an answer from Rex or the native helper it uses /usr/bin/find, so it works identically
--- on macOS and Linux with any filename.
--- On Windows a name that a path can't lead to (`reachable`) is left out, here and in
--- `M.list_files`.
---@param dir string
---@return ClutchFsEntry[]
function M.list_dir(dir)
  dir = Util.norm(dir)
  local listed = rex_list(dir, true) or native_list(dir)
  if listed then
    return listed
  end
  if not M.is_dir(dir) then
    return {}
  end
  local entries = {}
  if Platform.windows then
    for _, found in ipairs(Win.list(dir) or {}) do
      if reachable(found.name) then
        local entry = { name = found.name, path = Util.join(dir, found.name), type = found.type }
        if found.type == "link" and Platform.kind(entry.path) == nil then
          entry.broken = true
        end
        entries[#entries + 1] = entry
      end
    end
    table.sort(entries, function(a, b)
      return a.name < b.name
    end)
    return entries
  end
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

--- List regular files matching a glob pattern (`*` and `?`, e.g. "*.lua") directly in `dir`.
---@param dir string
---@param pattern? string
---@return string[]
function M.list_files(dir, pattern)
  dir = Util.norm(dir)
  -- What `*` matches is the same everywhere. What `?` does with a letter of several bytes depends on
  -- the locale `find` runs in, and only `find` knows `[a-z]`.
  local plain = not (pattern and pattern:find("[?%[\\]"))
  local listed = plain and rex_list(dir) or native_list(dir)
  if listed then
    local match = pattern and glob_pattern(Platform.fold(pattern))
    local files = {}
    for _, entry in ipairs(listed) do
      if entry.type == "file" and (not match or Platform.fold(entry.name):match(match)) then
        files[#files + 1] = entry.path
      end
    end
    table.sort(files)
    return files
  end
  if not M.is_dir(dir) then
    return {}
  end
  if Platform.windows then
    -- The glob as a Lua pattern, matched without regard to case as Windows matches names.
    local match = pattern and glob_pattern(pattern:lower())
    local files = {}
    for _, entry in ipairs(Win.list(dir) or {}) do
      if entry.type == "file" and reachable(entry.name) and (not match or entry.name:lower():match(match)) then
        files[#files + 1] = Util.join(dir, entry.name)
      end
    end
    table.sort(files)
    return files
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
