local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Oplock = require("clutch.manage.oplock")
local Me = require("clutch.manage.me")
local Util = require("clutch.core.util")

---@class ClutchManageLock
local M = {}

--- A lockfile entry as read: use it only once `M.check_entry` accepts it.
---@class ClutchLockEntry
---@field commit string
---@field branch? string
---@field url? string
---@field invalid? string what the entry was when it wasn't an object
---@field null_field? string a member that was `null`

---@type table<string, ClutchLockEntry>
M.lock = {}
M._loaded = false

--- Stands for JSON `null` while the lockfile is read, so `"name": null` or `"branch": null`
--- isn't taken for an absent key.
local NULL = setmetatable({}, {
  __tostring = function()
    return "null"
  end,
})

--- For each entry as read: the table put in `M.lock`, and the entry's JSON text exactly as it is in
--- the file. An entry `check_entry` rejects is written back as that text (see `M.update`).
---@type table<string, {entry: table, raw: string?}>
M._read = {}

function M.reset()
  M.lock = {}
  M._read = {}
  M._loaded = false
  M._read_error = nil
end

---@return table<string, ClutchLockEntry>
function M.load()
  if M._loaded then
    return M.lock
  end
  M.lock = {}
  M._read = {}
  M._loaded = true
  local content, read_err, missing = Fs.read_all(Config.options.lockfile)
  if not content and not missing then
    M._read_error = read_err
  end
  if content and Util.trim(content) ~= "" then
    local raw = {}
    local decoded, err = Util.json_decode(content, { null = NULL, members = raw })
    if type(decoded) == "table" and decoded ~= NULL then
      -- An entry that isn't an object becomes one with no commit, which every reader handles
      -- and `check_entry` rejects, naming what it was. A member that is `null` is dropped from
      -- the entry, which remembers it in `null_field` for `check_entry` to reject.
      for name, value in pairs(decoded) do
        local entry
        if value == NULL then
          entry = { invalid = "null" }
        elseif type(value) ~= "table" then
          entry = { invalid = type(value) }
        else
          entry = {}
          for k, v in pairs(value) do
            if v == NULL then
              entry.null_field = entry.null_field or k
            else
              entry[k] = v
            end
          end
        end
        M.lock[name] = entry
        M._read[name] = { entry = entry, raw = raw[name] }
      end
    else
      M._read_error = "Failed to parse lockfile " .. Config.options.lockfile .. ": " .. tostring(err)
      Util.log("warn", M._read_error)
    end
  end
  return M.lock
end

---@param plugin string|table
---@return ClutchLockEntry?
function M.get(plugin)
  M.load()
  local name = type(plugin) == "string" and plugin or plugin.name
  return M.lock[name]
end

--- Whether the lockfile entry for `name` can be used: an object whose `commit` is a full SHA
--- and whose `branch` and `url`, when present, are strings. Install and restore check every
--- entry they find with this before doing anything with it, and fail the plugin when it isn't.
---@param name string
---@param entry any
---@return boolean ok
---@return string? err
function M.check_entry(name, entry)
  local function bad(why)
    return false, ("The lockfile entry for %s %s (fix or remove it in %s)"):format(name, why, Config.options.lockfile)
  end
  if type(entry) ~= "table" or entry.invalid then
    return bad("is not an object (it is a " .. tostring(type(entry) == "table" and entry.invalid or type(entry)) .. ")")
  end
  if entry.null_field then
    return bad(("has a %s that is null"):format(tostring(entry.null_field)))
  end
  if not Git.is_full_sha(entry.commit) then
    return bad("has no full commit SHA: " .. tostring(entry.commit))
  end
  for _, field in ipairs({ "branch", "url" }) do
    if entry[field] ~= nil and type(entry[field]) ~= "string" then
      return bad(("has a %s that is not a string"):format(field))
    end
  end
  return true, nil
end

--- Whether the entry for `name` is still the one read from the file and `check_entry` rejects it.
---@param name string
---@return boolean
local function rejected_as_read(name)
  local read = M._read[name]
  return read ~= nil and M.lock[name] == read.entry and not M.check_entry(name, read.entry)
end

--- When the lockfile's entry for `name` is one `check_entry` rejects (still as read from the
--- file), the reason; else nil. An update that doesn't name the plugin leaves such a plugin alone.
---@param name string
---@return string?
function M.rejected(name)
  M.load()
  if not rejected_as_read(name) then
    return nil
  end
  local _, err = M.check_entry(name, M._read[name].entry)
  return err
end

--- Rewrite `clutch-lock.json` deterministically (matching lazy.nvim's clean diff-friendly format).
---
--- An entry read from the file that `check_entry` rejects is kept as it was written, even for an
--- installed plugin (or clutch.rex), so an operation that has nothing to do with it doesn't turn it
--- into a valid pin of whatever is checked out. It is replaced only for the plugins in
--- `opts.repair`: those an update that named them just brought to their latest commit. Editing
--- the lockfile by hand fixes it too, and removing the plugin from the spec drops it.
---
--- The third result lists the names whose entry this write changed (added, removed, or now
--- pinning another commit or URL), so the caller can note what a config load under
--- `strict_lockfile` reads differently (review 9). Empty when nothing was written.
---@param opts? {repair?: table<string, boolean>}
---@return boolean ok
---@return string? err
---@return string[] changed
local function update(opts)
  local repair = opts and opts.repair or {}
  Oplock.ensure()
  M.load()

  -- What each entry pins before this write, to tell which ones it changes.
  local function pins(entry)
    if type(entry) ~= "table" then
      return tostring(entry)
    end
    return tostring(entry.commit) .. " " .. tostring(entry.branch) .. " " .. tostring(entry.url)
  end
  local before = {}
  for name, entry in pairs(M.lock) do
    before[name] = pins(entry)
  end

  -- A checkout may have been respelled. Only a fresh read of the same pin
  -- under its new spelling can replace the old one while metadata is incomplete.
  local Spec = require("clutch.core.spec")
  Spec.check_metadata()
  local refreshed = {}
  local pending_source = {}
  local has_managed = false
  for _, plugin in pairs(Config.plugins) do
    if not plugin._.is_local and not plugin.virtual and M.lock[plugin.name] then
      has_managed = true
    end
    if
      not plugin._.is_local
      and not plugin.virtual
      and plugin._.installed
      and not (rejected_as_read(plugin.name) and not repair[plugin.name])
      and Git.is_repo(plugin.dir)
    then
      -- A source change can fail before or after HEAD moves. Until origin
      -- matches the spec, even a later Clean cannot safely refresh this pin.
      -- Never infer the new source from the spec when origin is missing.
      local origin = Git.get_origin(plugin.dir)
      if origin and origin ~= plugin.url then
        -- A user's url.*.insteadOf can expand the URL in `remote get-url`.
        origin = Git.get_origin(plugin.dir, true)
      end
      pending_source[plugin.name] = not origin or origin ~= plugin.url
      local info = not pending_source[plugin.name] and Git.info(plugin.dir)
      if info and info.commit then
        has_managed = true
        M.lock[plugin.name] = {
          branch = info.branch or Git.get_branch(plugin),
          commit = info.commit,
          url = origin,
        }
        refreshed[Spec.fold_name(plugin.name)] = M.lock[plugin.name]
      end
    end
  end

  -- Preserve disabled and ignored optional plugin entries; drop removed plugins. clutch.rex's
  -- own entry stays too: a development checkout (see below) keeps the one from the bootstrap copy.
  -- A configured remote plugin keeps its entry until the loop above reads a replacement commit
  -- from its checkout: one that isn't installed (its install failed, or its directory was
  -- removed) or whose directory isn't a readable repository (say, an empty directory) keeps its
  -- pin, so the next install or restore still gets the locked commit.
  -- So does the entry of a declaration ignored because its name differs from another plugin's
  -- only in letter case (`Spec.refused`): it is still in the user's spec, and its checkout is kept.
  for name in pairs(M.lock) do
    local is_disabled = Config.disabled and Config.disabled[name] ~= nil
    local is_ignored = Config.spec and Config.spec.ignore_installed and Config.spec.ignore_installed[name] ~= nil
    local is_refused = Config.spec and Config.spec.refused and Config.spec.refused[name] ~= nil
    local plugin = Config.plugins[name]
    local is_remote = plugin ~= nil and not plugin._.is_local and not plugin.virtual
    -- Clean and every writer of the lockfile need the same complete dependency list.
    -- Keep unclaimed pins until the spec can be read again. Repairs of known plugins still work.
    if not is_disabled and not is_ignored and not is_refused and not is_remote and name ~= Me.NAME then
      local replacement = refreshed[Spec.fold_name(name)]
      local old = M.lock[name]
      local respelled = replacement
        and replacement.commit == old.commit
        and replacement.url == old.url
        and replacement.branch == old.branch
        and not rejected_as_read(name)
      if plugin or not (Config.spec and Config.spec.incomplete_metadata) or respelled then
        M.lock[name] = nil
      end
    end
  end

  -- clutch.rex records its own commit when it lives in the plugin root, like lazy.nvim does.
  local me = Me.get()
  if me and Me.in_place(me) and not (rejected_as_read(me.name) and not repair[me.name]) then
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
    return true, nil, {}
  end

  local changed = {}
  for name, entry in pairs(M.lock) do
    if before[name] ~= pins(entry) then
      changed[#changed + 1] = name
    end
  end
  for name in pairs(before) do
    if M.lock[name] == nil then
      changed[#changed + 1] = name
    end
  end
  table.sort(changed)

  local names = Util.tbl_keys(M.lock)
  table.sort(names)

  local lines = { "{" }
  for i, name in ipairs(names) do
    -- An unusable entry that is kept (see above) is written back as it was read, so it stays
    -- unusable until the user fixes it, rather than becoming a valid pin of something else.
    local entry = M.lock[name]
    local comma = i < #names and "," or ""
    local read = M._read[name]
    local raw = read and read.entry == entry and (pending_source[name] or rejected_as_read(name)) and read.raw
    local url = type(entry.url) == "string" and string.format(', "url": %s', Util.json_encode(entry.url)) or ""
    if raw then
      lines[#lines + 1] = string.format("  %s: %s%s", Util.json_encode(name), raw, comma)
    else
      lines[#lines + 1] = string.format(
        '  %s: { "branch": %s, "commit": %s%s }%s',
        Util.json_encode(name),
        Util.json_encode(type(entry.branch) == "string" and entry.branch or "main"),
        Util.json_encode(type(entry.commit) == "string" and entry.commit or ""),
        url,
        comma
      )
    end
  end
  lines[#lines + 1] = "}\n"

  Oplock.ensure()
  local ok, err = Fs.write_file(Config.options.lockfile, table.concat(lines, "\n"), { guard = Oplock.ensure })
  -- The write is atomic (a rename): when it fails, nothing changed.
  return ok, err, ok and changed or {}
end

--- See `update` above. The entries in memory change only when the file does: the update works
--- on a copy, which becomes `M.lock` once the write succeeded. After a failed write, or an
--- error raised on the way (the operation lock lost), `M.lock` still matches the file, so a
--- retry in the same Lua state compares against what is on disk (review 10).
---@param opts? {repair?: table<string, boolean>}
---@return boolean ok
---@return string? err
---@return string[] changed
function M.update(opts)
  M.load()
  if M._read_error then
    return false, M._read_error, {}
  end
  local saved = M.lock
  local copy = {}
  for name, entry in pairs(saved) do
    copy[name] = entry
  end
  M.lock = copy
  local done, ok, err, changed = pcall(update, opts)
  if not done then
    M.lock = saved
    error(ok, 0)
  end
  if not ok then
    M.lock = saved
  end
  return ok, err, changed
end

return M
