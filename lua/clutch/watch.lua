-- The run viewer: `rex do <clutch.rex>/bin/clutch.lua cmd=watch [job=ID]`.
--
-- Follows one background run until it ends: prints its output as it arrives, then how it ended.
-- It only reads the run's files (`clutch.manage.job`), so closing it never stops the run, and a
-- run can be watched after the fact, more than once, or not at all.
--
-- The **Plugins:** actions open it in a floating pane (`pane=true`, see `clutch.ui`). There it
-- clears the pane, colors the result, keeps the step the run is on (`clutch.manage.progress`) in
-- one status line instead of printing each, reports the run's state to Rex (OSC 7501, so the
-- tab shows it while the pane is out of sight), and waits for a key before the pane closes.
-- The pane's command sets the terminal up so keys arrive one at a time without waiting
-- (see `M.PANE_SH`): `q` or Ctrl-C closes the view while the run works, any key
-- once it has ended. Without single keys, type q then Enter at the prompt.
-- Opened in place of an operation that didn't start because this run was going (`blocked=CMD`,
-- see `UI.show_started`), it says so above the run's output.
-- Run by hand it prints the output as it is, with no escape sequences, and returns when the run
-- ends.
local Fs = require("clutch.core.fs")
local Job = require("clutch.manage.job")
local Pane = require("clutch.pane")
local Platform = require("clutch.core.platform")
local Progress = require("clutch.manage.progress")

---@class ClutchWatch
local M = {}

--- Seconds between two looks at the run's files.
M.POLL_SECONDS = Pane.POLL_SECONDS

--- Seconds to keep reading after a run recorded its result when nothing records its exit: a run
--- prints the outcome of its config reload after its last status write.
M.SETTLE_SECONDS = 1

--- Seconds between checks that an unfinished run's process still exists.
M.ALIVE_SECONDS = 5

--- Offer a way out when line input blocks and no process ID can confirm a quiet run.
M.QUIET_SECONDS = 120

--- Seconds between asking Rex for the pane's width.
M.SIZE_SECONDS = Pane.SIZE_SECONDS

--- The look at which the pane asks for keyboard focus a second time (see `Pane.focuser`).
M.REFOCUS_LOOK = Pane.REFOCUS_LOOK

--- What each command is called in the Command Palette.
M.TITLES = {
  sync = "Sync",
  install = "Install",
  update = "Update",
  ["self-update"] = "Update clutch.rex",
  clean = "Clean Unused",
  restore = "Restore from Lockfile",
  build = "Build",
  check = "Check for Updates",
  revision = "Revision Approval",
  status = "Status",
  verify = "Verify Integrity",
  health = "Health Check",
}

--- The shell command the pane runs the viewer through (see `Pane.SH`).
M.PANE_SH = Pane.SH

local ESC = Pane.ESC
local RESET, DIM = Pane.RESET, Pane.DIM
local RED, GREEN, YELLOW = Pane.RED, Pane.GREEN, Pane.YELLOW
local CLEAR_LINE = Pane.CLEAR_LINE
local SPINNER = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

M.clean = Pane.clean
M.paint = Pane.paint
M.duration = Pane.duration
M.fit = Pane.fit

--- What `path` holds from byte `offset` on, and the offset after it.
---@param path string
---@param offset integer
---@return string data
---@return integer offset
local function read_from(path, offset)
  local f = io.open(path, "rb")
  if not f then
    return "", offset
  end
  local data = f:seek("set", offset) and f:read("*a") or ""
  f:close()
  return data, offset + #data
end

--- How a run that will print nothing more ended, as the last lines to show.
---@param st table the run's status (`Job.run`)
---@param how "exit"|"finished"|"unconfirmed"|"gone"|"missing"
---@param now number
---@return boolean ok
---@return string headline
---@return string? detail
function M.outcome(st, how, now)
  if how == "missing" then
    return false, "The run's record is gone", nil
  end
  if st.state == "finished" and st.exit_code ~= nil and st.finished_at == nil then
    -- It never got as far as recording anything (`Job.run` fills this in from its exit record):
    -- whatever is above is what the `rex` CLI printed on its way out.
    return false, ("The run exited (code %s) before it started"):format(tostring(st.exit_code)), nil
  end
  if st.state == "finished" then
    local took = ""
    if type(st.started_at) == "number" and type(st.finished_at) == "number" then
      took = " in " .. M.duration(st.finished_at - st.started_at)
      if now - st.finished_at > 60 then
        took = took .. ", " .. os.date("%Y-%m-%d %H:%M", st.finished_at)
      end
    end
    return st.ok == true, (st.ok and "Done" or "Failed") .. took, nil
  end
  if st.state == "reloading" then
    local result = st.ok and "Operation succeeded" or "Operation failed"
    return false, "Reload outcome unknown", result .. ". The process exited before recording the reload outcome."
  end
  if how == "exit" then
    return false, ("The run's process exited (code %s) before recording its result"):format(tostring(st.exit_code)), nil
  end
  if how == "unconfirmed" then
    return false, "The run never reported in", "It probably failed to start."
  end
  return false, "The run's process is gone", "It ended without recording a result."
end

---@class ClutchWatchEnv: ClutchPaneEnv
---@field columns? fun(): integer? the pane's width (default: asks Rex)
---@field alive? fun(pid: number): boolean (default: `Job.alive`)

--- Follow a run until it ends. Returns 0 when it succeeded, 1 otherwise.
---@param o? {id?: string, back_client?: string, desktop_record?: string, host?: string, pane?: boolean, keys?: boolean, blocked?: string, blocked_items?: (string|ClutchPaneItem)[], follow?: boolean} follow returns a completed background job to another view
---@param env? ClutchWatchEnv
---@param refocus? fun(sleep?: fun(seconds: number)) shared across the steps of one viewer
---@return integer
---@return table? finished Only on success with a verified launcher exit.
function M.main(o, env, refocus)
  o, env = o or {}, env or {}
  local e = Pane.env(env)
  local write, sleep, now, key = e.write, e.sleep, e.now, e.key
  local columns = env.columns or function()
    return (e.size())
  end
  local alive = env.alive or Job.alive
  local pane = o.pane == true
  local keys = pane and o.keys == true
  refocus = refocus or Pane.focuser(pane, e.focus)

  local id = o.id
  if not id then
    local last = Job.last()
    id = last and last.id
  end
  ---@type table?
  local st = id and Job.run(id) or nil

  local width = 80
  local width_at = nil
  local step = nil
  local frame = 0
  local drawn = false
  local printed = 0

  local function erase()
    if drawn then
      write(CLEAR_LINE)
      drawn = false
    end
  end

  ---@param line string
  local function show(line)
    line = M.clean(line)
    local s = Progress.parse(line)
    if pane and s then
      step = s
      return
    end
    if o.follow then
      return -- the review pane renders the structured result, never the log
    end
    if pane then
      erase()
      -- The run is past the step it last reported.
      step = nil
      line = M.paint(line)
    end
    printed = printed + 1
    write(line .. "\n")
  end

  --- Redraw the status line: what the run is doing and for how long.
  ---@param state table
  local function status(state)
    local t = now()
    if not width_at or t - width_at >= M.SIZE_SECONDS then
      width = columns() or width
      width_at = t
    end
    local text = step
      or (state.state == "started" and "starting")
      or (state.state == "reloading" and "reloading the Rex config")
      or "working"
    local took = type(state.started_at) == "number" and ("  " .. M.duration(t - state.started_at)) or ""
    frame = frame % #SPINNER + 1
    -- The spinner and its space take two columns; one stays free so the line never wraps.
    text = M.fit(text, math.max(0, width - 3 - #took))
    write(CLEAR_LINE .. SPINNER[frame] .. " " .. text .. DIM .. took .. RESET)
    drawn = true
  end

  ---@param ok boolean
  local function report(ok)
    if pane then
      write(ESC .. "]7501;state=" .. (ok and "done" or "error") .. ":app=clutch.rex" .. ESC .. "\\")
    end
  end

  local function close()
    if pane and Pane.close(e, keys, refocus) then
      Pane.navigate_back(o)
    end
  end

  -- Opened in place of an operation that didn't start because this run holds the lock (see
  -- `UI.show_started`). Said first, and so that it stays true once this run has ended.
  local blocked = (st and o.blocked and M.TITLES[o.blocked])
      and (M.TITLES[o.blocked] .. " didn't start: this was running. Start it again once it is done.")
    or nil

  refocus()
  if pane then
    local title = "Plugins: " .. (M.TITLES[st and st.cmd] or "Background Run")
    write(Pane.start(Pane.host_title(title, o.host)))
    if o.blocked_items then
      -- The review pane handed us a completed decision and the task that
      -- could not start. Keep both above the other run's output.
      for _, line in ipairs(Pane.layout(o.blocked_items, math.max(1, (columns() or width) - 1))) do
        write(line .. "\n")
      end
      write(YELLOW .. "Another operation held the lock. Try again once it finishes." .. RESET .. "\n")
    elseif blocked then
      write(YELLOW .. blocked .. RESET .. "\n")
    end
    local notes = {}
    -- An earlier run, opened again: say so before its output, which may read like news.
    if st and type(st.started_at) == "number" and now() - st.started_at > 60 then
      notes[#notes + 1] = "Started " .. os.date("%Y-%m-%d %H:%M", st.started_at)
    end
    if keys and id and st and st.state ~= "finished" and not Fs.fast_file_exists(Job.exit_path(id)) then
      notes[#notes + 1] = "Runs in the background: q closes this view, not the run"
    end
    if #notes > 0 then
      write(DIM .. table.concat(notes, " · ") .. RESET .. "\n")
    end
    write("\n")
  elseif blocked then
    write(blocked .. "\n")
  end

  if not id or not st then
    write(o.id and ("No background run " .. tostring(o.id) .. "\n") or "No background run yet\n")
    report(o.id == nil)
    close()
    return o.id and 1 or 0
  end
  ---@cast id string

  if pane then
    write(ESC .. "]7501;state=working:app=clutch.rex" .. ESC .. "\\")
  end

  local offset, partial = 0, ""
  local finished_at = nil
  local alive_at = now()
  local activity_at, state = alive_at, st.state
  local has_pid = false
  local how = nil
  local log = nil
  while true do
    st = Job.run(id)
    -- Decide before reading, so output written just before the run ended is still read.
    if not st then
      how = "missing"
    elseif Fs.fast_file_exists(Job.exit_path(id)) then
      -- The launcher writes exit after the worker's final status. Our first read
      -- may have caught the previous status just before that last write.
      st = Job.run(id) or st
      how = "exit"
    elseif st.state == "finished" then
      finished_at = finished_at or now()
      if now() - finished_at >= M.SETTLE_SECONDS then
        how = "finished"
      end
    elseif st.unconfirmed then
      how = "unconfirmed"
    elseif now() - alive_at >= M.ALIVE_SECONDS then
      alive_at = now()
      local raw = Fs.read_file(Job.pid_path(id))
      local pid = raw and tonumber(raw:match("^%s*(%d+)%s*$"))
      has_pid = pid ~= nil and pid > 1
      -- Only when its exit still isn't recorded: the launcher records it right after.
      if pid and pid > 1 and not alive(pid) and not Fs.fast_file_exists(Job.exit_path(id)) then
        -- A manual run can finish while the probe is waiting, without an exit file.
        st = Job.run(id)
        if not st then
          how = "missing"
        elseif st.state ~= "finished" and not st.exited then
          how = "gone"
        end
      end
    end

    if st and type(st.log) == "string" then
      log = st.log
    end
    local data
    data, offset = read_from(log or Job.log_path(id), offset)
    partial = partial .. data
    for line in partial:gmatch("([^\n]*)\n") do
      show((line:gsub("\r$", "")))
    end
    partial = partial:match("[^\n]*$") or ""

    if how then
      break
    end
    refocus()
    if pane then
      ---@cast st -?
      if not keys and (Platform.windows or not has_pid) then
        if data ~= "" or state ~= st.state then
          activity_at, state = now(), st.state
        elseif not finished_at and now() - activity_at >= M.QUIET_SECONDS then
          -- Silence doesn't prove a run died. Pause only this viewer and let
          -- the reader decide whether to keep following the same files.
          erase()
          write(Pane.SHOW_CURSOR .. "No new output for 2 minutes. The run may still be working.\n")
          write("Enter to keep watching, q then Enter to close\n")
          local k = Pane.read_line(e.wait)
          if not k then
            return 0
          elseif k == "q" or k == "Q" then
            Pane.navigate_back(o)
            return 0
          end
          write(Pane.HIDE_CURSOR)
          activity_at = now()
        end
      end
      status(st)
    end
    if keys then
      -- Other keys are read and dropped, so none is left over for the prompt at the end.
      local k = key()
      while k ~= nil do
        if k == "q" or k == "Q" or k == "\3" or (o.follow and k == "esc") then
          erase()
          write(Pane.SHOW_CURSOR)
          Pane.navigate_back(o)
          return 0
        end
        k = key()
      end
    end
    sleep(M.POLL_SECONDS)
  end

  if partial ~= "" then
    show(partial)
  end
  erase()
  st = st or {}
  -- A run that printed nothing still has a summary when it ran in a terminal. (One that never
  -- started has one too, which says what the headline below says.)
  if printed == 0 and type(st.summary) == "string" and st.finished_at ~= nil then
    for line in st.summary:gmatch("[^\n]+") do
      show(line)
    end
  end

  ---@cast how -?
  local ok, headline, detail = M.outcome(st, how, now())
  if o.follow then
    -- The launcher creates this file before it writes the number. Allow
    -- a short window for that write, never assume an empty file is zero.
    local exit
    if ok and how == "exit" then
      for attempt = 1, 4 do
        if attempt > 1 then
          sleep(M.POLL_SECONDS)
        end
        exit = Fs.read_all(Job.exit_path(id), 32)
        if exit and exit:find("%S") then
          break
        end
      end
    end
    if ok and exit and exit:match("^%s*0%s*$") and st.id == id and st.finished_at then
      report(true)
      return 0, st
    end
    if ok then
      ok, headline = false, "Could not confirm a successful exit. Check Last Background Run."
    end
    for line in tostring(st.summary or ""):gmatch("[^\n]+") do
      write(M.clean(line) .. "\n")
    end
    if st.reload_error then
      write("Reload failed: " .. M.clean(tostring(st.reload_error)) .. "\n")
    end
  end
  if pane then
    write("\n" .. (ok and (GREEN .. "✓ ") or (RED .. "✗ ")) .. headline .. RESET .. "\n")
  else
    write(headline .. "\n")
  end
  if detail then
    write(detail .. "\n")
  end
  if not ok and log then
    write((pane and DIM or "") .. "Log: " .. M.clean(log) .. (pane and RESET or "") .. "\n")
  end
  report(ok)
  close()
  return ok and 0 or 1
end

return M
