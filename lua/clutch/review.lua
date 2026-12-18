-- One floating pane for a review and its follow-up jobs. Closing it
-- never signals a worker. Only explicit choices can start another job.
local Approval = require("clutch.manage.approval")
local Git = require("clutch.manage.git")
local Job = require("clutch.manage.job")
local Pane = require("clutch.pane")
local Spec = require("clutch.core.spec")
local Util = require("clutch.core.util")
local Watch = require("clutch.watch")

local M = {}
local targets = { current = "Installed revision", install = "Install", update = "Update", restore = "Restore" }

-- The picker can receive an older host's status. Only offer a recheck
-- of a known proposal type. The ordinary checkout action stays separate.
function M.proposal_label(p)
  local a = p.approved_proposal
  if type(a) == "table" and a.target ~= "current" and targets[a.target] and Git.is_full_sha(a.commit) then
    return "Last approved " .. a.commit:sub(1, 12) .. " · Run " .. targets[a.target] .. " separately",
      targets[a.target]
  end
end

local function same_name(a, b)
  return type(a) == "string" and type(b) == "string" and Spec.fold_name(a) == Spec.fold_name(b)
end

-- The worker bound the token to these bytes under the lock. A summary,
-- even from the right job, is never input to a decision.
function M.decode(st, request)
  local display = st.review
  if type(display) ~= "table" or not Job.valid_id(request.job) or st.id ~= request.job then
    return nil
  end
  local token = Approval.pane_token(st.id, display.nonce, display.body)
  if not token or token ~= display.token then
    return nil
  end
  local data = Util.json_decode(display.body, { strict = true, max_depth = 10, max_values = 4096 })
  local p = type(data) == "table" and data.preview
  if
    type(p) ~= "table"
    or type(data.site) ~= "string"
    or data.site ~= request.site
    or data.target ~= request.review
    or not targets[data.target]
    or not same_name(p.name, request.plugin)
    or p.name ~= st.plugin
    or type(p.host) ~= "string"
    or not Git.is_full_sha(p.target)
    or type(data.grant) ~= "string"
    or #data.grant ~= 64
    or type(p.build_id) ~= "string"
    or (data.target == "current" and p.current ~= p.target)
  then
    return nil
  end
  if p.up_to_date then
    if data.target ~= "update" or p.current ~= p.target or p.from_empty then
      return nil
    end
  elseif p.approved_for then
    if data.target == "current" or p.approved_for ~= data.target or p.current == p.target then
      return nil
    end
  else
    data.token = token
  end
  return data
end

local function decide(view, data, keys, manual_job)
  local p = data.preview
  local title = targets[data.target] .. " · " .. p.name .. " · " .. p.host
  local Script = require("clutch.script")
  local items = Script.review_lines(p)
  if p.up_to_date then
    view({ title = "Check for changes · " .. p.name .. " · " .. p.host, items = items })
    return nil
  end
  if p.approved_for then
    view({ title = title, items = items })
    return nil
  end
  if p.build ~= "none" then
    table.insert(
      items,
      1,
      { text = "Check the build command in your Rex config. Arguments are hidden.", style = "dim" }
    )
  end
  if manual_job then
    table.insert(
      items,
      1,
      "Use the token in this run's log under Plugins: Manage → Manage a Plugin → Revision Approval."
    )
    table.insert(items, 2, (Pane.reveal(Job.log_path(manual_job))))
    view({ title = title, items = items, headline = "Read-only review. No decision submitted." })
    return nil
  end
  while true do
    local action = view({
      title = title,
      items = items,
      headline = "Skip dismisses this review. Close leaves it pending.",
      prompt = "[a] Approve   [s] Skip this review   [q] Close",
      choices = { a = "approve", s = "skip" },
    })
    if action ~= "approve" then
      return action
    end
    local answer = view({
      title = "Approve this revision?",
      items = {
        { text = p.name .. " on " .. p.host .. " · " .. targets[data.target], style = "bold" },
        { text = p.source, literal = true },
        p.target,
        "Build type: " .. Script.build_label(p.build),
        "Build hash: " .. p.build_id,
        "Submodules: " .. (p.submodules and "enabled" or "disabled"),
        "",
        "Reload can activate installed code. Builds and checkout changes require another action.",
      },
      prompt = keys and "[y] Approve   [n] Back   [q] Close" or "Type approve to confirm   [n] Back   [q] Close",
      choices = { [keys and "y" or "approve"] = "approve", n = "back" },
      confirm = true,
    })
    if answer ~= "back" then
      return answer
    end
  end
end

-- The build record describes disk. Only the server can say whether the
-- reloaded plugin is active, lazy, disabled or still held for another reason.
function M.outcome(data, action, plugin, changed, unavailable)
  if action == "skip" then
    return "Skipped this review. Earlier approvals are unchanged."
  end
  if data.target ~= "current" then
    return "Approved. No checkout changed. Run "
      .. targets[data.target]
      .. " separately. It resolves the target again and requires an approved revision."
  end
  local prefix = action == "build" and (changed and "Built. " or "Already built. ") or "Approved. "
  if unavailable then
    return prefix .. "Current state unavailable. Check Plugins: Status."
  end
  local p = plugin
  if not p or not p.installed then
    return prefix .. "Plugin unavailable. Check Plugins: Status."
  end
  if p.revision_hold or p.incomplete then
    return prefix .. (p.revision_hold or p.incomplete)
  end
  if p.full_commit ~= data.preview.target or p.revision_grant ~= data.grant then
    return prefix .. "The checkout or approval changed. Review again."
  end
  if p.has_build and p.needs_build then
    return prefix .. "Build required.", true
  end
  if p.error or p.dependency_hold or p.held_back then
    return prefix .. tostring(p.error or p.dependency_hold or p.held_back_reason or "Held back. Check Plugins: Status.")
  end
  if p.loaded then
    return prefix .. "Active."
  elseif p.cond == false then
    return prefix .. "Disabled by the plugin condition."
  elseif p.lazy then
    return prefix .. "Ready on demand."
  end
  return prefix .. "Check Plugins: Status for loading details."
end

local function run(o, env, view, refocus)
  local seen = {}
  local owns = env.owns or Pane.owns_viewer
  -- Moving to another pane during a job doesn't undo its result. Status
  -- may be read without focus, but only from this installation.
  local function read_status()
    if (env.same_server or Pane.same_server)(o.instance) then
      local status = (env.invoke or rex.invoke)("clutch_status", {})
      if type(status) == "table" and status.review_site == o.site and type(status.plugins) == "table" then
        return status.plugins
      end
    end
  end
  local function watch(id, blocked)
    return (env.watch or Watch.main)({
      id = id,
      follow = not blocked,
      blocked = blocked,
      keys = o.keys,
      pane = true,
      host = o.host,
      back_client = o.back_client,
      desktop_record = o.desktop_record,
    }, env, refocus)
  end
  local function start(action, data)
    if not owns(o.back_client, o.instance) then
      error("The Rex connection or focused pane changed. Open the review again.", 0)
    end
    local job, err = (env.invoke or rex.invoke)("clutch_revision", {
      action = action,
      plugin = o.plugin,
      site = o.site,
      target = action == "review" and o.review or nil,
      token = data and action ~= "build" and data.token or nil,
      grant = data and action == "build" and data.grant or nil,
    })
    if type(job) ~= "table" then
      error(tostring(err or "The selected host did not answer. Check its status before retrying."), 0)
    end
    if job.started ~= true or not Job.valid_id(job.id) then
      if job.busy and Job.valid_id(job.blocker) then
        watch(job.blocker, "revision")
        return nil
      end
      error(job.error or "Could not start the next step", 0)
    end
    return job.id
  end
  local function follow(id, action)
    if not id then
      return nil
    end
    local code, st = watch(id)
    if not st then
      return nil, code -- closed or the viewer already showed the failure
    end
    if
      st.id ~= id
      or st.cmd ~= "revision"
      or st.state ~= "finished"
      or st.ok ~= true
      or st.action ~= action
      or not same_name(st.plugin, o.plugin)
    then
      error("The result does not match this review. Check Plugins: Status.", 0)
    end
    return st
  end
  while o.job do
    local st, code = follow(o.job, "review")
    if not st then
      return code
    end
    local data = M.decode(st, o)
    if not data then
      error("Cannot verify this review. Start a new review on this host.", 0)
    end
    o.plugin = data.preview.name
    seen[o.plugin] = true
    local checked, eligible = pcall(owns, o.back_client, o.instance, true)
    local manual_job = (not checked or not eligible) and o.job or nil
    local action = decide(view, data, o.keys, manual_job)
    if not action then
      return
    end
    o.job = nil
    while action do
      local completed, exit = follow(start(action, data), action)
      if not completed then
        return exit
      end
      if (action == "approve" or (action == "build" and completed.changed)) and not completed.reloaded then
        error("Reload could not be confirmed. Check Plugins: Status.", 0)
      end
      local ok, plugins = pcall(read_status)
      local plugin, next_plugin
      for _, p in ipairs(ok and plugins or {}) do
        if p.name == o.plugin then
          plugin = p
        elseif not next_plugin and p.revision and p.needs_approval and not seen[p.name] then
          next_plugin = p
        end
      end
      local outcome, build = M.outcome(data, action, plugin, completed.changed, not ok or not plugins)
      local choices, buttons = {}, {}
      if build then
        choices.B = "build"
        buttons[#buttons + 1] = "[B] Build " .. o.plugin
      end
      if next_plugin then
        choices.n = "next"
        buttons[#buttons + 1] = "[n] Review next · " .. next_plugin.name
      end
      buttons[#buttons + 1] = "[q] Close"
      action = view({
        title = o.plugin .. " · " .. data.preview.host,
        items = { data.preview.target, "", { text = Pane.reveal(outcome), style = "bold" } },
        prompt = table.concat(buttons, "   "),
        choices = choices,
      })
      if action == "next" and next_plugin then
        o.plugin, o.review = next_plugin.name, "current"
        o.job = start("review")
        action = nil
      end
    end
  end
end

function M.main(o, env)
  local input, finish = Pane.review_input(env or {}, o.keys)
  local dismissed = false
  local refocus = Pane.focuser(o.pane, Pane.env(input).focus)
  local function view(v)
    local closed, choice = Pane.view(v, o, input, refocus)
    dismissed = closed and not choice
    return choice
  end
  local ok, result = pcall(run, o, input, view, refocus)
  finish()
  if not ok then
    view({
      title = "Plugin review stopped",
      items = { (Pane.reveal(tostring(result))) },
      mark = "fail",
      headline = "Check Last Background Run before retrying.",
    })
  end
  if dismissed then
    Pane.navigate_back(o)
  end
  return ok and (result or 0) or 1
end

return M
