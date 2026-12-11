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
-- (`keys=true`, see `M.PANE_SH`): `q` or Ctrl-C closes the view while the run works, any key
-- once it has ended. Without that it waits for Enter.
-- Run by hand it prints the output as it is, with no escape sequences, and returns when the run
-- ends.
local Fs = require("clutch.core.fs")
local Job = require("clutch.manage.job")
local Progress = require("clutch.manage.progress")

---@class ClutchWatch
local M = {}

--- Seconds between two looks at the run's files.
M.POLL_SECONDS = 0.1

--- Seconds to keep reading after a run recorded its result when nothing records its exit: a run
--- prints the outcome of its config reload after its last status write.
M.SETTLE_SECONDS = 1

--- Seconds between checks that an unfinished run's process still exists.
M.ALIVE_SECONDS = 5

--- Seconds between asking Rex for the pane's width.
M.SIZE_SECONDS = 2

--- The look at which the pane asks for keyboard focus a second time (the first is at the
--- start): about half a second in. See `refocus` in `M.main`.
M.REFOCUS_LOOK = 6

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
  status = "Status",
  verify = "Verify Integrity",
  health = "Health Check",
}

--- The shell command the pane runs the viewer through (`sh -c PANE_SH sh rex ... cmd=watch`).
--- `stty` makes reads return at once, with a key or without (`min 0 time 0`), and stops the
--- terminal echoing what is typed over the status line; then the viewer may poll for keys
--- (`keys=true`). Ctrl-C still interrupts (`isig` stays on). If `stty` fails, the viewer runs
--- without keys and waits for Enter at the end.
M.PANE_SH = 'if stty -icanon -echo min 0 time 0 2>/dev/null; then exec "$@" keys=true; else exec "$@"; fi'

local ESC = "\27"
local RESET, BOLD, DIM = ESC .. "[0m", ESC .. "[1m", ESC .. "[2m"
local RED, GREEN, YELLOW = ESC .. "[31m", ESC .. "[32m", ESC .. "[33m"
local CLEAR_LINE = "\r" .. ESC .. "[2K"
local SPINNER = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

--- The color of a summary line's label (see `add` in `clutch.script`).
local LABELS = {
  installed = GREEN,
  updated = GREEN,
  restored = GREEN,
  built = GREEN,
  removed = GREEN,
  ok = GREEN,
  FAILED = RED,
  failed = RED,
  ISSUE = RED,
  ERROR = RED,
  BUSY = RED,
  shell = YELLOW,
  ["held back"] = YELLOW,
  outdated = YELLOW,
  build = YELLOW,
  touched = YELLOW,
  changed = YELLOW,
  warning = YELLOW,
  WARN = YELLOW,
  ["would rm"] = YELLOW,
  current = DIM,
  unchanged = DIM,
  pinned = DIM,
  skipped = DIM,
  unused = DIM,
  disabled = DIM,
  INFO = DIM,
  OK = GREEN,
}

--- `line` without control characters (tabs stay). A run's output quotes text that plugins
--- control, such as commit subjects and git's error messages; none of it may drive the terminal.
---@param line string
---@return string
function M.clean(line)
  return (line:gsub("%c", function(c)
    return c == "\t" and c or ""
  end))
end

--- `line` colored for the pane.
---@param line string
---@return string
function M.paint(line)
  if line:sub(1, 2) == "  " and line:sub(13, 13) == " " then
    local label = line:sub(3, 12):gsub("%s+$", "")
    local color = LABELS[label]
    if color then
      return "  " .. color .. line:sub(3, 12) .. RESET .. line:sub(13)
    end
  end
  if line:find("^clutch%.rex %S+ %(config ") or line == "  nothing to do" or line == "Reloaded the Rex config." then
    return DIM .. line .. RESET
  end
  if line:find("^Could not reload the Rex config") then
    return RED .. line .. RESET
  end
  if line:find("^Not reloading the Rex config") then
    return YELLOW .. line .. RESET
  end
  return line
end

--- "42s" or "3m05s".
---@param seconds number
---@return string
function M.duration(seconds)
  seconds = math.max(0, math.floor(seconds))
  if seconds < 60 then
    return ("%ds"):format(seconds)
  end
  return ("%dm%02ds"):format(math.floor(seconds / 60), seconds % 60)
end

--- `text` cut to at most `max` bytes without splitting a UTF-8 character.
---@param text string
---@param max integer
---@return string
function M.fit(text, max)
  if #text <= max then
    return text
  end
  if max < 1 then
    return ""
  end
  local cut = max
  while cut > 0 do
    local b = text:byte(cut + 1)
    if not b or b < 128 or b >= 192 then
      break
    end
    cut = cut - 1
  end
  return text:sub(1, cut)
end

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

--- The width of the pane this runs in, when Rex says.
---@return integer?
local function pane_columns()
  local block = os.getenv("REX_BLOCK")
  if type(rex) ~= "table" or not block or block == "" then
    return nil
  end
  local ok, size = pcall(function()
    return rex.block.call("com.superlogical.terminal", "size", { block_id = block })
  end)
  if ok and type(size) == "table" and type(size.columns) == "number" and size.columns > 0 then
    return size.columns
  end
  return nil
end

--- Give the pane this runs in keyboard focus.
local function default_focus()
  local block = os.getenv("REX_BLOCK")
  if type(rex) ~= "table" or not block or block == "" then
    return
  end
  pcall(function()
    return rex.session.focus_block({ block_id = block })
  end)
end

---@param seconds number
local function default_sleep(seconds)
  if type(rex) == "table" and type(rex.sleep) == "function" then
    rex.sleep(seconds)
  elseif os.execute then
    os.execute(("sleep %s"):format(seconds))
  end
end

---@param text string
local function default_write(text)
  io.stdout:write(text)
  io.stdout:flush()
end

local function default_wait()
  local _ = io.read("*l")
end

--- The next key typed, or nil when there is none (the terminal is set up by `M.PANE_SH`).
---@return string?
local function default_key()
  return io.read(1)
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
  if how == "exit" then
    return false, ("The run's process exited (code %s) before recording its result"):format(tostring(st.exit_code)), nil
  end
  if how == "unconfirmed" then
    return false, "The run never reported in", "It probably failed to start."
  end
  return false, "The run's process is gone", "It ended without recording a result."
end

---@class ClutchWatchEnv
---@field write? fun(text: string) where output goes (default: stdout)
---@field sleep? fun(seconds: number) wait between looks (default: `rex.sleep`)
---@field wait? fun() block until the pane may close (default: read a line)
---@field key? fun(): string? the next key typed, or nil at once when there is none
---@field focus? fun() give the pane keyboard focus (default: asks Rex)
---@field now? fun(): number seconds (default: `os.time`)
---@field columns? fun(): integer? the pane's width (default: asks Rex)
---@field alive? fun(pid: number): boolean (default: `Job.alive`)

--- Follow a run until it ends. Returns 0 when it succeeded, 1 otherwise.
---@param o? {id?: string, pane?: boolean, keys?: boolean} the run (default: the latest), whether this is the pane, and whether it may poll for keys
---@param env? ClutchWatchEnv
---@return integer
function M.main(o, env)
  o, env = o or {}, env or {}
  local write = env.write or default_write
  local sleep = env.sleep or default_sleep
  local now = env.now or os.time
  local columns = env.columns or pane_columns
  local alive = env.alive or Job.alive
  local pane = o.pane == true
  local keys = pane and o.keys == true
  local key = env.key or default_key
  local focus = env.focus or default_focus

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

  local looks = 0
  --- Ask for keyboard focus, at the start and once more a little later. The pane is opened
  --- with focus, but when a Command Palette prompt started it (Plugins: Manage…), the Rex app
  --- hands focus back to the pane the palette was opened from as the prompt closes, just
  --- after the pane appears. An action can't wait that out (it has no timer), so the pane
  --- takes focus itself: it starts a moment after the prompt closed, and asks again in case
  --- that was still too early. Never after that: later, where focus is is the user's choice.
  local function refocus()
    looks = looks + 1
    if pane and (looks == 1 or looks == M.REFOCUS_LOOK) then
      focus()
    end
  end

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
    if not pane then
      return
    end
    write(ESC .. "[?25h" .. DIM .. "Press " .. (keys and "any key" or "Enter") .. " to close" .. RESET .. "\n")
    if not keys then
      -- Never fails the viewer: stdin may be closed.
      pcall(env.wait or default_wait)
      return
    end
    -- Sleeping between looks, so Ctrl-C ends this as it ends the run loop.
    while key() == nil do
      refocus()
      sleep(M.POLL_SECONDS)
    end
  end

  refocus()
  if pane then
    local title = "Plugins: " .. (M.TITLES[st and st.cmd] or "Background Run")
    write(ESC .. "[2J" .. ESC .. "[H" .. ESC .. "[?25l" .. ESC .. "]2;" .. title .. ESC .. "\\")
    write(BOLD .. title .. RESET .. "\n")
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
  local how = nil
  local log = nil
  while true do
    st = Job.run(id)
    -- Decide before reading, so output written just before the run ended is still read.
    if not st then
      how = "missing"
    elseif Fs.fast_file_exists(Job.exit_path(id)) then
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
      local pid = raw and tonumber(raw:match("^%s*(%d+)"))
      -- Only when its exit still isn't recorded: the launcher records it right after.
      if pid and pid > 1 and not alive(pid) and not Fs.fast_file_exists(Job.exit_path(id)) then
        how = "gone"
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
      status(st)
    end
    if keys then
      -- Other keys are read and dropped, so none is left over for the prompt at the end.
      local k = key()
      while k ~= nil do
        if k == "q" or k == "Q" or k == "\3" then
          erase()
          write(ESC .. "[?25h")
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
  if pane then
    write("\n" .. (ok and (GREEN .. "✓ ") or (RED .. "✗ ")) .. headline .. RESET .. "\n")
  else
    write(headline .. "\n")
  end
  if detail then
    write(detail .. "\n")
  end
  if not ok and log then
    write((pane and DIM or "") .. "Log: " .. log .. (pane and RESET or "") .. "\n")
  end
  report(ok)
  close()
  return ok and 0 or 1
end

return M
