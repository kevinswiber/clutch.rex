-- One floating pane for a review and its follow-up jobs. Closing it
-- never signals a worker. Only explicit choices can start another job.
local Approval = require("clutch.manage.approval")
local Git = require("clutch.manage.git")
local Job = require("clutch.manage.job")
local Pane = require("clutch.pane")
local Preview = require("clutch.manage.preview")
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

-- Use the same actionable rows in the picker and after each decision.
-- One plugin can have both a deferred build and a proposed update.
function M.tasks(plugins, include_optional)
  local rows, counts = {}, { reviews = 0, builds = 0, approved = 0 }
  local function add(p, kind, target, label, rank, hint)
    rows[#rows + 1] = { plugin = p, kind = kind, target = target, label = label, rank = rank, hint = hint }
    if kind ~= "optional" then
      counts[kind] = counts[kind] + 1
    end
  end
  for _, p in ipairs(plugins) do
    if p.revision and not (p.local_plugin or p.dev or p.virtual or p.me) then
      local before = #rows
      local hint, operation = M.proposal_label(p)
      if not p.installed and not hint then
        add(p, "reviews", "install", "Review install", 1)
      elseif p.installed and (p.needs_approval or p.needs_block_approval) then
        add(p, "reviews", "current", "Review installed", 1)
      end
      -- A block's own review doesn't hold the plugin, so its build can be due as well.
      if
        p.installed
        and p.needs_build
        and p.revision_grant
        and p.has_build
        and not p.revision_hold
        and not p.incomplete
      then
        add(p, "builds", nil, "Build approved revision", 2)
      end
      if hint then
        add(p, "approved", p.approved_proposal.target, "Recheck " .. operation, 3, hint)
      end
      if include_optional and before == #rows then
        if p.pin then
          add(p, "optional", "current", "Review installed", 4)
        else
          add(p, "optional", "update", "Check for changes", 4)
        end
      end
    end
  end
  table.sort(rows, function(a, b)
    if a.rank ~= b.rank then
      return a.rank < b.rank
    end
    return a.plugin.name < b.plugin.name
  end)
  return rows, counts
end

function M.task_summary(counts, reviews_in_detail)
  local parts = {}
  if counts.reviews > 0 and not reviews_in_detail then
    parts[#parts + 1] = tostring(counts.reviews) .. " to review"
  end
  if counts.approved > 0 then
    parts[#parts + 1] = tostring(counts.approved) .. " approved to apply"
  end
  if counts.builds > 0 then
    parts[#parts + 1] = tostring(counts.builds) .. " to build"
  end
  return #parts > 0 and table.concat(parts, " · ") or nil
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
    local confirm = {
      { text = p.name .. " on " .. p.host .. " · " .. targets[data.target], style = "bold" },
      { text = p.source, literal = true },
      p.target,
      "Build type: " .. Script.build_label(p.build),
      "Build hash: " .. p.build_id,
      "Submodules: " .. (p.submodules and "enabled" or "disabled"),
    }
    if p.block and p.block.program then
      confirm[#confirm + 1] = { text = "Block program: " .. p.block.program, literal = true }
      if p.block.arguments then
        confirm[#confirm + 1] = "Block arguments: hidden. Check them in your Rex config."
      end
    end
    confirm[#confirm + 1] = ""
    confirm[#confirm + 1] = "Reload can activate installed code. Builds and checkout changes require another action."
    local answer = view({
      title = "Approve this revision?",
      items = confirm,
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
  if p.block_approval then
    return prefix .. p.block_approval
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

-- A number selects a task to inspect. Only an explicitly labelled review or
-- Build can start a worker. Never derive a decision token from status.
local function task_view(view, task, host)
  local p = task.plugin
  local build = task.kind == "builds"
  local items = { task.label .. " · " .. p.name }
  if type(p.url) == "string" then
    items[#items + 1] = { text = Preview.source(p.url), literal = true }
  end
  if build then
    items[#items + 1] = p.full_commit
    items[#items + 1] = "Run the configured build for this approved checkout and reload if it changes."
  elseif task.hint then
    items[#items + 1] = p.approved_proposal.commit
    items[#items + 1] = task.hint .. " in Plugins: Manage → Manage a Plugin."
  end
  if not build then
    items[#items + 1] = "A new review can replace a pending decision. It never applies the change."
  end
  return view({
    title = "Remaining tasks · " .. host,
    items = items,
    prompt = (build and "[B] Build " or "[r] " .. task.label .. " · ") .. p.name .. "   [t] Tasks   [q] Close",
    choices = { [build and "B" or "r"] = "start", t = "back" },
    confirm = true,
  })
end

local function matching_task(tasks, previous)
  local p = previous.plugin
  for _, task in ipairs(tasks) do
    local other = task.plugin
    if
      task.kind == previous.kind
      and task.target == previous.target
      and other.name == p.name
      and other.url == p.url
      and other.full_commit == p.full_commit
      and other.revision_grant == p.revision_grant
      and (not task.hint or other.approved_proposal.commit == p.approved_proposal.commit)
    then
      return task
    end
  end
end

-- Keep the completed result even if a reload, disconnect or focus change
-- prevents a follow-up. Page numbers and shortcuts refer to this snapshot.
local function remaining(view, snapshot, seen, data, action, changed)
  local plugin = data.preview.name
  local host = data.preview.host
  -- Focus can move while a worker runs. Display the result to the owner
  -- and require focus again for details and for any follow-up job.
  local state = snapshot(true)
  local outcome, build = M.outcome(data, action, state.by_name[plugin], changed, not state.available)
  local title = plugin .. " · " .. host
  local function result()
    return { data.preview.target, "", { text = Pane.reveal(outcome), style = "bold" } }
  end
  local function stop()
    view({ title = title, items = result(), headline = "Tasks changed or unavailable. Reopen Plugin Revisions." })
  end
  if not state.owned then
    stop()
    return
  end
  local tasks = state.tasks
  local next_task, current_build
  for _, task in ipairs(tasks) do
    if task.kind == "reviews" and not seen[Spec.fold_name(task.plugin.name)] then
      if not next_task or (next_task.target == "install" and task.target == "current") then
        next_task = task
      end
    elseif task.kind == "builds" and task.plugin.name == plugin and build then
      current_build = task
    end
  end
  local first, size = 1, 5
  while true do
    local items, choices, buttons = result(), {}, {}
    items[#items + 1] = ""
    items[#items + 1] = #tasks > 0 and "Remaining · " .. M.task_summary(state.counts) or "No remaining revision tasks."
    if current_build then
      choices.B = "build"
      buttons[#buttons + 1] = "[B] Build " .. plugin
    end
    if next_task then
      choices.n = "next"
      local label = next_task.target == "install" and "Review install" or "Review next"
      buttons[#buttons + 1] = "[n] " .. label .. " · " .. next_task.plugin.name
    end
    local last = math.min(first + size - 1, #tasks)
    for i = first, last do
      local task = tasks[i]
      local key = tostring(i - first + 1)
      choices[key] = key
      items[#items + 1] = "[" .. key .. "] " .. task.label .. " · " .. task.plugin.name
    end
    if last >= first then
      buttons[#buttons + 1] = (last == first and "[1]" or "[1–" .. tostring(last - first + 1) .. "]") .. " Details"
    end
    if first > 1 then
      choices.p = "previous"
      buttons[#buttons + 1] = "[p] Previous"
    end
    if last < #tasks then
      choices.m = "more"
      buttons[#buttons + 1] = "[m] More"
    end
    buttons[#buttons + 1] = "[q] Close"
    local choice = view({ title = title, items = items, prompt = table.concat(buttons, "   "), choices = choices })
    if not choice then
      return
    elseif choice == "more" then
      first = first + size
    elseif choice == "previous" then
      first = first - size
    else
      local task = choice == "build" and current_build
        or choice == "next" and next_task
        or tasks[first + tonumber(choice) - 1]
      if tonumber(choice) then
        local fresh = snapshot()
        if not fresh.owned or not matching_task(fresh.tasks, task) then
          stop()
          return
        end
        choice = task_view(view, task, host)
        if not choice then
          return
        end
      end
      if choice ~= "back" then
        local fresh = snapshot()
        if not fresh.owned or not matching_task(fresh.tasks, task) then
          stop()
          return
        end
        return task, { title = title, items = result(), next_task = task.label .. " · " .. task.plugin.name }
      end
    end
  end
end

local function run(o, env, view, refocus, stopped)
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
  local function snapshot(allow_unfocused)
    local state = { by_name = {} }
    local ok, plugins = pcall(read_status)
    if ok and plugins then
      for _, p in ipairs(plugins) do
        state.by_name[p.name] = p
      end
      state.available = true
      local checked, owned = pcall(owns, o.back_client, o.instance, allow_unfocused)
      if checked and owned then
        state.tasks, state.counts = M.tasks(plugins)
        state.owned = true
      end
    end
    return state
  end
  local function watch(id, blocked, blocked_items)
    return (env.watch or Watch.main)({
      id = id,
      follow = not blocked,
      blocked = blocked,
      blocked_items = blocked_items,
      keys = o.keys,
      pane = true,
      host = o.host,
      back_client = o.back_client,
      desktop_record = o.desktop_record,
    }, env, refocus)
  end
  local function submit(action, data)
    if not owns(o.back_client, o.instance) then
      return nil, "The Rex connection or focused pane changed. Open the review again."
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
      if job.started ~= true and job.busy and Job.valid_id(job.blocker) then
        return nil, "Another operation held the lock", job.blocker
      end
      if job.started == false then
        return nil, job.error or "Could not start the next step"
      end
      error(job.error or "Cannot verify the next job ID", 0)
    end
    return job.id
  end
  -- The connection can change between the last status check and the
  -- worker reply. Keep the completed step visible even if this one fails.
  local function start(action, data, previous)
    local ok, id, refusal, blocker = pcall(submit, action, data)
    if ok and not refusal then
      return id
    end
    if previous then
      local items = previous.items
      table.insert(items, 1, previous.title)
      items[#items + 1] = ""
      items[#items + 1] = (refusal and "Not started" or "Start unconfirmed") .. " · " .. previous.next_task
      stopped.items = items
    end
    if blocker then
      -- The read-only viewer replaces this pane. Carry the outcome into
      -- its banner even if the blocking job is pruned before it opens.
      watch(blocker, "revision", previous and stopped.items)
      return nil
    end
    error(refusal or id, 0)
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
    seen[Spec.fold_name(o.plugin)] = true
    local checked, eligible = pcall(owns, o.back_client, o.instance, true)
    local manual_job = (not checked or not eligible) and o.job or nil
    local action = decide(view, data, o.keys, manual_job)
    if not action then
      return
    end
    o.job = nil
    local previous
    while action do
      local completed, exit = follow(start(action, data, previous), action)
      if not completed then
        return exit
      end
      if (action == "approve" or (action == "build" and completed.changed)) and not completed.reloaded then
        error("Reload could not be confirmed. Check Plugins: Status.", 0)
      end
      local task
      task, previous = remaining(view, snapshot, seen, data, action, completed.changed)
      if not task then
        return
      end
      local p = task.plugin
      o.plugin = p.name
      if task.kind == "builds" then
        -- Like the picker, use only the selected installed grant. The worker
        -- checks it against the checkout under a new operation lock.
        action = "build"
        data = {
          target = "current",
          grant = p.revision_grant,
          preview = { name = p.name, target = p.full_commit, host = data.preview.host },
        }
      else
        o.review = task.target
        o.job = start("review", nil, previous)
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
  local stopped = {
    title = "Plugin review stopped",
    items = {},
    mark = "fail",
    headline = "Check Last Background Run before retrying.",
  }
  local ok, result = pcall(run, o, input, view, refocus, stopped)
  finish()
  if not ok then
    stopped.items[#stopped.items + 1] = Pane.reveal(tostring(result))
    view(stopped)
  end
  if dismissed then
    Pane.navigate_back(o)
  end
  return ok and (result or 0) or 1
end

return M
