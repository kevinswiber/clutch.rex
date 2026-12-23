-- Compare the Git objects Check fetched, before releasing its temporary refs.
-- Candidate data never goes through the spec reader or the filesystem loader.
local Block = require("clutch.core.block")
local Builds = require("clutch.manage.builds")
local Config = require("clutch.core.config")
local Git = require("clutch.manage.git")
local Pane = require("clutch.pane")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")

local M = {}

local MAX_PATHS, MAX_LIST = 64, 64 * 1024
local MAX_FILES, MAX_BLOB = 6, 16 * 1024
local MAX_LINES, MAX_TEXT = 256, 32 * 1024
local REGULAR = { ["000000"] = true, ["100644"] = true, ["100755"] = true }

-- Distinguish a literal escape sequence from a hidden byte. Pane.reveal normally
-- expands tabs for display, but the difference between spaces and tabs matters here.
local function reveal(s)
  return (Pane.reveal((s:gsub("\\", "\\\\"):gsub("\t", "\\t"))))
end

function M.host()
  local bin = Process.which("hostname")
  local result = bin and Process.exec({ bin }, { timeout = 2 })
  local name = result and result.ok and Util.trim(result.stdout)
  if not name or name == "" then
    name = os.getenv("COMPUTERNAME") or os.getenv("HOSTNAME") or "local host (name unavailable)"
  end
  return reveal(name)
end

-- Only the configured source, never Git's diagnostics, a credential-bearing
-- authority, query string or fragment. Omit ambiguous URLs altogether.
function M.source(url)
  local scheme, authority, path = url:match("^([%a]+://)([^/]*)(/.*)$")
  if not scheme then
    if url:match("^git@[^:/]+:.+") then
      return reveal((url:gsub("[?#].*$", "")))
    end
    return "source hidden"
  end
  if authority:find("[?#\\]") then
    return "source hidden"
  end
  return reveal(scheme .. authority:gsub("^.*@", "") .. path:gsub("[?#].*$", ""))
end

--- Only the foreground script may ask for the command text. Never put that
--- text into an object returned by Check or recorded with a background run.
function M.build(build, show_command)
  local parts = {}
  for _, step in ipairs(Builds.steps(build)) do
    if type(step) == "function" then
      parts[#parts + 1] = "Lua function (opaque)"
    elseif type(step) == "string" then
      parts[#parts + 1] = show_command and ("shell " .. reveal(step)) or "shell command"
    elseif type(step) == "table" then
      local args = {}
      if show_command then
        for _, arg in ipairs(step) do
          if type(arg) ~= "string" then
            return "invalid build argument"
          end
          args[#args + 1] = '"' .. reveal(arg):gsub('"', '\\"') .. '"'
        end
      end
      parts[#parts + 1] = show_command and ("argv " .. table.concat(args, " ")) or "argv"
    end
  end
  return #parts > 0 and table.concat(parts, " then ") or "none"
end

-- Only ever read by object ID, never by a filename from a tree. Inspect the
-- size first and also limit and verify the actual read.
local function blob(dir, mode, oid, review)
  if mode == "000000" then
    return ""
  end
  local stat = Git.read_objects(dir, { "cat-file", "-s", oid }, false, 32)
  if review and (not stat or not stat.ok) then
    if Git.fetch_objects(review, { oid }) then
      stat = Git.read_objects(dir, { "cat-file", "-s", oid }, false, 32)
    end
  end
  local size = stat and stat.ok and not stat.truncated and tonumber(stat.stdout)
  if not size then
    return nil, "blob unavailable"
  end
  if size > MAX_BLOB then
    return nil, "file exceeds 16 KiB"
  end
  local data = Git.read_objects(dir, { "cat-file", "blob", oid }, false, MAX_BLOB)
  if not data or not data.ok or data.truncated or #data.stdout ~= size then
    return nil, "blob unavailable"
  end
  local bytes = data.stdout
  if bytes:find("\0", 1, true) or not Pane.valid_utf8(bytes) then
    return nil, "binary or non-UTF-8 file"
  end
  return bytes
end

-- Keep line terminators while comparing so a missing final LF and a CRLF
-- conversion remain visible. Use one replacement block per file, linear in
-- the two blobs even when every line differs.
local function split(text)
  local lines, pos = {}, 1
  while pos <= #text do
    local last = text:find("\n", pos, true) or #text
    lines[#lines + 1] = text:sub(pos, last)
    pos = last + 1
  end
  return lines
end

local function difference(before, after, budget)
  local a, b = split(before), split(after)
  local first, left, right = 1, #a, #b
  while first <= left and first <= right and a[first] == b[first] do
    first = first + 1
  end
  while left >= first and right >= first and a[left] == b[right] do
    left, right = left - 1, right - 1
  end
  local lines, bytes = {}, 0
  -- Keep a block whole or mark it omitted. Don't spend the next file's
  -- allowance on an earlier block that proved too large to display.
  if left + right - 2 * first + 2 > budget.lines then
    return nil, "text limit reached"
  end
  for _, side in ipairs({ { "-", a, left }, { "+", b, right } }) do
    for i = first, side[3] do
      local raw = side[2][i]
      local lf = raw:sub(-1) == "\n"
      local line = side[1] .. " " .. reveal(lf and raw:sub(1, -2) or raw)
      lines[#lines + 1] = line
      bytes = bytes + #line
      if not lf then
        lines[#lines + 1] = "\\ No newline at end of file"
        bytes = bytes + #lines[#lines]
      end
      if bytes > budget.bytes or #lines > budget.lines then
        return nil, "text limit reached"
      end
    end
  end
  budget.bytes, budget.lines = budget.bytes - bytes, budget.lines - #lines
  return { first = first, lines = lines }
end

-- Review metadata before scripts even when many scripts sort before clutch.lua.
-- A build can call arbitrary programs. Don't try to parse a shell command here.
-- `program` is the block program the spec names, which Rex runs. Its text matters as much as a
-- build file's.
local function priority(path, program)
  -- A case-insensitive checkout can open Clutch.lua as clutch.lua even on
  -- macOS. Include possible aliases on every host, preserving the Git path.
  local folded = path:lower()
  if folded == "clutch.json" or folded == "clutch.lua" or folded == "rex-plugin.lua" then
    return 1
  end
  for _, file in ipairs(Config.options.pkg.files) do
    if Util.norm(file):gsub("^%./", ""):lower() == folded then
      return 1
    end
  end
  local name = (path:match("^.*/(.*)$") or path):lower()
  if
    (program and program:lower() == folded)
    or name == "makefile"
    or name == "cmakelists.txt"
    or name == "package.json"
    or name == ".gitmodules"
    or name == "build"
    or name:match("^build%.")
    or name:match("^install%.")
  then
    return 2
  end
  if name:match("%.sh$") or name:match("%.ps1$") or name:match("%.cmd$") or name:match("%.bat$") then
    return 3
  end
  return 4
end

local function inspect(dir, entry, budget, review)
  if entry.old_mode == "160000" or entry.new_mode == "160000" then
    return nil, "submodule contents unreviewed (" .. entry.old .. " -> " .. entry.new .. ")"
  end
  if entry.old_mode == "120000" or entry.new_mode == "120000" then
    return nil, "symbolic link not followed"
  end
  if not REGULAR[entry.old_mode] or not REGULAR[entry.new_mode] then
    return nil, "unsupported file type"
  end
  if entry.old == entry.new then
    return nil, "mode change only"
  end
  if entry.priority == 4 then
    return nil, "path only"
  end
  if budget.files == 0 then
    return nil, "file limit reached"
  end
  budget.files = budget.files - 1
  local before, err = blob(dir, entry.old_mode, entry.old, review)
  if not before then
    return nil, err
  end
  local after, why = blob(dir, entry.new_mode, entry.new, review)
  if not after then
    return nil, why
  end
  if before == after then
    return nil, "empty file"
  end
  return difference(before, after, budget)
end

-- Git knows the empty tree of each object format even in a fresh clone.
-- A first review cannot rely on a previously unapproved baseline.
local EMPTY = {
  [40] = "4b825dc642cb6eb9a060e54bf8d69288fbee4904",
  [64] = "6ef19b41225c5369f1c104d45d8d85efa9b057b53b14b4b9b939dd74decc5321",
}

--- What `commit` has at `path`: the mode and object ID of a file or a symbolic link, or false for
--- neither (nothing, a directory, or a submodule). Nil and a reason when that can't be told: a
--- file system that ignores case can open another spelling of the path, and one that ignores how
--- an accent is written can do so for a path that isn't ASCII.
---@return {mode: string, oid: string}|false|nil entry
---@return "unknown"|"case"|nil reason
local function tree_entry(dir, commit, path)
  -- `ls-tree` can't ignore case. The flag undoes a GIT_LITERAL_PATHSPECS of the user's, which
  -- would make Git look for the pathspec's own text and find nothing.
  local res = Git.read_objects(dir, {
    "--no-literal-pathspecs",
    "diff-tree",
    "-r",
    "--raw",
    "-z",
    "--no-abbrev",
    "--no-renames",
    "--ignore-submodules=none",
    EMPTY[#commit],
    commit,
    "--",
    ":(icase,literal)" .. path,
  }, false, MAX_LIST)
  if not res or not res.ok or res.truncated then
    return nil, "unknown"
  end
  -- Git for macOS can compose the accents in the path it is given, so it can find another spelling.
  local ascii = not path:find("[\128-\255]")
  ---@type {mode: string, oid: string}|false
  local entry = false
  for mode, oid, name in res.stdout:gmatch("[^%z]- (%d+) %x+ (%x+) A%z([^%z]+)%z") do
    if name:sub(1, #path) ~= path then
      return nil, ascii and "case" or "unknown"
    elseif name == path and mode ~= "160000" then
      entry = { mode = mode, oid = oid }
    end
  end
  if not entry and not ascii then
    return nil, "unknown"
  end
  return entry
end

--- What the revision does to the block program at `path`, and whether it is a symbolic link
--- there. The change list can be cut short, and it never says that a file stayed as it was.
---@return string change
---@return boolean? link
local function program_change(dir, preview, path)
  local new, reason = tree_entry(dir, preview.target, path)
  if new == nil then
    return reason or "unknown"
  end
  local link = new and new.mode == "120000" or nil
  if preview.from_empty or preview.up_to_date then
    return new and "present" or "absent", link
  end
  local old, why = tree_entry(dir, preview.current, path)
  if old == nil then
    return why or "unknown", link
  elseif not new then
    return old and "removed" or "absent"
  elseif not old then
    return "added", link
  end
  return old.mode == new.mode and old.oid == new.oid and "unchanged" or "changed", link
end

local function changes(dir, preview, review, program)
  local raw = Git.read_objects(dir, {
    "diff-tree",
    "-r",
    "--raw",
    "-z",
    "--no-abbrev",
    "--no-commit-id",
    "--no-renames",
    "--no-ext-diff",
    "--no-textconv",
    "--ignore-submodules=none",
    "--no-color",
    preview.from_empty and EMPTY[#preview.target] or preview.current,
    preview.target,
    "--",
  }, false, MAX_LIST)
  if not raw or not raw.ok then
    return nil, "Could not compare the two local Git trees"
  end
  local pos, data = 1, raw.stdout
  while pos <= #data do
    local sep = data:find("\0", pos, true)
    local last = sep and data:find("\0", sep + 1, true)
    if not sep or not last then
      if raw.truncated then
        break
      end
      return nil, "Incomplete Git change list"
    end
    local old_mode, new_mode, old, new, status = data:sub(pos, sep - 1):match("^:(%d+) (%d+) (%x+) (%x+) ([ADMT])$")
    local path = data:sub(sep + 1, last - 1)
    if not status or not Git.is_full_sha(old) or not Git.is_full_sha(new) or path == "" then
      return nil, "Invalid Git change list"
    end
    preview.changes[#preview.changes + 1] = {
      path = reveal(path),
      priority = priority(path, program),
      status = status,
      old_mode = old_mode,
      new_mode = new_mode,
      old = old,
      new = new,
    }
    pos = last + 1
  end
  preview.truncated = raw.truncated or #preview.changes > MAX_PATHS
  table.sort(preview.changes, function(a, b)
    if a.priority == b.priority then
      return a.path < b.path
    end
    return a.priority < b.priority
  end)
  for i = #preview.changes, MAX_PATHS + 1, -1 do
    preview.changes[i] = nil
  end
  local budget = { files = MAX_FILES, lines = MAX_LINES, bytes = MAX_TEXT }
  for _, entry in ipairs(preview.changes) do
    entry.diff, entry.note = inspect(dir, entry, budget, review)
    if review and entry.note == "blob unavailable" then
      return nil, "A selected file is unavailable from this source. No review was recorded"
    end
    entry.priority = nil
  end
  return preview
end

---@param block? ClutchNamedBlock|false what the spec's block is, when the caller read it already
function M.review(plugin, current, target, from_empty, block)
  local preview = {
    name = plugin.name,
    host = M.host(),
    source = M.source(plugin.url),
    build = M.build(plugin.build),
    current = current,
    target = target,
    from_empty = from_empty or nil,
    changes = {},
  }
  preview.up_to_date = current == target and not from_empty or nil
  if block == nil then
    block = Block.named(plugin)
  end
  local program = block and block.program
  if block and program then
    block.change, block.link = program_change(plugin.dir, preview, program)
    block.program = reveal(program)
  end
  preview.block = block or nil
  if preview.up_to_date then
    return preview
  end
  return changes(plugin.dir, preview, plugin, program)
end

function M.compare(plugin, ns)
  local head = Git.read_objects(plugin.dir, { "rev-parse", "--verify", "HEAD^{commit}" }, false, 80)
  local current = head and head.ok and not head.truncated and Util.trim(head.stdout)
  local target, reason = Git.resolve_target(plugin, { ns = ns })
  if not target and type(plugin.commit) == "string" then
    return nil, reason
  end
  if not Git.is_full_sha(current) or not target or not Git.is_full_sha(target.commit) then
    return nil, "Could not resolve the current and proposed commits"
  end
  local preview = {
    name = plugin.name,
    host = M.host(),
    source = M.source(plugin.url),
    build = M.build(plugin.build),
    current = current,
    target = target.commit,
    changes = {},
  }
  return changes(plugin.dir, preview)
end

return M
