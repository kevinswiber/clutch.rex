-- A local decision covers one source, Git commit and build. No lockfile or
-- builds.json entry can stand in for the review or for an approval.
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Oplock = require("clutch.manage.oplock")
local Sha = require("clutch.core.sha256")
local Util = require("clutch.core.util")

local M = {}

function M.enabled()
  return Config.options.security and Config.options.security.require_revision_approval == true
end

function M.required(plugin)
  local state = plugin._ or {}
  return M.enabled() and not (plugin.virtual or state.me or state.is_local)
end

-- Length prefixes keep argument boundaries, different step kinds and literal
-- separators distinct. Builds.fingerprint is for display and legacy records.
local function fields(...)
  local out = {}
  for i = 1, select("#", ...) do
    local value = select(i, ...)
    out[i] = #value .. ":" .. value
  end
  return table.concat(out)
end

local function digest(value)
  if #value > 16384 then
    return nil, "Revision approval input exceeds 16 KiB"
  end
  return Sha.hex(value)
end

function M.build_id(build)
  local parts = { "build-v1" }
  for _, step in ipairs(require("clutch.manage.builds").steps(build)) do
    if type(step) == "function" then
      return nil, "Revision approval cannot identify Lua build callbacks. Use a shell command or an argv list"
    elseif type(step) == "string" and not step:find("%z") then
      parts[#parts + 1] = fields("shell", step)
    elseif type(step) == "table" and type(step[1]) == "string" then
      local args = {}
      for i, value in ipairs(step) do
        if type(value) ~= "string" or value:find("%z") then
          return nil, "Revision approval requires string arguments in a build command"
        end
        args[i] = fields(value)
      end
      parts[#parts + 1] = fields("argv", table.concat(args))
    else
      return nil, "Invalid build step for revision approval"
    end
  end
  return digest(table.concat(parts))
end

--- A digest of the command that the spec's `block` has Rex run: the program and its arguments. The
--- environment and the settings aren't in it. They are the program's own configuration, as the
--- docs say, and nothing in a build corresponds to them.
---@param plugin table
---@param command? string[]|false from an earlier reading of the spec (`Block.named`), false when it
--- gave none; nil reads the spec now
---@return string? id nil when no block needs an approval, and with a reason when it can't get one
---@return string? reason
local function block_id(plugin, command)
  if command == nil then
    command = select(2, require("clutch.core.block").named(plugin))
  end
  if not command then
    return nil, nil
  end
  local id = digest(fields("block-v1", unpack(command)))
  if not id then
    return nil, "The block's command is too long to approve (over 16 KiB). Shorten `block.args`, or set `block = false`"
  end
  return id, nil
end

local function scope(plugin)
  return fields("revision-v1", Config.options.root, Config.options.state_dir, plugin.name)
end

-- A viewer outlives a config reload. The same Rex server can then be
-- managing a different root, even if both have a plugin with this name.
function M.site()
  return Sha.hex(fields("review-v1", Config.options.root, Config.options.state_dir))
end

function M.path(plugin)
  return Util.join(Config.options.state_dir, "revisions", Sha.hex(scope(plugin)) .. ".txt")
end

local function hex(s)
  return type(s) == "string" and #s == 64 and s:match("^[0-9a-f]+$") ~= nil
end

-- One bounded record per plugin and installation. Replacing it consumes the
-- pending review and writes its grant in one rename. A truncated file, even
-- one ending right after a complete grant line, is never a valid record.
local function decode(data)
  local id, rest = data:match("^v1 (%x+)\n(.*)end\n$")
  if not hex(id) then
    return nil
  end
  local record = { id = id, grants = {} }
  local target, token, expected, tail = rest:match("^review (%a+) (%x+) (%x+)\n(.*)$")
  if target then
    if not hex(token) or not hex(expected) then
      return nil
    end
    record.review = { target = target, token = token, expected = expected }
    rest = tail
  end
  while rest ~= "" do
    local grant, next_line = rest:match("^grant (%x+)\n(.*)$")
    if not hex(grant) or record.grants[grant] then
      return nil
    end
    record.grants[grant] = true
    rest = next_line
  end
  return record
end

local MAX_RECORD = 16384
local NO_APPROVAL = "Revision approval required. Review this plugin on this host before continuing"

function M.missing(reason)
  return reason == NO_APPROVAL
end

-- What to review for a block, by the operation that wants its commit.
local REVIEWS = { install = "the install", update = "the update", restore = "the restore" }

local function no_block_approval(operation)
  return "Block approval required. Review "
    .. (REVIEWS[operation] or "the installed revision")
    .. " on this host, or set `block = false`"
end

--- Whether `reason`, from `M.check_block` without an operation, is one that a review can settle.
function M.missing_block(reason)
  return reason == no_block_approval()
end

local function read(plugin)
  local data, _, missing = Fs.read_all(M.path(plugin), MAX_RECORD)
  if missing then
    return nil, NO_APPROVAL, true
  end
  local record = data and decode(data)
  if not record then
    return nil, "Could not read revision approvals. Restore the record or revoke and review again"
  end
  return record
end

local function write(plugin, record)
  local lines = { "v1 " .. record.id }
  local review = record.review
  if review then
    lines[#lines + 1] = table.concat({ "review", review.target, review.token, review.expected }, " ")
  end
  local keys = Util.tbl_keys(record.grants)
  table.sort(keys)
  for _, key in ipairs(keys) do
    lines[#lines + 1] = "grant " .. key
  end
  lines[#lines + 1] = "end\n"
  local data = table.concat(lines, "\n")
  if #data > MAX_RECORD then
    return false, "Revision history is full. Revoke this plugin's approvals and review again"
  end
  Oplock.ensure()
  local ok = Fs.write_file(M.path(plugin), data, { guard = Oplock.ensure })
  if not ok then
    return false, "Could not save revision approvals"
  end
  return true
end

-- The local identifier is durable across restarts and hostname changes.
-- A review token is a match to a specific report, not a secret or a login.
local function fresh(plugin, host)
  return { id = Sha.hex(fields(scope(plugin), host, Git.check_ns(), tostring(os.clock()))), grants = {} }
end

local function key(plugin, record, commit)
  if not Git.is_full_sha(commit) or type(plugin.url) ~= "string" or plugin.url == "" then
    return nil, "Cannot identify this plugin's source and commit"
  end
  local build, reason = M.build_id(plugin.build)
  if not build then
    return nil, reason
  end
  local submodules = plugin.submodules == false and "no" or "yes"
  local id, why = digest(fields(scope(plugin), record.id, plugin.url, commit, submodules, build))
  return id, why, build
end

--- The grant that lets the block start, next to the grant `id` of its revision, which binds the
--- installation, the source, the commit, and the build. A grant of its own, so that a block
--- without one stops alone, and `block = false` never needs a decision.
---@param id string the revision's grant
---@param block string from `block_id`
---@return string
local function block_grant(id, block)
  return Sha.hex(fields("block-grant-v1", id, block))
end

function M.check(plugin, commit)
  if not M.required(plugin) then
    return true
  end
  local record, err = read(plugin)
  if not record then
    return false, err
  end
  local id, reason = key(plugin, record, commit)
  if not id or not record.grants[id] then
    return false, reason or NO_APPROVAL
  end
  return true, nil, id
end

--- Whether the spec's block may run from `commit`, for a plugin whose revision `M.check` allows.
--- The declaration asks it for the commit that is checked out. An operation asks it before it puts
--- another commit in place, since Rex restarts a running block by itself when its program changed
--- (docs/decisions.md 46). True without a block.
---@param plugin table
---@param commit string?
---@param operation? "install"|"update"|"restore" what the reason tells the user to review
---@param command? string[]|false see `block_id`
---@return boolean ok
---@return string? reason
---@return string? grant the block's
function M.check_block(plugin, commit, operation, command)
  if not M.required(plugin) then
    return true
  end
  local block, too_long = block_id(plugin, command)
  if not block then
    return too_long == nil, too_long
  end
  local record, err = read(plugin)
  if not record then
    return false, err
  end
  local id, reason = key(plugin, record, commit)
  if not id or not record.grants[id] then
    return false, reason or NO_APPROVAL
  end
  local grant = block_grant(id, block)
  if not record.grants[grant] then
    return false, no_block_approval(operation)
  end
  return true, nil, grant
end

-- A display hint must still have a real grant for the exact build, source,
-- installation and commit. Also bind it to the starting checkout and the
-- local selectors that picked the proposal. Never use it for authorization.
function M.proposal_id(plugin, target, current, commit, pin)
  -- The spec reports a mistyped selector but can retain its value.
  -- A hint must never make a saved decision or a status read fail.
  for _, field in ipairs({ "branch", "tag", "commit", "version" }) do
    local value = plugin[field]
    if value ~= nil and type(value) ~= "string" and not (field == "version" and type(value) == "boolean") then
      return nil
    end
  end
  local _, _, grant = M.check(plugin, commit)
  local block_ok, _, block = M.check_block(plugin, commit)
  if grant and block_ok then
    return digest(
      fields(
        "proposal-v1",
        grant,
        target,
        current or "missing",
        pin or "",
        plugin.branch or "",
        plugin.tag or "",
        plugin.commit or "",
        type(plugin.version),
        tostring(plugin.version or "")
      ) .. (block and fields(block) or "")
    )
  end
end

function M.current(plugin)
  if not M.required(plugin) then
    return true
  end
  local head = Git.current_commit(plugin.dir)
  if not head or Git.incomplete_reason(plugin) then
    return false, "Cannot verify revision approval until the Git checkout is complete"
  end
  local ok, err, id = M.check(plugin, head)
  return ok, err, id, head
end

-- Activation reads fresh state, including when a lazy module is first
-- required by an already running plugin after an operation on another host.
function M.active(plugin)
  local ok, err, id, head = M.current(plugin)
  if not ok then
    return nil, err
  end
  -- One origin lookup during this synchronous config load. A module
  -- read still checks HEAD, the grant, the build and incomplete markers.
  -- Workers and later actions must ask Git again, even in this Lua state.
  local loading = require("clutch.core.loader").in_config_load()
  local cached = loading and plugin._.revision_origin
  if not cached or cached.url ~= plugin.url or cached.dir ~= plugin.dir then
    if not Git.origin_matches(plugin) then
      return nil, "The checkout's origin differs from the approved source"
    end
    if loading then
      plugin._.revision_origin = { url = plugin.url, dir = plugin.dir }
    end
  end
  if plugin.build then
    local Builds = require("clutch.manage.builds")
    local records, reason = Builds.read_disk()
    if not records then
      return nil, reason
    end
    local needed = M.needs_build(records[plugin.name], id, head)
    if needed then
      return nil, needed
    end
  end
  return head
end

function M.needs_build(rec, id, head)
  if type(rec) ~= "table" or rec.adopted or rec.pending then
    return "Run Build for the approved revision"
  end
  if rec.ok ~= true then
    return "The last build failed. Repair any local edits and retry Build"
  end
  if not id or rec.approval ~= id or rec.commit ~= head then
    return "The revision or build has changed. Run Build after approval"
  end
end

local function expected(id, target, current, block)
  return Sha.hex(fields(id, target, current or "missing") .. (block and fields(block) or ""))
end

-- Bind the exact bytes displayed by a pane to this job and the normal
-- one-use token. Never re-encode a table to check it (key order can vary).
function M.pane_token(job, nonce, body)
  if not hex(nonce) or type(body) ~= "string" or #body > 512 * 1024 then
    return nil
  end
  return Sha.hex(fields("pane-v1", job, nonce, body))
end

--- Reports for unchanged or already approved proposals need no decision token. `command` is from the
--- reading of the spec's block that `preview` names (see `block_id`), so the token covers that one.
function M.review(plugin, target, preview, job, command)
  local record, reason, missing = read(plugin)
  if missing then
    record = fresh(plugin, preview.host)
  elseif not record then
    return nil, reason
  end
  local id, why, build = key(plugin, record, preview.target)
  if not id then
    return nil, why
  end
  local block, no_block = block_id(plugin, command)
  if no_block then
    return nil, no_block
  end
  block = block and block_grant(id, block)
  local approved = record.grants[id] and (not block or record.grants[block])
  preview.build_id = build
  preview.submodules = plugin.submodules ~= false
  if preview.up_to_date then
    -- Recheck the grant and checkout after fetching and removing private refs.
    if
      not approved
      or Git.current_commit(plugin.dir) ~= preview.target
      or Git.incomplete_reason(plugin)
      or not Git.origin_matches(plugin)
    then
      return nil, "The checkout or approval changed. Check for changes again"
    end
    if plugin.build then
      local records = require("clutch.manage.builds").read_disk()
      if not records then
        preview.build_status = "unknown"
      elseif M.needs_build(records[plugin.name], id, preview.target) then
        preview.build_status = "required"
      else
        preview.build_status = "succeeded"
      end
    end
  end
  -- An explicit review of the installed tree (including same-commit
  -- repair and source changes) keeps its existing full review path.
  if preview.target ~= preview.current and approved then
    preview.approved_for = target
  end
  local bound = expected(id, target, preview.current, block)
  local token = Sha.hex(fields(bound, Git.check_ns(), tostring(os.clock())))
  local display
  if job then
    local body = Util.json_encode({ preview = preview, target = target, site = M.site(), grant = id })
    local bound_token = M.pane_token(job, token, body)
    if not bound_token then
      return nil, "Could not encode the review for display"
    end
    display = { body = body, nonce = token, token = bound_token }
    token = bound_token
  end
  if preview.up_to_date or preview.approved_for then
    -- The pane still verifies its job and exact bytes. No usable decision
    -- token is issued, and an earlier pending review stays intact.
    return nil, nil, display
  end
  record.review = { target = target, token = token, expected = bound }
  local saved, err = write(plugin, record)
  if not saved then
    return nil, err
  end
  return token, nil, display
end

function M.pending(plugin, token)
  local record, reason = read(plugin)
  if not record then
    return nil, reason
  end
  if not record.review or not hex(token) or record.review.token ~= token then
    return nil, "No matching revision review on this host. Review again"
  end
  return record
end

function M.approve(plugin, record, current, commit)
  -- A re-fetch may take time. Don't restore a removed or unreadable
  -- record from memory, even if its earlier token still matches.
  local latest, reason = M.pending(plugin, record.review.token)
  if not latest then
    return false, reason
  end
  if latest.id ~= record.id or latest.review.target ~= record.review.target then
    return false, "The revision review changed. Review again"
  end
  record = latest
  local id, err = key(plugin, record, commit)
  if not id then
    return false, err
  end
  local block, no_block = block_id(plugin)
  if no_block then
    return false, no_block
  end
  block = block and block_grant(id, block)
  if record.review.expected ~= expected(id, record.review.target, current, block) then
    return false, "The checkout, target, source, build or block changed. Review again"
  end
  record.grants[id] = true
  if block then
    record.grants[block] = true
  end
  record.review = nil
  return write(plugin, record)
end

function M.skip(plugin, record)
  record.review = nil
  return write(plugin, record)
end

function M.revoke(plugin, host)
  return write(plugin, fresh(plugin, host))
end

return M
