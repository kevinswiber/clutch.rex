-- Review Git objects and make a separate decision. All actions run
-- under the same operation lock as Install, Update, Restore and Build.
local Approval = require("clutch.manage.approval")
local Block = require("clutch.core.block")
local Builds = require("clutch.manage.builds")
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Lock = require("clutch.manage.lock")
local Oplock = require("clutch.manage.oplock")
local Preview = require("clutch.manage.preview")
local Progress = require("clutch.manage.progress")
local Runner = require("clutch.manage.runner")
local Spec = require("clutch.core.spec")

local M = {}

-- Shared by missing-plugin review and the eventual unpopulated clone.
function M.install_target(plugin, entry, restore)
  if restore and not entry then
    return nil, "Restore needs a lockfile entry for this plugin"
  end
  if entry then
    if not Lock.check_entry(plugin.name, entry) then
      return nil, "Invalid lockfile entry for this plugin"
    end
    if entry.url and entry.url ~= plugin.url then
      if restore then
        return nil, "The lockfile source differs from the configured source"
      end
      entry = nil
    end
  end
  if entry then
    local commit = entry.commit
    local target = Git.resolve_target(plugin, { commit = commit })
    if not target and Git.fetch_objects(plugin, { commit }) then
      target = Git.resolve_target(plugin, { commit = commit })
    end
    if not target or target.commit ~= commit then
      return nil, "The locked commit is unavailable from the selected source"
    end
    return target
  end
  return Git.resolve_target(plugin)
end

-- The lock protects the staging directory from the next sweep. Claim it
-- first, so even a failed clone never makes us remove an existing checkout.
local function with_clone(plugin, stage, use)
  local staged = stage(plugin)
  Oplock.ensure()
  if not Fs.mkdir(staged.dir) then
    return nil, "Could not reserve a temporary checkout for review"
  end
  local ok, result, reason = pcall(function()
    local jobs = Runner.run_parallel({
      {
        name = plugin.name,
        argv = Git.clone_argv(staged, true),
        env = { GIT_TERMINAL_PROMPT = "0", GIT_NO_REPLACE_OBJECTS = "1" },
      },
    }, { verb = "fetching" })
    if not jobs[plugin.name] or not jobs[plugin.name].ok then
      return nil, "Could not fetch the selected source for review"
    end
    return use(staged)
  end)
  Oplock.ensure()
  if not Fs.rm_rf(staged.dir) then
    return nil, "Could not remove the temporary review directory"
  end
  if not ok then
    error(result, 0)
  end
  return result, reason
end

local function with_update(plugin, check_job, use)
  local ns = Git.check_ns()
  local ok, result, reason = pcall(function()
    local jobs = Runner.run_parallel({ check_job(plugin, ns) }, { verb = "fetching" })
    if not jobs[plugin.name] or not jobs[plugin.name].ok then
      return nil, "Could not fetch the selected source for review"
    end
    local target = Git.resolve_target(plugin, { ns = ns })
    if not target then
      return nil, "Could not resolve the update from the selected source"
    end
    return use(plugin, target.commit)
  end)
  if not Git.check_cleanup(plugin.dir, ns) then
    return nil, "Could not remove temporary review refs"
  end
  if not ok then
    error(result, 0)
  end
  return result, reason
end

-- Resolve on every approval, under the operation lock. Identity and source
-- checks on the applying operation are independent of this resolution.
-- `compare` is the block that a review names and its command, or nil to only resolve.
local function candidate(plugin, kind, compare, stage, check_job)
  if not Git.validate_url(plugin.url) then
    return nil, "Invalid plugin source"
  end
  local current = plugin._.installed and Git.current_commit(plugin.dir) or nil
  if plugin._.installed and not current then
    return nil, "Cannot identify the installed commit"
  end

  local function inspect(repo, commit)
    if not Git.is_full_sha(commit) then
      return nil, "Could not identify the proposed commit"
    end
    if compare then
      -- An explicit review of the installed revision still shows the full tree.
      -- Only an update check can finish with a short up-to-date report.
      local full = not current
        or (current == commit and (kind ~= "update" or Git.incomplete_reason(plugin) ~= nil))
        or not Git.origin_matches(plugin)
        or not Approval.check(plugin, current)
        or not Approval.check_block(plugin, current, nil, compare.command)
      return Preview.review(repo, current, commit, full, compare.block)
    end
    return { current = current, target = commit }
  end

  if not current then
    if kind ~= "install" and kind ~= "restore" then
      return nil, "Choose Install or Restore to review a missing plugin"
    end
    local locked = kind == "restore" or Config.options.security.lockfile_install ~= false
    local entry = locked and Lock.get(plugin) or nil
    return with_clone(plugin, stage, function(staged)
      local target, reason = M.install_target(staged, entry, kind == "restore")
      if not target then
        return nil, reason
      end
      return inspect(staged, target.commit)
    end)
  end
  if kind == "update" and not plugin.pin then
    return with_update(plugin, check_job, inspect)
  end
  if not Git.origin_matches(plugin) then
    return nil, "The installed origin differs from the configured source. Choose Check for changes first"
  end
  if kind == "current" then
    if Git.incomplete_reason(plugin) then
      return nil, "Choose Check for changes or Review Restore to repair this unfinished checkout"
    end
    return inspect(plugin, current)
  end
  if kind == "restore" then
    local target, reason = M.install_target(plugin, Lock.get(plugin), true)
    if not target then
      return nil, reason
    end
    return inspect(plugin, target.commit)
  end
  return nil, "Choose Current, Restore or (for unpinned plugins) Update"
end

-- Store a single offline hint beside the v1 grant record. Old versions
-- can continue to read that record. Losing the hint costs only a recheck.
local function proposal_id(plugin, target, current, commit)
  if target == "update" then
    if not current or plugin.pin then
      return nil
    end
  elseif target == "restore" or (target == "install" and not current) then
    local restore = target == "restore"
    local entry = (restore or Config.options.security.lockfile_install ~= false) and Lock.get(plugin) or nil
    if entry and not Lock.check_entry(plugin.name, entry) then
      return nil
    end
    if entry and (not entry.url or entry.url == plugin.url) then
      if entry.commit ~= commit then
        return nil
      end
      return Approval.proposal_id(plugin, target, current, commit, entry.commit)
    elseif restore then
      return nil
    end
  else
    return nil
  end
  return Approval.proposal_id(plugin, target, current, commit)
end

function M.remember(plugin, target, current, commit)
  if current == commit then
    return
  end
  local id = proposal_id(plugin, target, current, commit)
  if id then
    Oplock.ensure()
    Fs.write_in_dir(Approval.path(plugin) .. ".proposal", target .. " " .. commit .. " " .. id .. "\n", Oplock.ensure)
  end
end

function M.proposal(plugin, current)
  if not Approval.required(plugin) or plugin._.broken or (plugin._.installed and not current) then
    return nil
  end
  local data = Fs.read_all(Approval.path(plugin) .. ".proposal", 256)
  if not data then
    return nil
  end
  local target, commit, id = data:match("^(%a+) (%x+) (%x+)\n$")
  if id and commit ~= current and proposal_id(plugin, target, current, commit) == id then
    return { target = target, commit = commit }
  end
end

function M.run(opts, stage, check_job, run_build)
  Spec.update_state()
  local plugin
  if type(opts.plugin) == "string" then
    for name, p in pairs(Config.plugins) do
      if Spec.fold_name(name) == Spec.fold_name(opts.plugin) then
        plugin = p
        break
      end
    end
  end
  local summary = { failed = {}, action = opts.action, name = plugin and plugin.name }
  local function fail(err)
    summary.failed[1] = { name = summary.name or "clutch.rex", error = err }
    return summary
  end
  if not Approval.enabled() then
    return fail("Enable security.require_revision_approval on this host first")
  end
  if opts.site ~= nil and opts.site ~= Approval.site() then
    return fail("The Clutch installation changed. Review again")
  end
  if not plugin or not Approval.required(plugin) then
    return fail("Choose one managed Git plugin for revision approval")
  end
  if opts.action == "review" then
    -- Read the spec's block once, so that the approval covers the command the review names.
    local block, command = Block.named(plugin)
    local compare = { block = block or false, command = command or false }
    local preview, reason = candidate(plugin, opts.target, compare, stage, check_job)
    if not preview then
      return fail(reason)
    end
    local token, err, display = Approval.review(plugin, opts.target, preview, opts.job, compare.command)
    if err or (not token and not preview.up_to_date and not preview.approved_for) then
      return fail(err or "Could not record the review")
    end
    if preview.approved_for then
      M.remember(plugin, opts.target, preview.current, preview.target)
    end
    summary.preview, summary.token = preview, token
    summary.display = display
    summary.host, summary.target = preview.host, opts.target
    return summary
  end
  summary.host = Preview.host()
  local ok, err
  if opts.action == "build" then
    -- Only the installed revision's explicit follow-up. A generic named
    -- Build would also run a different, previously approved checkout.
    local allowed, why, grant, head = Approval.current(plugin)
    if not allowed or not grant or grant ~= opts.grant or not plugin.build then
      return fail(why or "The approved build changed. Review again")
    end
    Builds.reset()
    if Builds.needs_build(plugin, head) then
      ok, err = run_build(plugin, head)
      if not ok then
        return fail(err)
      end
      summary.built = { plugin.name }
    else
      summary.up_to_date = { plugin.name }
    end
    return summary
  elseif opts.action == "revoke" then
    ok, err = Approval.revoke(plugin, summary.host)
  elseif opts.action == "approve" or opts.action == "skip" then
    local record, why = Approval.pending(plugin, opts.token)
    if not record then
      return fail(why)
    end
    summary.target = record.review.target
    if opts.action == "skip" then
      ok, err = Approval.skip(plugin, record)
    else
      Progress.emit("rechecking", plugin.name)
      local result, reason = candidate(plugin, summary.target, nil, stage, check_job)
      if not result then
        return fail(reason)
      end
      ok, err = Approval.approve(plugin, record, result.current, result.target)
      summary.current, summary.commit = result.current, result.target
      if ok and summary.target == "current" then
        Builds.reset()
        summary.needs_build = Builds.needs_build(plugin, result.target)
      end
    end
  else
    return fail("Choose review, approve, skip or revoke")
  end
  if not ok then
    return fail(err)
  end
  summary.saved = true
  return summary
end

return M
