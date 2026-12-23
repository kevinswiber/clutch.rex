-- Windows only. What the rest of the library does elsewhere with `/bin/test`, `mkdir`, `rm`,
-- `ln`, `find` and `flock`, done with the commands built into `cmd.exe`, which every Windows has.
--
-- Each operation is one line run as `cmd.exe /d /v:on /c <line>`. The line itself is fixed text:
-- every path and value travels in an environment variable the line names (`!A!` stands for
-- `CLUTCH_A`), for three reasons.
--
-- - Rex starts a program with the quoting a C program reads, which `cmd` reads differently, and
--   `cmd` gives `&`, `%`, `^`, `(`, `,`, `;` and `=` a meaning of their own. With `/v:on` a
--   `!NAME!` is replaced after `cmd` has read the line, so no character of a value means anything
--   to it (measured with all of those in a path; decisions.md 28).
-- - The built-in commands split what follows them at spaces, so the quotes around a path are part
--   of the variable's value (`M.operand`). A path may not hold a quote or a wildcard, which no
--   Windows file name can: either would turn one path into several for `del` and `rmdir`.
-- - There is no batch file. `cmd` reads a batch file again from the disk after each command, by
--   position, so one that is replaced while it runs goes on in the middle of the new file. A
--   self-update swaps this checkout while the lock holder and the background run are waiting.
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")

---@class ClutchCoreWin
local M = {}

--- What no Windows file name holds. The quote and the wildcards would also change what a
--- command does with the path.
local UNNAMEABLE = '[%c"*?<>|]'

--- SHA-256 of no bytes: `certutil` refuses an empty file.
local EMPTY_SHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

---@return string
function M.comspec()
  local comspec = os.getenv("ComSpec")
  return (comspec and comspec ~= "") and comspec or "cmd.exe"
end

--- `path` as a built-in command takes it: native, in quotes. Nil for what Windows can't name.
---@param path any
---@return string? operand
---@return string? err
function M.operand(path)
  if type(path) ~= "string" or path == "" or path:find(UNNAMEABLE) then
    return nil, "Not a path Windows can name: " .. tostring(path)
  end
  return '"' .. Platform.native(path) .. '"', nil
end

--- `value` as one argument of a program's command line: in quotes, with a quote escaped and the
--- backslashes before a quote doubled (the rule C programs and Go read their arguments by).
---@param value any
---@return string? arg
---@return string? err
function M.arg(value)
  local s = tostring(value)
  if s:find("[\r\n]") or s:find("\0", 1, true) then
    return nil, "An argument can't hold a line break"
  end
  return '"' .. s:gsub('(\\*)"', '%1%1\\"'):gsub("(\\+)$", "%1%1") .. '"', nil
end

---@class ClutchWinCommandOpts
---@field values? table<string, string> values that aren't paths, by name; the caller answers for what they hold
---@field extensions? boolean false runs without cmd's command extensions (`/e:off`)
---@field unicode? boolean true has the built-in commands write UTF-16 (`/u`; read it with `M.utf8`)
---@field timeout? number seconds (default 10)
---@field stdin? string

--- argv and environment for one `cmd` line (see the top of this file). `line` holds no quote
--- and names its operands as `!NAME!`; `paths` gives the ones that are paths.
---@param line string
---@param paths? table<string, string>
---@param opts? ClutchWinCommandOpts
---@return string[]? argv
---@return table<string, string>|string env the environment, or why there is no command
function M.command(line, paths, opts)
  opts = opts or {}
  local env = {}
  for name, path in pairs(paths or {}) do
    local operand, err = M.operand(path)
    if not operand then
      return nil, err or "bad path"
    end
    env["CLUTCH_" .. name] = operand
  end
  for name, value in pairs(opts.values or {}) do
    env["CLUTCH_" .. name] = value
  end
  local argv = { M.comspec(), "/d" }
  if opts.extensions == false then
    argv[#argv + 1] = "/e:off"
  end
  if opts.unicode then
    argv[#argv + 1] = "/u"
  end
  argv[#argv + 1] = "/v:on"
  argv[#argv + 1] = "/c"
  for word in line:gsub("!(%u[%u%d_]*)!", "!CLUTCH_%1!"):gmatch("%S+") do
    argv[#argv + 1] = word
  end
  return argv, env
end

--- Run one `cmd` line and wait for it.
---@param line string
---@param paths? table<string, string>
---@param opts? ClutchWinCommandOpts
---@return ClutchProcessResult?
---@return string?
function M.exec(line, paths, opts)
  opts = opts or {}
  local argv, env = M.command(line, paths, opts)
  if not argv then
    ---@cast env string
    return nil, env
  end
  ---@cast env table<string, string>
  local exec_opts = { env = env, timeout = opts.timeout or 10, stdin = opts.stdin }
  if opts.unicode then
    -- UTF-16 isn't text to Rex.
    exec_opts.text = false
  end
  return Process.exec(argv, exec_opts)
end

--- UTF-16 (little-endian, what `cmd /u` writes) as UTF-8.
---@param s string
---@return string
function M.utf8(s)
  local out, i, n = {}, 1, #s
  while i + 1 <= n do
    local cp = s:byte(i) + s:byte(i + 1) * 256
    i = i + 2
    if cp >= 0xD800 and cp < 0xDC00 and i + 1 <= n then
      local low = s:byte(i) + s:byte(i + 1) * 256
      if low >= 0xDC00 and low < 0xE000 then
        cp = 0x10000 + (cp - 0xD800) * 0x400 + (low - 0xDC00)
        i = i + 2
      end
    end
    if cp < 0x80 then
      out[#out + 1] = string.char(cp)
    elseif cp < 0x800 then
      out[#out + 1] = string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
    elseif cp < 0x10000 then
      out[#out + 1] = string.char(0xE0 + math.floor(cp / 0x1000), 0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
    else
      out[#out + 1] = string.char(
        0xF0 + math.floor(cp / 0x40000),
        0x80 + math.floor(cp / 0x1000) % 0x40,
        0x80 + math.floor(cp / 0x40) % 0x40,
        0x80 + cp % 0x40
      )
    end
  end
  return table.concat(out)
end

--- Why a command failed: what `cmd` wrote (in the console's code page, so only its ASCII is
--- kept), or `fallback`.
---@param res ClutchProcessResult?
---@param err string?
---@param fallback string
---@return string
local function failure(res, err, fallback)
  local said = res and res.stderr and res.stderr:gsub("[\128-\255]", "?"):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
  if said and said ~= "" then
    return fallback .. ": " .. said
  end
  return err and (fallback .. ": " .. err) or fallback
end

---@param path string
---@return string
local function bare(path)
  local stripped = path:gsub("[/\\]+$", "")
  return stripped
end

--- What Rex finds at `path` (`Fs.present`), to check a "nothing there" from `cmd`: `if exist` also
--- says no for a path that `cmd` can't use, one past 259 characters or on a share that can't be
--- reached. Rex opens a path of any length, and says why it can't open one.
---@param path string
---@return boolean present
---@return string? err set when something is there but can't be read as a file
local function present(path)
  -- `Fs` loads this module.
  return require("clutch.core.fs").present(path)
end

--- What `rmdir` did to `path`: it is gone only when `cmd` and Rex both find nothing there.
---@param path string
---@param res? table
---@param err? string
---@param fallback string
---@return boolean
---@return string?
local function removed(path, res, err, fallback)
  if not res or not res.ok then
    return false, failure(res, err, fallback)
  end
  if present(path) then
    return false, failure(res, "it is still there", fallback)
  end
  return true, nil
end

--- Keep the process busy for `seconds` (Lua can't sleep, and a process to do it would take as
--- long to start). Only ever for a fraction of a second, between two tries.
---@param seconds number
function M.pause(seconds)
  local stop = os.clock() + seconds
  while os.clock() < stop do
  end
end

--- The three listings of `!A!` (a directory, with its closing backslash): what `dir` marks as a
--- link, in its long form, which shows `name [target]`; then every directory and every file by
--- name. A file name can't hold `*`, so the `*x` lines only ever divide.
---
--- `DIRCMD` is cleared first: `dir` takes more options from it, and one a user set for their
--- own listings changes these (`/b` drops the link marks, so a junction reads as a directory;
--- `/s` lists what is under each directory, through junctions; `/l` changes the names' case;
--- all measured).
---
--- Each `dir` fails when it has nothing to show, which is no error here. So the last line says
--- whether the directory could be read at all: `*e ok`, `*e none` when no directory is there,
--- `*e failed` when it is there and a plain `dir` of it fails.
M.LIST = "set DIRCMD=& echo *l& dir /a:l !A! 2>nul& echo *d& dir /b /a:d !A! 2>nul& echo *f& dir /b /a:-d !A! 2>nul& "
  .. "if exist !A! (dir /a !A! >nul 2>nul && echo *e ok|| echo *e failed) else (echo *e none)"

--- Whether one of `dir`'s long lines shows `name` as a link: `<TAG>   name [target]`. The tag
--- is translated (`<JUNCTION>` is `<VERBINDUNG>` in German), so only the shape is read. Other
--- entries `dir /a:l` lists (a OneDrive placeholder, say) have no `[target]`.
---@param lines string[]
---@param name string
---@return boolean
local function shown_as_link(lines, name)
  local needle = name .. " ["
  for _, line in ipairs(lines) do
    if line:sub(-1) == "]" then
      local from = 1
      while true do
        local at = line:find(needle, from, true)
        if not at then
          break
        end
        if line:sub(1, at - 1):match(">%s+$") then
          return true
        end
        from = at + 1
      end
    end
  end
  return false
end

---@class ClutchWinEntry
---@field name string
---@field type "directory"|"file"|"link"
---@field dir boolean whether it is, or links to, a directory

--- The entries in what `M.LIST` wrote (as UTF-8). Nil, and why, unless its last line says the
--- directory was read; no entries when it says no directory is there (`none`).
---@param text string
---@return ClutchWinEntry[]?
---@return string? err
---@return boolean? none
function M.entries(text)
  local section, ending = nil, nil
  local links, entries = {}, {}
  for line in text:gmatch("[^\r\n]+") do
    if line == "*l" or line == "*d" or line == "*f" then
      section = line
    elseif line:sub(1, 3) == "*e " then
      ending = line:sub(4)
    elseif section == "*l" then
      links[#links + 1] = line
    elseif section then
      entries[#entries + 1] = { name = line, type = section == "*d" and "directory" or "file", dir = section == "*d" }
    end
  end
  if ending == "none" then
    return {}, nil, true
  end
  if ending ~= "ok" then
    return nil, ending == "failed" and "the directory can't be read" or "the listing was cut short"
  end
  if #links > 0 then
    for _, entry in ipairs(entries) do
      if shown_as_link(links, entry.name) then
        entry.type = "link"
      end
    end
  end
  return entries, nil
end

--- The entries of directory `dir`, with one process; none when no directory is there. Nil, and
--- why, when it can't be listed: that is not the same as empty, and nothing that removes or
--- replaces may take it for that. `cmd` finds no directory where the path is too long for it or a
--- share is out of reach, so that answer counts only when Rex finds none either.
---@param dir string
---@return ClutchWinEntry[]?
---@return string? err
function M.list(dir)
  dir = bare(dir)
  local res, err = M.exec(M.LIST, { A = dir .. "/" }, { unicode = true })
  if not res then
    return nil, "Could not list " .. dir .. ": " .. tostring(err)
  end
  local entries, why, none = M.entries(M.utf8(res.stdout))
  if none and Platform.kind(dir) == "directory" then
    entries, why = nil, "Windows' commands don't find it, and its path may be too long for them"
  elseif none then
    local there, unreadable = present(dir)
    if there and unreadable then
      entries, why = nil, unreadable
    end
  end
  if not entries then
    return nil, "Could not list " .. dir .. ": " .. tostring(why)
  end
  return entries, nil
end

--- What `path` itself is, read from its parent's listing (so a link is told from what it points
--- to, and a file another program holds is still seen). Nil when nothing has that name; nil and
--- why when that can't be told (the listing failed), which is never "nothing is there".
---@param path string
---@return ClutchWinEntry?
---@return string? err
function M.stat(path)
  path = bare(path)
  local parent, name = path:match("^(.*)[/\\]([^/\\]+)$")
  if not parent then
    parent, name = ".", path
  end
  if name == "" or name == "." or name == ".." then
    return nil, nil
  end
  local entries, err = M.list(parent)
  if not entries then
    return nil, err
  end
  local wanted = name:lower()
  for _, entry in ipairs(entries) do
    -- Windows compares names without regard to case.
    if entry.name:lower() == wanted then
      return entry, nil
    end
  end
  return nil, nil
end

--- Create `path` and the directories above it. Fine when it is already a directory.
---@param path string
---@return boolean
---@return string?
function M.mkdir_p(path)
  path = bare(path)
  local fallback = "Failed to create directory: " .. path
  local kind = Platform.kind(path)
  if kind == nil then
    local res, err =
      M.exec("if not exist !AD! (mkdir !A!) & if exist !AD! (exit 0) else (exit 1)", { A = path, AD = path .. "/" })
    if not res or not res.ok then
      return false, failure(res, err, fallback)
    end
    -- On a share `if exist` finds a file by its name with a slash after it too.
    kind = Platform.kind(path)
  end
  if kind == "directory" then
    return true, nil
  end
  return false, fallback .. (kind and ": a file is there" or ": what is there can't be opened as a directory")
end

--- Create the one directory `path`. Fails when anything is already there or its parent is
--- missing: without command extensions `mkdir` makes no parents, and Windows creates a
--- directory only where nothing is, so of several callers at most one succeeds.
---@param path string
---@return boolean
---@return string?
function M.mkdir(path)
  path = bare(path)
  local res, err = M.exec("mkdir !A!", { A = path }, { extensions = false })
  if not res or not res.ok then
    return false, failure(res, err, "Failed to create directory: " .. path)
  end
  return true, nil
end

--- Remove the empty directory `path`. A link to a directory is left alone (`rmdir` would
--- remove the link), as far as one look can tell: a program that puts a link there between the
--- look and the `rmdir` loses the link, never what it points to (docs/decisions.md 28).
---@param path string
---@return boolean
---@return string?
function M.rmdir(path)
  path = bare(path)
  local entry, serr = M.stat(path)
  if not entry or entry.type ~= "directory" then
    return false, "Failed to remove directory: " .. path .. ": " .. (serr or "not a directory")
  end
  local res, err = M.exec("rmdir !A!& if exist !A! (exit 1) else (exit 0)", { A = path })
  return removed(path, res, err, "Failed to remove directory: " .. path)
end

--- Remove the file, link, or directory tree at `path`. A link is removed, never what it points
--- to: `rmdir /s` doesn't go through a link inside the tree either (measured; decisions.md 28).
--- Fine when nothing is there; fails when what is there can't be told.
---
--- A file or a link goes with `os.remove`, which removes one name and never what is inside a
--- directory: under Rex it removes a file (read-only and hidden ones too), a link of any kind,
--- or an empty directory, and fails on a directory that holds anything (measured). So whatever
--- another program puts there after the look, nothing under it is lost. `del` is never used: it
--- empties a directory it is given, and a look before it leaves time for one to appear.
---@param path string
---@return boolean
---@return string?
function M.remove(path)
  path = bare(path)
  local entry, serr = M.stat(path)
  if not entry then
    if serr then
      return false, "Failed to remove: " .. path .. ": " .. serr
    end
    return true, nil
  end
  if entry.dir and entry.type ~= "link" then
    local res, err = M.exec("rmdir /s /q !A!& if exist !A! (exit 1) else (exit 0)", { A = path }, { timeout = 30 })
    return removed(path, res, err, "Failed to remove: " .. path)
  end
  local ok, err = os.remove(path)
  if not ok then
    -- Fine when another program removed it first; anything else there is a failure.
    local now, why = M.stat(path)
    if now or why then
      return false, "Failed to remove: " .. path .. ": " .. tostring(err)
    end
  end
  return true, nil
end

--- Rename `src` to `name`, a name in the same directory. The system refuses when anything has
--- that name, so nothing is ever replaced.
---@param src string
---@param name string
---@return boolean
---@return string?
function M.rename(src, name)
  local res, err = M.exec("ren !A! !B!", { A = bare(src), B = name })
  if not res or not res.ok then
    return false, failure(res, err, "Could not rename " .. src .. " to " .. name)
  end
  return true, nil
end

--- Make `dest` a second name (a hard link) for the file `src`. Fails when `dest` exists.
---@param src string
---@param dest string
---@return boolean
function M.hardlink(src, dest)
  local res = M.exec("mklink /h !B! !A! >nul", { A = src, B = dest })
  return res ~= nil and res.ok
end

--- SHA-256 of the file at `path`, with `certutil`, which ships with Windows.
---@param path string
---@return string?
function M.sha256(path)
  local tool = (os.getenv("SystemRoot") or "C:\\Windows") .. "\\System32\\certutil.exe"
  local res = Process.exec({ tool, "-hashfile", Platform.native(path), "SHA256" }, { timeout = 10 })
  if res and res.ok then
    -- The digest is the second line; older versions put a space between its bytes.
    for line in res.stdout:gmatch("[^\r\n]+") do
      local hex = line:gsub("%s", "")
      if #hex == 64 and hex:match("^%x+$") then
        return hex:lower()
      end
    end
    return nil
  end
  local f = io.open(path, "rb")
  if f then
    local size = f:seek("end")
    f:close()
    if size == 0 then
      return EMPTY_SHA256
    end
  end
  return nil
end

--- Holds the lock file `!A!`: opens it for writing, which Windows lets one program do at a
--- time while others may still read it, writes `!ID! 0` into it, says `ok 0`, and keeps it open
--- until standard input ends. When the file is taken, says `busy` and exits with 75. The whole
--- command is read before any of it runs, and it ends `cmd` from the inside, so nothing is read
--- after the wait.
M.HOLD = "2>nul 9>!A! ( >&9 echo !ID! 0& echo ok 0& more >nul& exit 0 ) & echo busy& exit 75"

--- Exits with 75 when a program holds `!A!` for writing, 0 otherwise.
M.PROBE = "2>nul 9>>!A! ( exit 0 ) & exit 75"

--- How long the worker waits for the lookup of its own PID, in seconds. It asks once per run and
--- nothing limits a run, so Windows PowerShell gets the time a cold start needs on a slow
--- machine. A run with no PID recorded is never taken for gone, so its record can stay
--- unfinished for good (decision 33). Nothing a server or a viewer waits for may use this.
M.OWN_PID_SECONDS = 30

--- What a command wrote, for a reason: without the space around it, and cut to a few lines.
---@param text? string
---@return string
local function said(text)
  local s = (text or ""):gsub("^%s+", "")
  s = s:gsub("%s+$", "")
  if #s > 400 then
    return s:sub(1, 400) .. "..."
  end
  return s
end

--- Only for run ownership, never during a config load. Invoke Windows PowerShell directly
--- with a fixed script. An absent or restricted PowerShell leaves the answer unknown.
---@param script string
---@param env? table<string, string>
---@param seconds? number how long to wait (default 5)
---@return string? answer one word, or nil when there is none
---@return string? reason why there is none
local function probe(script, env, seconds)
  local root = os.getenv("SystemRoot")
  if not root or root == "" then
    return nil, "SystemRoot is not set"
  end
  local ps = root .. "/System32/WindowsPowerShell/v1.0/powershell.exe"
  local limit = seconds or 5
  local res, err = Process.exec(
    { ps, "-NoProfile", "-NonInteractive", "-Command", script },
    { timeout = limit, env = env }
  )
  if not res then
    return nil, "Windows PowerShell did not run: " .. tostring(err)
  end
  if res.timed_out then
    return nil, ("Windows PowerShell gave no answer in %d seconds"):format(limit)
  end
  if not res.ok then
    return nil, ("Windows PowerShell failed (exit %s): %s"):format(tostring(res.code), said(res.stderr))
  end
  if (res.stderr or "") ~= "" then
    return nil, "Windows PowerShell wrote an error: " .. said(res.stderr)
  end
  local word = (res.stdout or ""):match("^%s*(%w+)%s*$")
  if not word then
    return nil, "Windows PowerShell answered: " .. said(res.stdout)
  end
  return word, nil
end

--- The immediate parent of the probe is the actual rex do process. Its detached cmd
--- launcher can exit independently, so the launcher's handle cannot identify the run.
---@return number? pid
---@return string? reason why there is none
function M.own_pid()
  local raw, why = probe(
    [[
    $ProgressPreference = 'SilentlyContinue'
    $ErrorActionPreference = 'Stop'
    (Get-CimInstance Win32_Process -Filter ('ProcessId=' + $PID)).ParentProcessId
  ]],
    nil,
    M.OWN_PID_SECONDS
  )
  if not raw then
    return nil, why
  end
  if not raw:match("^%d+$") then
    return nil, "Windows PowerShell answered: " .. raw
  end
  return tonumber(raw), nil
end

--- Only a missing process is evidence of death. An exception of any other kind, including
--- access denied, must leave a possibly live run alone. A reused PID also counts as live.
---@param pid number
---@return boolean
function M.alive(pid)
  return probe(
    [[
    $ProgressPreference = 'SilentlyContinue'
    $ErrorActionPreference = 'Stop'
    $id = [int]$env:CLUTCH_PID
    try { $null = [Diagnostics.Process]::GetProcessById($id) }
    catch [ArgumentException] { 'dead' }
  ]],
    { CLUTCH_PID = ("%d"):format(pid) }
  ) ~= "dead"
end

--- argv and environment that run `argv` with its output in `log` and, once it exits, its exit
--- status in `exitf`. Each argument has a variable of its own, quoted as a program reads it.
---@param argv string[]
---@param log string
---@param exitf string
---@return string[]? argv
---@return table<string, string>|string env the environment, or why there is no command
function M.job(argv, log, exitf)
  local words, values = {}, {}
  for i, a in ipairs(argv) do
    local quoted, err = M.arg(a)
    if not quoted then
      return nil, err or "bad argument"
    end
    values["C" .. i] = quoted
    words[#words + 1] = "!C" .. i .. "!"
  end
  local line = table.concat(words, " ") .. " >!LOG! 2>&1 <nul& >!EXIT! echo !errorlevel!"
  return M.command(line, { LOG = log, EXIT = exitf }, { values = values })
end

--- argv and environment that run `argv` about `seconds` from now, with no output. `ping` waits
--- a second between two requests; Windows has no `sleep`, and `timeout` wants a console.
---@param argv string[]
---@param seconds integer
---@return string[]? argv
---@return table<string, string>|string env the environment, or why there is no command
function M.later(argv, seconds)
  local words, values = {}, {}
  for i, a in ipairs(argv) do
    local quoted, err = M.arg(a)
    if not quoted then
      return nil, err or "bad argument"
    end
    values["C" .. i] = quoted
    words[#words + 1] = "!C" .. i .. "!"
  end
  local line = ("ping -n %d 127.0.0.1 >nul& %s >nul 2>&1 <nul"):format(seconds + 1, table.concat(words, " "))
  return M.command(line, nil, { values = values })
end

return M
