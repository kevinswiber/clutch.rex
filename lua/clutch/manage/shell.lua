local Approval = require("clutch.manage.approval")
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Native = require("clutch.core.native")
local Oplock = require("clutch.manage.oplock")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local Win = require("clutch.core.win")

---@class ClutchManageShell
local M = {}

---@alias ClutchShellName "zsh"|"bash"|"fish"|"powershell"

---@type ClutchShellName[]
M.SHELLS = { "zsh", "bash", "fish", "powershell" }

local function extension(sh)
  return sh == "powershell" and "ps1" or sh
end

---@return string
function M.loader_dir()
  return Util.join(Config.options.root, "shell")
end

---@return string
function M.trust_path()
  return Util.join(Config.options.state_dir, "shell-trust.json")
end

--- Where `M.review` keeps what it needs: one record per plugin, and the copies it hashes.
---@return string
function M.reviewed_dir()
  return Util.join(Config.options.state_dir, "shell-reviewed")
end

--- Where `M.review` records what it showed of `plugin_name`'s hooks. Plugin names are validated
--- (`Spec.validate_name`) and never start with `.`, so a record can't leave the directory or be
--- taken for one of its `.tmp-*` directories.
---@param plugin_name string
---@return string
function M.reviewed_path(plugin_name)
  return Util.join(M.reviewed_dir(), plugin_name .. ".json")
end

--- Characters that mean nothing special to zsh, bash, or fish, bare or inside double quotes.
local PLAIN_PATH = "^[%w%._%-/+:@,=]+$"

--- The line that makes `sh` load its hooks, for its startup file: it sources the loader where
--- this configuration writes it (`M.loader_path`), so it is right for any `root`. A loader
--- for zsh, bash or fish under the home directory is written with `$HOME`, so the line works on another machine with
--- the same layout; any other path is written out, quoted for `sh` when it needs it.
---@param sh ClutchShellName
---@return string
function M.snippet(sh)
  local path = Util.norm(M.loader_path(sh))
  if sh == "powershell" then
    -- Keep the profile line ASCII even for a profile read in the local code page
    -- by Windows PowerShell 5.1. Curly quotes are string delimiters in PowerShell.
    local quoted = path:gsub("'", "''")
    if quoted:find("[^ -~]") then
      quoted = quoted:gsub("[%%\128-\255%c]", function(c)
        return ("%%%02X"):format(c:byte())
      end)
      return ". ([Uri]::UnescapeDataString('" .. quoted .. "'))"
    end
    return ". '" .. quoted .. "'"
  end
  local home = Util.norm(Platform.home())
  if home ~= "" and home ~= "/" and path:sub(1, #home + 1) == home .. "/" then
    local rest = path:sub(#home + 1)
    if rest:find(PLAIN_PATH) then
      return 'source "$HOME' .. rest .. '"'
    end
  end
  if path:find(PLAIN_PATH) then
    return "source " .. path
  end
  if sh == "fish" then
    -- In fish's single quotes a backslash escapes a quote (and itself, but a normalized path
    -- has none).
    return "source '" .. path:gsub("'", "\\'") .. "'"
  end
  -- In a POSIX shell's single quotes nothing is special: a quote ends them, `\'` is one, and
  -- they start again.
  return "source '" .. path:gsub("'", "'\\''") .. "'"
end

---@param shell_name ClutchShellName
---@return string
function M.loader_path(shell_name)
  return Util.join(M.loader_dir(), "init." .. extension(shell_name))
end

--- SHA-256 of `content`, in hex, from the native helper; nil without one or when it fails
--- (hashing the same bytes with a tool instead changes nothing).
---@param content string
---@return string?
local function native_sha256(content)
  local answer = Native.call("hash.sha256", content)
  local hash = answer and answer[1]
  return hash and #hash == 64 and hash:match("^%x+$") and hash:lower() or nil
end

--- SHA-256 of the file at `path`, in hex, from the native helper or whichever tool the system
--- has (`shasum`, `sha256sum`; on Windows `certutil`).
---@param path string
---@return string?
function M.sha256(path)
  if Native.has("hash.sha256") then
    -- One too long to send, or that can't be read in one piece, is left to the tool.
    local content = Fs.read_at_most(path, Native.MAX_REQUEST)
    local hash = content and native_sha256(content)
    if hash then
      return hash
    end
  end
  if Platform.windows then
    return Win.sha256(path)
  end
  local shasum = Process.which("shasum")
  if shasum then
    local res = Process.exec({ shasum, "-a", "256", path }, { timeout = 5 })
    if res and res.ok then
      local hash = res.stdout:match("^([%da-fA-F]+)")
      if hash and #hash == 64 then
        return hash:lower()
      end
    end
  end
  local sha256sum = Process.which("sha256sum")
  if sha256sum then
    local res = Process.exec({ sha256sum, path }, { timeout = 5 })
    if res and res.ok then
      local hash = res.stdout:match("^([%da-fA-F]+)")
      if hash and #hash == 64 then
        return hash:lower()
      end
    end
  end
  return nil
end

local function is_safe_rel_path(rel)
  if type(rel) ~= "string" or rel == "" then
    return false
  end
  -- No control characters: a newline in a hook path must never reach a generated loader.
  if not Platform.is_plain_rel(rel) or rel:sub(1, 1) == "~" or rel:find("\\", 1, true) or rel:find("%c") then
    return false
  end
  for seg in rel:gmatch("[^/]+") do
    if seg == ".." then
      return false
    end
  end
  return true
end

local function rel_from_dir(dir, abs_path)
  local prefix = Util.norm(dir) .. "/"
  local norm_abs = Util.norm(abs_path)
  if norm_abs:sub(1, #prefix) == prefix then
    return norm_abs:sub(#prefix + 1)
  end
  return nil
end

---@param plugin table
---@param sh ClutchShellName
---@return boolean|nil true opts into updates, false disables, nil requires approval
local function spec_shell_pref(plugin, sh)
  local pref = plugin.shell
  if type(pref) == "table" then
    pref = pref[sh]
  end
  -- A live path would follow the checkout after approval or revocation.
  -- In review mode use the normal independent digest and snapshot policy.
  if pref == true and Approval.required(plugin) then
    return nil
  end
  if type(pref) == "boolean" then
    return pref
  end
  return nil
end

local function hook_comment(plugin, rel)
  return "# plugin: " .. M.label(plugin) .. " (" .. M.label(rel) .. ")"
end

--- Discover shell hook files inside an installed plugin directory.
---@param plugin table
---@param previous? table previously approved hooks, for status and loader sync only
---@return table<ClutchShellName, {rel: string, path: string}[]>
function M.discover(plugin, previous)
  local found = { zsh = {}, bash = {}, fish = {}, powershell = {} }
  if not plugin or not plugin.dir or plugin.virtual or not plugin._.installed then
    return found
  end

  local seen = { zsh = {}, bash = {}, fish = {}, powershell = {} }
  local function add(sh, rel, abs_path)
    if not is_safe_rel_path(rel) then
      return
    end
    abs_path = Util.norm(abs_path)
    if not seen[sh][rel] and Fs.fast_file_exists(abs_path) then
      seen[sh][rel] = true
      found[sh][#found[sh] + 1] = { rel = rel, path = abs_path }
    end
  end

  -- 1. Explicit declarations from sandboxed `clutch.lua` metadata (if any).
  if type(plugin._.pkg_shell) == "table" then
    for _, sh in ipairs(M.SHELLS) do
      local rel = plugin._.pkg_shell[sh]
      if type(rel) == "string" and is_safe_rel_path(rel) then
        add(sh, rel, Util.join(plugin.dir, rel))
      end
    end
  end

  -- A rejected manifest cannot supply paths. Keep only previously active
  -- approvals eligible for the normal digest and snapshot checks. Never turn
  -- an old approval into a direct checkout read via shell = true, or offer
  -- a recovered path for a new approval.
  if plugin._.pkg_unavailable and type(previous) == "table" then
    for _, sh in ipairs(M.SHELLS) do
      if spec_shell_pref(plugin, sh) == nil and type(previous[sh]) == "table" then
        local loader = Fs.read_file(M.loader_path(sh)) or ""
        for rel, digest in pairs(previous[sh]) do
          if
            is_safe_rel_path(rel)
            and type(digest) == "string"
            and #digest == 64
            and digest:match("^%x+$")
            and loader:find(hook_comment(plugin.name, rel) .. "\n", 1, true)
            and Fs.fast_file_exists(Util.join(M.hooks_dir(), digest .. "." .. extension(sh)))
          then
            add(sh, rel, Util.join(plugin.dir, rel))
          end
        end
      end
    end
  end

  -- 2. Standard directory conventions.
  if Fs.is_dir(Util.join(plugin.dir, "shell")) then
    local conventions = {
      zsh = { { dir = Util.join(plugin.dir, "shell", "zsh"), pat = "*.zsh" } },
      bash = { { dir = Util.join(plugin.dir, "shell", "bash"), pat = "*.bash" } },
      powershell = { { dir = Util.join(plugin.dir, "shell", "powershell"), pat = "*.ps1" } },
      fish = {
        { dir = Util.join(plugin.dir, "shell", "fish", "conf.d"), pat = "*.fish" },
        { dir = Util.join(plugin.dir, "shell", "fish"), pat = "*.fish" },
      },
    }
    for _, sh in ipairs(M.SHELLS) do
      for _, rule in ipairs(conventions[sh]) do
        for _, abs_path in ipairs(Fs.list_files(rule.dir, rule.pat)) do
          local rel = rel_from_dir(plugin.dir, abs_path)
          if rel then
            add(sh, rel, abs_path)
          end
        end
      end
    end
  end
  for _, sh in ipairs(M.SHELLS) do
    table.sort(found[sh], function(a, b)
      return a.rel < b.rel
    end)
  end

  return found
end

---@return table
function M.load_trust()
  local content = Fs.read_file(M.trust_path())
  if content and Util.trim(content) ~= "" then
    local decoded = Util.json_decode(content)
    if type(decoded) == "table" then
      return decoded
    end
  end
  return {}
end

---@param trust table
---@return boolean ok
---@return string? err
function M.save_trust(trust)
  local encoded, err = Util.json_encode(trust, { indent = true })
  if not encoded then
    return false, err or "Failed to encode shell trust store"
  end
  Oplock.ensure()
  return Fs.write_file(M.trust_path(), encoded .. "\n", { guard = Oplock.ensure })
end

--- A hook's state: what `shell` in the spec says (`pref`), else how the approved digest
--- (`stored`) compares with the hook's (`digest`). Only two digests that were both computed and
--- differ show drift; a hook that couldn't be hashed is an I/O error, not a changed hook.
---@param pref boolean?
---@param stored any
---@param digest string?
---@return "disabled"|"enabled"|"pending"|"error"|"approved"|"changed"
local function hook_state(pref, stored, digest)
  if pref == false then
    return "disabled"
  elseif pref == true then
    return "enabled"
  elseif not stored then
    return "pending"
  elseif not digest then
    return "error"
  end
  return stored == digest and "approved" or "changed"
end

local BOM = "\239\187\191"

-- Review reads UTF-8. Windows PowerShell 5.1 reads unmarked scripts in the system
-- code page, where a continuation byte can become a closing quote.
---@param text string
---@return string? reason
local function encoding_error(text)
  if not text:find("[\128-\255]") then
    return nil
  end
  if text:sub(1, 3) ~= BOM then
    return "non-ASCII text without a UTF-8 BOM. Windows PowerShell reads it in the system code page"
  end
  if not require("clutch.pane").valid_utf8(text) then
    return "invalid UTF-8 after the UTF-8 BOM"
  end
  return nil
end

--- Compute shell hook status across all configured plugins.
---@param opts? ClutchPluginSelection
---@return table
function M.status(opts)
  local wanted = nil
  if opts and opts.plugins then
    wanted = {}
    if type(opts.plugins) == "string" then
      wanted[opts.plugins] = true
    elseif type(opts.plugins) == "table" then
      -- A list here; LuaLS doesn't narrow a field by its type() check.
      ---@diagnostic disable-next-line: param-type-mismatch
      for _, n in ipairs(opts.plugins) do
        wanted[n] = true
      end
    end
  end

  local trust = M.load_trust()
  local plugins = {}
  local pending = {}
  local changed = {}
  local errors = {}

  local names = Util.tbl_keys(Config.plugins)
  table.sort(names)

  for _, name in ipairs(names) do
    if not wanted or wanted[name] then
      local plugin = Config.plugins[name]
      if plugin._.installed and plugin._.cond ~= false then
        local discovered = M.discover(plugin, trust[name])
        local has_any = false
        local shells_out = {}
        local plugin_pending = {}
        local plugin_changed = {}

        for _, sh in ipairs(M.SHELLS) do
          local hooks = discovered[sh]
          if #hooks > 0 then
            has_any = true
            local pref = spec_shell_pref(plugin, sh)
            local trusted_sh = trust[name] and trust[name][sh] or {}
            local hook_entries = {}

            for _, h in ipairs(hooks) do
              local digest = M.sha256(h.path)
              local state = hook_state(pref, trusted_sh[h.rel], digest)
              local herr
              if sh == "powershell" and (state == "approved" or state == "enabled") then
                local text = Fs.read_all(h.path)
                herr = text and encoding_error(text)
                if not text or not digest then
                  state = "error"
                elseif herr then
                  state = "changed"
                end
              end
              if state == "pending" then
                plugin_pending[#plugin_pending + 1] = sh
              elseif state == "error" then
                herr = "could not compute the SHA-256 of " .. h.path
                errors[#errors + 1] = { name = name, shell = sh, rel = h.rel, error = herr }
              elseif state == "changed" then
                plugin_changed[#plugin_changed + 1] = sh
              end
              hook_entries[#hook_entries + 1] = {
                rel = h.rel,
                path = h.path,
                sha256 = digest,
                state = state,
                error = herr,
              }
            end
            shells_out[sh] = hook_entries
          end
        end

        if has_any then
          plugins[#plugins + 1] = {
            name = name,
            shells = shells_out,
            pending = plugin_pending,
            changed = plugin_changed,
          }
          if #plugin_pending > 0 then
            pending[#pending + 1] = { name = name, shells = plugin_pending, entries = shells_out }
          end
          if #plugin_changed > 0 then
            changed[#changed + 1] = { name = name, shells = plugin_changed, entries = shells_out }
          end
        end
      end
    end
  end

  local loaders, snippets = {}, {}
  for _, sh in ipairs(M.SHELLS) do
    loaders[sh], snippets[sh] = M.loader_path(sh), M.snippet(sh)
  end
  return {
    loader_dir = M.loader_dir(),
    loaders = loaders,
    snippets = snippets,
    plugins = plugins,
    pending = pending,
    changed = changed,
    -- Approved hooks whose digest couldn't be computed: their state is unknown.
    errors = errors,
  }
end

--- The most lines of one hook `M.review` returns.
M.REVIEW_LINES = 400

--- Plugins whose last review in this Lua state couldn't be recorded, and why. An approval of
--- such a plugin is refused: what was last shown is not what the record on disk says, if there
--- is one, and a copy kept here is no substitute for it (another Lua state may have recorded a
--- later review since). The next review that is recorded clears it.
---@type table<string, string>
local unrecorded = {}

--- What `M.review` last showed of `plugin_name`'s hooks: `shell:rel` to the SHA-256 of the text
--- shown, or `""` for a hook whose text or digest it couldn't get (no text has that digest). An
--- empty table is a review that found no hooks.
---
--- Nothing when the plugin's hooks were never reviewed. Nothing and why when they were and the
--- record can't be relied on: the last review here couldn't be recorded, or the record is there
--- and can't be read or isn't one. That is not the same: `approve_unlocked` approves in the
--- first case and refuses in the second.
---@param plugin_name string
---@return table<string, string>? hooks
---@return string? err
local function load_reviewed(plugin_name)
  if unrecorded[plugin_name] then
    return nil, "the last time they were read it couldn't be recorded: " .. unrecorded[plugin_name]
  end
  local path = M.reviewed_path(plugin_name)
  local content, err, missing = Fs.read_all(path)
  if not content then
    if missing then
      return nil, nil
    end
    return nil, tostring(err)
  end
  local decoded = Util.json_decode(content)
  if type(decoded) ~= "table" or decoded.version ~= 1 or type(decoded.hooks) ~= "table" then
    return nil, path .. " is not a record of reviewed hooks"
  end
  local hooks = {}
  for key, digest in pairs(decoded.hooks) do
    if type(key) ~= "string" or type(digest) ~= "string" then
      return nil, path .. " is not a record of reviewed hooks"
    end
    hooks[key] = digest
  end
  return hooks, nil
end

--- Record what a review showed of `plugin_name`'s hooks, in place of what an earlier one did.
--- One file per plugin, replaced whole (written beside it, then renamed): reviews of different
--- plugins never touch each other's record, and of two reviews of one plugin the later record
--- stands, complete. A review that found no hooks is recorded too, as an empty set: only a
--- plugin that was never reviewed has no record. When the record can't be saved, approvals of
--- the plugin are refused here until one is (`unrecorded`).
---@param plugin_name string
---@param hooks table<string, string>
---@return boolean ok
---@return string? err
local function save_reviewed(plugin_name, hooks)
  local encoded, err = Util.json_encode({ version = 1, hooks = hooks }, { indent = true })
  local ok = false
  if encoded then
    ok, err = Fs.write_file(M.reviewed_path(plugin_name), encoded .. "\n")
  end
  unrecorded[plugin_name] = not ok and tostring(err or "could not encode it") or nil
  return ok, unrecorded[plugin_name]
end

--- Remove the private directories in `dir` that a review that died left behind: a name carries
--- the time it was made, so one that another review is using right now stays.
---@param dir string
local function sweep_scratch(dir)
  local now = os.time()
  for _, entry in ipairs(Fs.list_dir(dir)) do
    local at = entry.type == "directory" and tonumber(entry.name:match("^%.tmp%-(%d+)%-%d+$"))
    if at and now - at > 3600 then
      Fs.rm_rf(entry.path)
    end
  end
end

--- A private directory for the copies a review hashes, made with `mkdir` (which fails if
--- anything is there), after the old ones are swept.
---@return string? dir
---@return string? err
local function reserve_scratch()
  local dir = M.reviewed_dir()
  local made, merr = Fs.mkdir_p(dir)
  if not made then
    return nil, tostring(merr)
  end
  sweep_scratch(dir)
  local err
  for _ = 1, 5 do
    local candidate = Util.join(dir, (".tmp-%d-%d"):format(os.time(), math.random(100000, 999999)))
    local ok
    ok, err = Fs.mkdir(candidate)
    if ok then
      return candidate, nil
    end
  end
  return nil, ("could not reserve a directory in %s: %s"):format(dir, tostring(err))
end

--- The SHA-256 of `content` itself: the native helper's, or that of a private copy that holds
--- exactly these bytes. Hashing the file they were read from would give the digest of whatever
--- is there by then.
---@param content string
---@param place fun(): string?, string? the path for the copy, or why there is none
---@return string? digest
---@return string? err
local function digest_of(content, place)
  local hash = native_sha256(content)
  if hash then
    return hash, nil
  end
  local copy, why = place()
  if not copy then
    return nil, why
  end
  local f, oerr = io.open(copy, "wb")
  if not f then
    return nil, tostring(oerr)
  end
  local wrote, werr = f:write(content)
  local closed, cerr = f:close()
  if not wrote or not closed then
    return nil, tostring(werr or cerr)
  end
  if Fs.read_all(copy) ~= content then
    return nil, "the copy to hash doesn't hold what was read"
  end
  local digest = M.sha256(copy)
  if not digest then
    return nil, "no SHA-256 from shasum or sha256sum"
  end
  return digest, nil
end

-- Validate and hash the same bytes even when the user approves without a review.
local function approval_digest(sh, path)
  if sh ~= "powershell" then
    return M.sha256(path), "Could not compute SHA-256"
  end
  local text, err = Fs.read_all(path)
  if not text then
    return nil, err
  end
  local reason = encoding_error(text)
  if reason then
    return nil, reason
  end
  local dir
  local digest, derr = digest_of(text, function()
    local why
    dir, why = reserve_scratch()
    return dir and Util.join(dir, "hook"), why
  end)
  if dir then
    Fs.rm_rf(dir)
  end
  return digest, derr
end

--- A plugin's shell hooks to read before approving them: each hook's state and its text. The
--- text is made safe to print and nothing in it is left unseen (`Pane.reveal`): `hidden` counts
--- what had to be written out. `more` is how many lines past `M.REVIEW_LINES` are left out.
---
--- An approval pins a SHA-256, so each hook is read once, and both its text and its `sha256`
--- come from those bytes (`digest_of`): the digest is never of anything but what is shown. The
--- state is worked out from that digest too. A hook that can't be read has `unreadable`; one
--- whose digest can't be computed has `error`, and its text all the same.
---
--- What was shown is recorded (`save_reviewed`), and an approval is held to it: see
--- `approve_unlocked`. So this is the one report that writes something. `unrecorded` says why
--- when the record couldn't be saved; approvals of the plugin are then refused until a review
--- is recorded. A plugin that isn't configured, installed, or enabled (`cond`) has no hooks to
--- review and gets no record.
---@param plugin_name string
---@return {name: string, loader_dir: string, hooks: table[], unrecorded?: string}
function M.review(plugin_name)
  local Pane = require("clutch.pane")
  local review = { name = plugin_name, loader_dir = M.loader_dir(), hooks = {} }
  local plugin = Config.plugins[plugin_name]
  if not plugin or not plugin._.installed or plugin._.cond == false then
    return review
  end
  local discovered = M.discover(plugin)
  local trust = M.load_trust()
  local shown = {}
  local scratch, scratch_err
  for _, sh in ipairs(M.SHELLS) do
    local pref = spec_shell_pref(plugin, sh)
    local stored = trust[plugin_name] and trust[plugin_name][sh] or {}
    for _, h in ipairs(discovered[sh] or {}) do
      local hook = { shell = sh, rel = h.rel, path = h.path }
      local text, err = Fs.read_all(h.path)
      if not text then
        hook.unreadable = tostring(err or "could not read it")
      else
        local derr
        hook.sha256, derr = digest_of(text, function()
          if not scratch and not scratch_err then
            scratch, scratch_err = reserve_scratch()
          end
          return scratch and Util.join(scratch, tostring(#review.hooks + 1)), scratch_err
        end)
        if not hook.sha256 then
          hook.error = ("could not compute the SHA-256 of this text (%s), so an approval can't be held to it"):format(
            tostring(derr)
          )
        end
        if sh == "powershell" then
          hook.encoding_error = encoding_error(text)
          hook.error = hook.encoding_error or hook.error
          -- Hash the original bytes above. Only the displayed copy loses the
          -- leading BOM and paired CRs, before any final newline is added.
          local notes = {}
          if text:sub(1, 3) == BOM then
            notes[#notes + 1] = "UTF-8 BOM"
            text = text:sub(4)
          end
          if text:find("\r\n", 1, true) then
            notes[#notes + 1] = "CRLF line endings"
            text = text:gsub("\r\n", "\n")
          end
          if #notes > 0 then
            hook.format = table.concat(notes, ", ")
          end
        end
        local lines, hidden, count = {}, 0, 0
        -- A last line without a newline is a line; the end of a file that ends in one is not.
        if text ~= "" and text:sub(-1) ~= "\n" then
          text = text .. "\n"
        end
        for line in text:gmatch("([^\n]*)\n") do
          count = count + 1
          if count <= M.REVIEW_LINES then
            local visible, written = Pane.reveal(line)
            lines[count] = visible
            hidden = hidden + written
          end
        end
        hook.lines = lines
        hook.hidden = hidden
        hook.more = math.max(0, count - M.REVIEW_LINES)
      end
      hook.state = hook_state(pref, stored[h.rel], hook.sha256)
      if hook.encoding_error and (hook.state == "approved" or hook.state == "enabled") then
        hook.state = "changed"
      end
      shown[sh .. ":" .. h.rel] = hook.sha256 or ""
      review.hooks[#review.hooks + 1] = hook
    end
  end
  if scratch then
    Fs.rm_rf(scratch)
  elseif #review.hooks > 0 then
    -- The native helper hashes without a copy, but what an earlier review left still goes.
    sweep_scratch(M.reviewed_dir())
  end
  -- Also when there are no hooks: a hook that turns up later is then new since this review.
  local ok, err = save_reviewed(plugin_name, shown)
  if not ok then
    review.unrecorded = err
  end
  return review
end

--- Query whether a plugin's shell hooks are currently active (`enabled` or `approved`).
---@param plugin_name string
---@param shell_name? ClutchShellName
---@return boolean active
---@return "enabled"|"approved"|"pending"|"changed"|"disabled"|"error"|"none" state
---@return table? entry
function M.plugin_state(plugin_name, shell_name)
  local st = M.status({ plugins = plugin_name })
  local entry = st.plugins and st.plugins[1] or nil
  if not entry then
    return false, "none", nil
  end
  local shells = shell_name and { shell_name } or M.SHELLS
  local saw_enabled, saw_approved, saw_pending, saw_changed, saw_disabled = false, false, false, false, false
  local saw_error = false
  for _, sh in ipairs(shells) do
    for _, h in ipairs(entry.shells[sh] or {}) do
      if h.state == "enabled" then
        saw_enabled = true
      elseif h.state == "approved" then
        saw_approved = true
      elseif h.state == "changed" then
        saw_changed = true
      elseif h.state == "pending" then
        saw_pending = true
      elseif h.state == "disabled" then
        saw_disabled = true
      elseif h.state == "error" then
        saw_error = true
      end
    end
  end
  if saw_error then
    return false, "error", entry
  elseif saw_changed then
    return false, "changed", entry
  elseif saw_enabled then
    return true, "enabled", entry
  elseif saw_approved then
    return true, "approved", entry
  elseif saw_pending then
    return false, "pending", entry
  elseif saw_disabled then
    return false, "disabled", entry
  end
  return false, "none", entry
end

local function posix_quote(s)
  return "'" .. s:gsub("'", "'\\''") .. "'"
end

local function fish_quote(s)
  return "'" .. s:gsub("[\\']", "\\%0") .. "'"
end

--- A label for a loader's comment line. Hook paths come from plugin metadata, so anything but
--- plain printable ASCII (a newline above all) is percent-encoded to keep the label on its line.
---@param s string
---@return string
function M.label(s)
  return (s:gsub("[^%w%._%-/ ()+,=@]", function(c)
    return ("%%%02X"):format(c:byte())
  end))
end

--- Directory of hook snapshots: `<root>/shell/hooks/<sha256>.<shell>`. `shell` is a reserved
--- plugin name, so no plugin can own or write into it through its own paths.
---@return string
function M.hooks_dir()
  return Util.join(M.loader_dir(), "hooks")
end

--- Copy an approved hook into the snapshot directory, under the name of its SHA-256, and return
--- the copy's path. The digest is taken of the copy itself, so the bytes the loader sources are
--- exactly the approved ones even if the hook changes while we copy it.
---
--- Without a snapshot, says why: `"changed"` when the copy doesn't match `digest` (the hook
--- changed since it was approved; it is paused like any changed hook), `"error"` with a message
--- when the hook couldn't be read or the snapshot couldn't be reserved, written, or renamed into
--- place. An error is not drift: the caller must not publish loaders without this hook.
---@param path string
---@param sh ClutchShellName
---@param digest string
---@return string? snapshot
---@return "changed"|"error"|nil why
---@return string? err
local function snapshot(path, sh, digest)
  local content, rerr = Fs.read_file(path)
  if not content then
    return nil, "error", ("could not read %s: %s"):format(path, tostring(rerr))
  end
  if sh == "powershell" and encoding_error(content) then
    return nil, "changed", nil
  end
  local dir = M.hooks_dir()
  -- `mkdir -p` would recreate the plugin root if another process removed it after this run
  -- lost the lock: check first, as before every other write here.
  Oplock.ensure()
  Fs.mkdir_p(dir)
  -- Reserve a private temp directory with `mkdir`, which fails if anything is already there, so
  -- the copy is never written into a path someone else created.
  local reserved, merr
  for _ = 1, 5 do
    local candidate = Util.join(dir, (".tmp-%d-%d"):format(os.time(), math.random(100000, 999999)))
    local ok
    ok, merr = Fs.mkdir(candidate)
    if ok then
      reserved = candidate
      break
    end
  end
  if not reserved then
    return nil, "error", ("could not reserve a snapshot directory in %s: %s"):format(dir, tostring(merr))
  end
  local tmp = Util.join(reserved, "hook")
  local f, oerr = io.open(tmp, "wb")
  ---@type boolean|file*|nil
  local wrote, werr = false, oerr
  if f then
    wrote, werr = f:write(content)
    local closed, cerr = f:close()
    if wrote and not closed then
      wrote, werr = false, cerr
    end
  end
  if not wrote then
    Fs.rm_rf(reserved)
    return nil, "error", ("could not write the snapshot of %s: %s"):format(path, tostring(werr))
  end
  local got = M.sha256(tmp)
  if not got then
    Fs.rm_rf(reserved)
    return nil, "error", ("could not compute the SHA-256 of the snapshot of %s"):format(path)
  end
  if got ~= digest then
    Fs.rm_rf(reserved)
    return nil, "changed", nil
  end
  local final = Util.join(dir, digest .. "." .. extension(sh))
  Oplock.ensure()
  local renamed, nerr = os.rename(tmp, final)
  Fs.rm_rf(reserved)
  if not renamed then
    return nil, "error", ("could not publish the snapshot %s: %s"):format(final, tostring(nerr))
  end
  return final, nil, nil
end

--- Remove snapshots no loader refers to any more.
---@param keep table<string, boolean>
local function prune_snapshots(keep)
  for _, entry in ipairs(Fs.list_dir(M.hooks_dir())) do
    -- Fence each removal: if we lost the lock since the loaders were written, a new owner may
    -- have published loaders that source snapshots outside our `keep` set.
    if entry.type == "file" and not keep[Util.norm(entry.path)] then
      Oplock.ensure()
      os.remove(entry.path)
    elseif entry.type == "directory" and entry.name:sub(1, 5) == ".tmp-" then
      -- A temp directory left by a writer that died; writers hold the operation lock, as we do.
      Oplock.ensure()
      Fs.rm_rf(entry.path)
    end
  end
end

--- Regenerate managed `<root>/shell/init.{zsh,bash,fish,ps1}` from enabled and approved hooks.
---
--- An approved hook is sourced from a snapshot of the bytes that were approved (see `snapshot`),
--- never from the plugin's checkout, so editing the hook after approval can't change what runs.
--- With `shell = true` PowerShell refreshes its snapshot at every sync so the bytes we
--- checked for encoding are the ones it runs. The other shells read the checkout directly.
---
--- Call only while holding the operation lock (`M.sync_loaders` takes it).
---@return table status `error` is set when a loader couldn't be written
local function sync_unlocked()
  local st = M.status()
  local active = { zsh = {}, bash = {}, fish = {}, powershell = {} }
  local trust = M.load_trust()
  local keep = {}
  local snapshot_errors = {}

  for _, p in ipairs(st.plugins) do
    for _, sh in ipairs(M.SHELLS) do
      for _, h in ipairs(p.shells[sh] or {}) do
        local source
        if h.state == "enabled" and sh ~= "powershell" then
          source = h.path
        elseif h.state == "error" then
          snapshot_errors[#snapshot_errors + 1] = h.error
        elseif h.state == "approved" or h.state == "enabled" then
          local digest = h.sha256
          if h.state == "approved" then
            -- In two steps: Rex 1.0.1 leaves a local as it is when it is assigned `a.b and c` and
            -- `a.b` is nil, so a missing approval would leave the hook's own digest here.
            local approved = trust[p.name] and trust[p.name][sh] or {}
            digest = approved[h.rel]
          end
          local why, serr
          if type(digest) == "string" then
            source, why, serr = snapshot(h.path, sh, digest)
          end
          if source then
            keep[Util.norm(source)] = true
          elseif why == "error" then
            snapshot_errors[#snapshot_errors + 1] = serr
          else
            -- Changed between the status check and the copy: paused like any changed hook.
            h.state = "changed"
            local found = false
            for _, c in ipairs(st.changed) do
              if c.name == p.name then
                found = true
                if not Util.tbl_contains(c.shells, sh) then
                  c.shells[#c.shells + 1] = sh
                end
              end
            end
            if not found then
              st.changed[#st.changed + 1] = { name = p.name, shells = { sh }, entries = p.shells }
            end
          end
        end
        if source then
          active[sh][#active[sh] + 1] = { plugin = p.name, path = source, rel = h.rel }
        end
      end
    end
  end

  -- A snapshot that couldn't be published leaves everything as it was: loaders written now
  -- would silently drop an approved hook, and pruning would remove what the current loaders
  -- source.
  if #snapshot_errors > 0 then
    st.error = "Shell hook snapshots could not be published, loaders left as they were: "
      .. table.concat(snapshot_errors, "; ")
    Util.log("warn", st.error)
    return st
  end

  -- Only create loader files if at least one plugin ships shell hooks or the loader dir already exists.
  if #st.plugins == 0 and not Fs.is_dir(M.loader_dir()) then
    return st
  end

  local header =
    "# Managed by clutch.rex. Do not edit by hand; manage via `Plugins: Shell Hooks` or `rex do clutch_shell`.\n"

  local function comment(item)
    return hook_comment(item.plugin, item.rel)
  end

  -- init.zsh
  local zsh_lines = { header }
  for _, item in ipairs(active.zsh) do
    local q = posix_quote(item.path)
    zsh_lines[#zsh_lines + 1] = comment(item)
    zsh_lines[#zsh_lines + 1] = "if [[ -r " .. q .. " ]]; then source " .. q .. "; fi"
  end
  local errors = {}
  local function publish(shell_name, lines)
    Oplock.ensure()
    local ok, err =
      Fs.write_file(M.loader_path(shell_name), table.concat(lines, "\n") .. "\n", { guard = Oplock.ensure })
    if not ok then
      errors[#errors + 1] = ("Could not write %s: %s"):format(M.loader_path(shell_name), tostring(err))
    end
  end
  publish("zsh", zsh_lines)

  -- init.bash
  local bash_lines = { header }
  for _, item in ipairs(active.bash) do
    local q = posix_quote(item.path)
    bash_lines[#bash_lines + 1] = comment(item)
    bash_lines[#bash_lines + 1] = "if [ -r " .. q .. " ]; then . " .. q .. "; fi"
  end
  publish("bash", bash_lines)

  -- init.fish
  local fish_lines = { header }
  for _, item in ipairs(active.fish) do
    local q = fish_quote(item.path)
    fish_lines[#fish_lines + 1] = comment(item)
    fish_lines[#fish_lines + 1] = "if test -r " .. q .. "; source " .. q .. "; end"
  end
  publish("fish", fish_lines)

  -- Windows PowerShell 5.1 needs a UTF-8 BOM. Only the loader gets one: the
  -- snapshot must keep exactly the bytes the user approved. Dot-source in the
  -- profile's scope so functions survive after the loader returns.
  local ps_lines = { BOM .. header }
  for _, item in ipairs(active.powershell) do
    local path = "($PSScriptRoot + '/hooks/" .. Util.basename(item.path) .. "')"
    ps_lines[#ps_lines + 1] = comment(item)
    ps_lines[#ps_lines + 1] = "if (Test-Path -LiteralPath " .. path .. " -PathType Leaf) { . " .. path .. " }"
  end
  publish("powershell", ps_lines)

  -- Prune only once every loader points at this run's snapshots: a loader we failed to write
  -- still sources the snapshots of an earlier run.
  if #errors > 0 then
    st.error = table.concat(errors, "; ")
    Util.log("warn", st.error)
  else
    prune_snapshots(keep)
  end

  return st
end

--- Regenerate the shell loaders (see `sync_unlocked`) while holding the operation lock, so
--- approvals, revocations, and the loaders and snapshots of one writer never interleave with
--- another's. Re-entrant: operations that already hold the lock call this too. If another
--- process holds the lock, nothing is written and the status says `busy`.
---@return table status
function M.sync_loaders()
  return Oplock.with_lock(sync_unlocked, function(err)
    local st = M.status()
    st.busy = true
    st.error = err
    return st
  end)
end

---@param err string
---@return boolean ok
---@return string err
local function busy(err)
  return false, err
end

--- After a trust change: regenerate the loaders, and fail if that didn't fully work, since the
--- change hasn't taken effect until the loaders are written. `check` looks at the status the
--- regeneration ended with and says what else kept the change from taking effect.
---@param what string
---@param check? fun(st: table): string?
---@return boolean ok
---@return string? err
local function apply(what, check)
  local st = sync_unlocked()
  if st.error then
    return false, what .. ", but the shell loaders could not be regenerated: " .. st.error
  end
  local problem = check and check(st)
  if problem then
    return false, what .. ", but " .. problem
  end
  return true, nil
end

--- The hooks of `plugin_name` in `shells` that the loaders don't source after an approval: one that
--- changed after it was approved, or whose approval couldn't be read back. A hook the spec turns
--- off (`shell = false`) is not one of them.
---@param st table
---@param plugin_name string
---@param shells string[]
---@return string? problem
local function not_active(st, plugin_name, shells)
  local paused = {}
  for _, p in ipairs(st.plugins) do
    if p.name == plugin_name then
      for _, sh in ipairs(shells) do
        for _, h in ipairs(p.shells[sh] or {}) do
          if h.state == "changed" or h.state == "pending" then
            paused[#paused + 1] = h.rel
          end
        end
      end
    end
  end
  if #paused == 0 then
    return nil
  end
  return (
    "the loaders don't source %s: it changed after the approval, or the approval couldn't be read back. "
    .. "Read the hooks again in Review Hooks, then approve them"
  ):format(table.concat(paused, ", "))
end

---@param plugin_name string
---@param shell_name? ClutchShellName
---@return boolean ok
---@return string? err
---@return boolean? saved
local function approve_unlocked(plugin_name, shell_name)
  local plugin = Config.plugins[plugin_name]
  if not plugin then
    return false, "Plugin not found: " .. tostring(plugin_name)
  end
  if not plugin._.installed then
    return false, "Plugin is not installed: " .. tostring(plugin_name)
  end
  local discovered = M.discover(plugin)
  local trust = M.load_trust()
  trust[plugin_name] = trust[plugin_name] or {}
  -- An approval is held to the last review of this plugin's hooks, if there was one: it covers
  -- the hooks that review showed, as it showed them. Hooks of a plugin that was never reviewed
  -- are approved as they are.
  local read, read_err = load_reviewed(plugin_name)
  if read_err then
    return false,
      ("Can't tell what you read of %s's hooks (%s): read them again in Review Hooks, then approve them"):format(
        plugin_name,
        read_err
      )
  end

  local shells = shell_name and { shell_name } or M.SHELLS
  local count = 0
  for _, sh in ipairs(shells) do
    local hooks = discovered[sh] or {}
    if #hooks > 0 then
      trust[plugin_name][sh] = trust[plugin_name][sh] or {}
      for _, h in ipairs(hooks) do
        local digest, why = approval_digest(sh, h.path)
        if not digest then
          return false, h.path .. ": " .. tostring(why)
        end
        local seen = read and (read[sh .. ":" .. h.rel] or false)
        if seen == false then
          return false,
            ("New since you read %s's hooks (%s): read them again in Review Hooks, then approve them"):format(
              plugin_name,
              h.rel
            )
        elseif seen == "" then
          return false,
            ("Not read (%s): Review Hooks couldn't read it or compute its SHA-256. Read it again there, then approve it"):format(
              h.rel
            )
        elseif seen and seen ~= digest then
          return false, ("Changed since you read it (%s): read it again in Review Hooks, then approve it"):format(h.rel)
        end
        trust[plugin_name][sh][h.rel] = digest
        count = count + 1
      end
    end
  end
  if count == 0 then
    return false, "No shell hooks found for plugin `" .. plugin_name .. "`"
  end
  local ok, err = M.save_trust(trust)
  if not ok then
    return false, err
  end
  local applied, apply_err = apply("Approved", function(st)
    return not_active(st, plugin_name, shells)
  end)
  -- The approval is saved either way, and a later regeneration may still act on it.
  return applied, apply_err, not applied or nil
end

--- Approve and SHA-256-pin shell hooks for a plugin (all shells or one specific shell), and
--- regenerate the loaders. Holds the operation lock; fails if another operation is running.
--- `saved` is true for a failure after the approval was saved: the hooks are approved, and the
--- loaders weren't brought in line with that. They may source some of the hooks, or still be the
--- ones from before; `err` says which.
---@param plugin_name string
---@param shell_name? ClutchShellName
---@return boolean ok
---@return string? err
---@return boolean? saved
function M.approve(plugin_name, shell_name)
  return Oplock.with_lock(function()
    return approve_unlocked(plugin_name, shell_name)
  end, busy)
end

--- Revoke trust for a plugin's shell hooks (all shells or one specific shell) and regenerate
--- loaders. Holds the operation lock; fails if another operation is running, since that
--- operation could otherwise publish loaders from the trust it read before the revocation.
---@param plugin_name string
---@param shell_name? ClutchShellName
---@return boolean ok
---@return string? err
function M.revoke(plugin_name, shell_name)
  return Oplock.with_lock(function()
    local trust = M.load_trust()
    if trust[plugin_name] then
      if shell_name then
        trust[plugin_name][shell_name] = nil
        if next(trust[plugin_name]) == nil then
          trust[plugin_name] = nil
        end
      else
        trust[plugin_name] = nil
      end
    end
    local ok, err = M.save_trust(trust)
    if not ok then
      return false, err
    end
    return apply("Revoked")
  end, busy)
end

return M
