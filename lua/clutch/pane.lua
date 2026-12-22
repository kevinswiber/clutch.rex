-- What the viewers in the floating pane share (`clutch.watch`, `clutch.report`): the command
-- that sets the pane's terminal up, cleaning and coloring a line, wrapping it to the pane's
-- width, keyboard focus, and a screen that shows a list of lines and scrolls when the list is
-- taller than the pane.
--
-- Everything a viewer prints goes through `M.clean` first: the text quotes what plugins
-- control (commit subjects, git's messages, error text), and none of it may drive the terminal.
local Platform = require("clutch.core.platform")
local Util = require("clutch.core.util")

---@class ClutchPane
local M = {}

--- Seconds between two looks (at a run's files, or for a key).
M.POLL_SECONDS = 0.1

--- Seconds between asking Rex for the pane's size.
M.SIZE_SECONDS = 2

--- The look at which a pane asks for keyboard focus a second time (the first is at the start):
--- about half a second in. See `M.focuser`.
M.REFOCUS_LOOK = 6

--- The shell command the pane runs a viewer through (`sh -c SH sh rex ... cmd=watch`).
--- `stty` makes reads return at once, with a key or without (`min 0 time 0`), and stops the
--- terminal echoing what is typed. Send the result in the environment since
--- Rex rejects an extra keys=true argument alongside --args. Ctrl-C still
--- interrupts (`isig` stays on). If `stty` fails, the viewer uses line input.
M.SH =
  'if stty -icanon -echo min 0 time 0 2>/dev/null; then export CLUTCH_PANE_KEYS=1; else export CLUTCH_PANE_KEYS=0; fi; exec "$@"'

--- The terminal command for a report or run, including the Unix single-key setup.
---@param argv string[]
function M.command(argv)
  if Platform.windows then
    return argv
  end
  return { "/bin/sh", "-c", M.SH, "sh", unpack(argv) }
end

local ESC = "\27"
M.ESC = ESC
M.RESET, M.BOLD, M.DIM = ESC .. "[0m", ESC .. "[1m", ESC .. "[2m"
M.RED, M.GREEN, M.YELLOW = ESC .. "[31m", ESC .. "[32m", ESC .. "[33m"
M.CLEAR_LINE = "\r" .. ESC .. "[2K"
M.SHOW_CURSOR, M.HIDE_CURSOR = ESC .. "[?25h", ESC .. "[?25l"
local RESET, BOLD, DIM = M.RESET, M.BOLD, M.DIM
local RED, GREEN, YELLOW = M.RED, M.GREEN, M.YELLOW

--- Cursor home, erase to the end of the line, erase to the end of the screen.
local HOME, EOL, BELOW = ESC .. "[H", ESC .. "[K", ESC .. "[J"
--- The alternate screen, where the wheel scrolls the view (`?1007`) instead of the terminal's
--- history; and no wrapping at the right edge, so a line this module measured too short (a
--- character wider than it thought) is clipped instead of pushing the rows below it down.
local ALT_ON, ALT_OFF = ESC .. "[?1049h", ESC .. "[?1049l"
local WHEEL_ON, WHEEL_OFF = ESC .. "[?1007h", ESC .. "[?1007l"
local WRAP_OFF, WRAP_ON = ESC .. "[?7l", ESC .. "[?7h"

--- Names for an item's `style` and `label`. `plain` is no color at all: for a label that would
--- otherwise get the color `LABELS` has for its text.
local STYLES = { bold = BOLD, dim = DIM, red = RED, green = GREEN, yellow = YELLOW, plain = "" }

--- The color of a summary line's label (see `add` in `clutch.script` and `clutch.report`).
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

--- Whether the character with code point `cp` formats text without showing: zero width, a
--- direction override, a line separator, a tag. A reader can't see these, and in code they can
--- change what it means or the order it appears in.
---@param cp integer
---@return boolean
local function formats(cp)
  return cp == 0xAD
    or cp == 0x61C
    or cp == 0x180E
    or (cp >= 0x200B and cp <= 0x200F)
    or (cp >= 0x2028 and cp <= 0x202E)
    or (cp >= 0x2060 and cp <= 0x206F)
    or cp == 0xFEFF
    or (cp >= 0xE0000 and cp <= 0xE007F)
end

--- `line` with `hidden(bytes, code)` in place of everything that doesn't show as text: a control
--- character (C0 and DEL; tabs stay), a byte that isn't part of a well-formed UTF-8 character
--- (for these `bytes` is the one byte and `code` nil), a C1 control (U+0080 to U+009F, which
--- some terminals take as the start of an escape sequence, as they take the bare bytes 0x80 to
--- 0x9F), and with `invisible` a character that formats text without showing (for these `bytes`
--- is the character and `code` its code point).
---@param line string
---@param hidden fun(bytes: string, code: integer?): string
---@param invisible? boolean
---@return string
local function scan(line, hidden, invisible)
  local out = {}
  local i, n = 1, #line
  while i <= n do
    local b = line:byte(i)
    if b < 128 then
      if b == 9 or (b >= 32 and b ~= 127) then
        out[#out + 1] = string.char(b)
      else
        out[#out + 1] = hidden(string.char(b), nil)
      end
      i = i + 1
    else
      -- How long the character is by its first byte; 0 for a byte that can't start one.
      local len = (b >= 194 and b < 224 and 2) or (b >= 224 and b < 240 and 3) or (b >= 240 and b < 245 and 4) or 0
      local ok = len > 0 and i + len - 1 <= n
      local code = len == 2 and (b - 192) or len == 3 and (b - 224) or (b - 240)
      if ok then
        for j = i + 1, i + len - 1 do
          local c = line:byte(j)
          if c < 128 or c > 191 then
            ok = false
            break
          end
          code = code * 64 + (c - 128)
        end
      end
      if ok then
        -- Not an overlong form, a surrogate, or past U+10FFFF.
        local b2 = line:byte(i + 1)
        if (b == 224 and b2 < 160) or (b == 237 and b2 > 159) or (b == 240 and b2 < 144) or (b == 244 and b2 > 143) then
          ok = false
        end
      end
      if not ok then
        out[#out + 1] = hidden(string.char(b), nil)
        i = i + 1
      else
        local char = line:sub(i, i + len - 1)
        if code < 160 or (invisible and formats(code)) then
          out[#out + 1] = hidden(char, code)
        else
          out[#out + 1] = char
        end
        i = i + len
      end
    end
  end
  return table.concat(out)
end

--- Check the same UTF-8 boundaries as reveal, including bytes past the review line limit.
---@param text string
---@return boolean
function M.valid_utf8(text)
  local valid = true
  scan(text, function(bytes, code)
    if not code and bytes:byte() >= 128 then
      valid = false
    end
    return ""
  end)
  return valid
end

local function nothing()
  return ""
end

--- `line` with nothing in it that could drive a terminal: no control characters (C0 and DEL;
--- tabs stay), no C1 controls, and no byte that isn't part of a well-formed UTF-8 character
--- (see `scan`). What is left is printable text.
---@param line string
---@return string
function M.clean(line)
  if not line:find("[^\32-\126]") then
    -- Printable ASCII only: nothing to drop.
    return line
  end
  return scan(line, nothing)
end

--- `line` for someone who has to see all of it (a shell hook, read before it is approved):
--- what `M.clean` would drop is written out instead, `\x1b` for a byte and `\u{9b}` for a
--- character, and so are the characters that format text without showing (`\u{202e}`). Tabs
--- become spaces up to the next multiple of eight columns, so the line is as wide as it is
--- counted. The result is clean. Also returns how many things were written out.
---@param line string
---@return string text
---@return integer written_out
function M.reveal(line)
  if not line:find("[^\32-\126]") then
    return line, 0
  end
  local count = 0
  local text = scan(line, function(bytes, code)
    count = count + 1
    if code then
      return ("\\u{%x}"):format(code)
    end
    return ("\\x%02x"):format(bytes:byte())
  end, true)
  if text:find("\t", 1, true) then
    local out, column = {}, 0
    for piece, tab in text:gmatch("([^\t]*)(\t?)") do
      out[#out + 1] = piece
      column = column + M.width(piece)
      if tab ~= "" then
        local stop = 8 - column % 8
        out[#out + 1] = string.rep(" ", stop)
        column = column + stop
      end
    end
    text = table.concat(out)
  end
  return text, count
end

--- A viewer gets the session host's display name only, never a server address to connect to.
function M.host_title(title, host)
  return type(host) == "string" and ("Remote · " .. M.reveal(host) .. " · " .. title) or title
end

--- Whether `line` is laid out as a summary line: two spaces, a label of ten columns, a space.
---@param line string
---@return boolean
local function labeled(line)
  return line:sub(1, 2) == "  " and line:sub(13, 13) == " " and line:sub(3, 12):find("%S") ~= nil
end

--- `line` colored for the pane: the label of a summary line (in `color`, else by what the label
--- says), and the lines a run prints around its summary.
---@param line string
---@param color? string an escape sequence
---@return string
function M.paint(line, color)
  if labeled(line) then
    color = color or LABELS[(line:sub(3, 12):gsub("%s+$", ""))]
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

--- The character of `text` that starts at byte `i`: how many bytes and how many columns it
--- takes. Two columns for East Asian wide characters and for everything past the Basic
--- Multilingual Plane (emoji); one for the rest, which is wrong for a few (combining marks).
---@param text string
---@param i integer
---@return integer bytes
---@return integer columns
local function char_at(text, i)
  local b = text:byte(i)
  if b < 192 then
    -- ASCII, or a stray continuation byte.
    return 1, 1
  elseif b < 224 then
    return 2, 1
  elseif b < 240 then
    local b2, b3 = text:byte(i + 1) or 128, text:byte(i + 2) or 128
    local cp = (b - 224) * 4096 + (b2 - 128) * 64 + (b3 - 128)
    local wide = (cp >= 0x1100 and cp <= 0x115F)
      or (cp >= 0x2E80 and cp <= 0xA4CF)
      or (cp >= 0xAC00 and cp <= 0xD7A3)
      or (cp >= 0xF900 and cp <= 0xFAFF)
      or (cp >= 0xFE30 and cp <= 0xFE4F)
      or (cp >= 0xFF00 and cp <= 0xFF60)
      or (cp >= 0xFFE0 and cp <= 0xFFE6)
    return 3, wide and 2 or 1
  end
  return 4, 2
end

--- How many columns `text` takes (see `char_at`).
---@param text string
---@return integer
function M.width(text)
  local i, columns = 1, 0
  while i <= #text do
    local bytes, w = char_at(text, i)
    i, columns = i + bytes, columns + w
  end
  return columns
end

--- How many bytes of `text` fit in `columns` columns.
---@param text string
---@param columns integer
---@return integer
local function bytes_in(text, columns)
  local i, used = 1, 0
  while i <= #text do
    local bytes, w = char_at(text, i)
    if used + w > columns then
      break
    end
    i, used = i + bytes, used + w
  end
  return i - 1
end

--- `text` cut to at most `columns` columns (see `char_at`), never inside a character.
---@param text string
---@param columns integer
---@return string
function M.fit(text, columns)
  return text:sub(1, bytes_in(text, columns))
end

--- How far the lines after the first are indented when `text` is wrapped: under the text of a
--- summary line (past its label), else as far as `text` itself is.
---@param text string
---@return integer
function M.indent_of(text)
  if labeled(text) then
    return 13
  end
  return #text:match("^ *")
end

--- `text` in pieces of at most `width` columns, broken at spaces where there are any; the
--- pieces after the first start with `indent` spaces.
---@param text string one line, already clean
---@param width integer
---@param indent? integer
---@return string[]
function M.wrap(text, width, indent)
  width = math.max(8, width)
  indent = math.min(indent or 0, math.floor(width / 2))
  local out = {}
  local prefix, rest = "", text
  -- Never break inside the first piece's own indent (its label, on a summary line).
  local keep = indent
  while M.width(rest) > width - #prefix do
    local cut = bytes_in(rest, width - #prefix)
    if rest:sub(cut + 1, cut + 1) ~= " " then
      -- The last space before the cut, when there is one worth breaking at.
      local at = rest:sub(1, cut):match("^.*() ")
      if at and at > keep + 1 then
        cut = at - 1
      end
    end
    cut = math.max(cut, 1)
    out[#out + 1] = prefix .. (rest:sub(1, cut):gsub(" +$", ""))
    rest = rest:sub(cut + 1):gsub("^ +", "")
    prefix, keep = string.rep(" ", indent), 0
  end
  out[#out + 1] = prefix .. rest
  return out
end

---@class ClutchPaneItem
---@field text string one line
---@field style? "bold"|"dim"|"red"|"green"|"yellow" for the whole line
---@field label? "bold"|"dim"|"red"|"green"|"yellow"|"plain" for the label of a summary line (default: by what it says)
---@field indent? integer how far wrapped lines are indented (default: `M.indent_of`)
---@field literal? boolean preserve every space within the text column

-- Source text is data. Word wrapping would drop spaces on either
-- side of a break, including spaces inside a quoted string. Keep
-- continuations out of the column reserved for the review's labels.
local function literal_rows(text, width, indent)
  local rows, start, pos, used = {}, 1, 1, 0
  width = math.max(8, width)
  local prefix = ""
  local gutter = string.rep(" ", math.min(indent, math.floor(width / 2)))
  while pos <= #text do
    local bytes, columns = char_at(text, pos)
    if used + columns > width then
      rows[#rows + 1] = prefix .. text:sub(start, pos - 1)
      prefix, start, used = gutter, pos, #gutter
    end
    pos, used = pos + bytes, used + columns
  end
  rows[#rows + 1] = prefix .. text:sub(start)
  return rows
end

--- The screen rows that show `items`, cleaned, wrapped to `width` columns, and colored.
---@param items (string|ClutchPaneItem)[]
---@param width integer
---@return string[]
function M.layout(items, width)
  local out = {}
  for _, item in ipairs(items) do
    local it = type(item) == "table" and item or { text = item }
    local text = M.clean(tostring(it.text))
    local wrap = it.literal and literal_rows or M.wrap
    for i, piece in ipairs(wrap(text, width, it.indent or M.indent_of(text))) do
      if it.style and STYLES[it.style] then
        piece = piece == "" and piece or (STYLES[it.style] .. piece .. RESET)
      elseif i == 1 and it.label ~= "plain" then
        piece = M.paint(piece, it.label and STYLES[it.label] or nil)
      end
      out[#out + 1] = piece
    end
  end
  return out
end

--- What clears the pane and starts a view: the terminal's title and the title line.
---@param title string
---@return string
function M.start(title)
  title = M.clean(title)
  return ESC .. "[2J" .. HOME .. M.HIDE_CURSOR .. ESC .. "]2;" .. title .. ESC .. "\\" .. BOLD .. title .. RESET .. "\n"
end

--- The size of the pane this runs in, when Rex says.
---@return integer? columns
---@return integer? rows
local function default_size()
  local block = os.getenv("REX_BLOCK")
  if type(rex) ~= "table" or not block or block == "" then
    return nil, nil
  end
  local ok, size = pcall(function()
    return rex.block.call("com.superlogical.terminal", "size", { block_id = block })
  end)
  if ok and type(size) == "table" and type(size.columns) == "number" and size.columns > 0 then
    return size.columns, (type(size.rows) == "number" and size.rows > 0) and size.rows or nil
  end
  return nil, nil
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
  return io.read("*l")
end

--- The next key typed, or nil when there is none (the terminal is set up by `M.SH`).
---@return string?
local function default_key()
  return io.read(1)
end

---@class ClutchPaneEnv
---@field write? fun(text: string) where output goes (default: stdout)
---@field sleep? fun(seconds: number) wait between looks (default: `rex.sleep`)
---@field wait? fun(): string? read a line, or nil at EOF
---@field key? fun(): string? the next key typed, or nil at once when there is none
---@field focus? fun() give the pane keyboard focus (default: asks Rex)
---@field now? fun(): number seconds (default: `os.time`)
---@field clock? fun(): number fractional seconds for interactive line reads
---@field size? fun(): integer?, integer? the pane's columns and rows (default: asks Rex)

--- `env` with every function a viewer uses filled in.
---@param env? ClutchPaneEnv
---@return {write: fun(text: string), sleep: fun(seconds: number), wait: (fun(): string?), key: (fun(): string?), focus: fun(), now: (fun(): number), size: (fun(): integer?, integer?)}
function M.env(env)
  env = env or {}
  return {
    write = env.write or default_write,
    sleep = env.sleep or default_sleep,
    wait = env.wait or default_wait,
    key = env.key or default_key,
    focus = env.focus or default_focus,
    now = env.now or os.time,
    size = env.size or default_size,
  }
end

--- A function a viewer calls once per look: it asks for keyboard focus at the first look and
--- once more at look `M.REFOCUS_LOOK`. The pane is opened with focus, but when a Command
--- Palette prompt started it (Plugins: Manage…), the Rex app hands focus back to the pane the
--- palette was opened from as the prompt closes, just after the pane appears. An action can't
--- wait that out (before Rex 1.1.0-preview.2 it has no timer), so the pane takes focus itself: it
--- starts a moment after the prompt closed, and asks again in case that was still too early. Never
--- after that: later, where focus is is the user's choice.
---@param pane boolean
---@param focus fun()
---@return fun(sleep?: fun(seconds: number)) pass sleep before a blocking read to finish the focus retry
function M.focuser(pane, focus)
  local looks = 0
  return function(sleep)
    if pane and sleep and looks < M.REFOCUS_LOOK then
      sleep((M.REFOCUS_LOOK - looks) * M.POLL_SECONDS)
      looks = M.REFOCUS_LOOK - 1
    end
    looks = looks + 1
    if pane and (looks == 1 or looks == M.REFOCUS_LOOK) then
      focus()
    end
  end
end

--- What the keys after ESC `[` or ESC `O` mean.
local SEQUENCES = {
  A = "up",
  B = "down",
  H = "home",
  F = "end",
  ["1~"] = "home",
  ["4~"] = "end",
  ["5~"] = "pgup",
  ["6~"] = "pgdn",
}

--- The keys `M.read_key` names that come from an escape sequence: arrows, paging keys, and the
--- wheel where the terminal sends it as arrows. They scroll; they never close a view.
local SCROLL_KEYS = { up = true, down = true, home = true, ["end"] = true, pgup = true, pgdn = true, other = true }

-- One reader for the entire decision pane, including waits for workers.
-- A nonblocking poll can end anywhere in a cursor key or paste marker.
-- Never turn the trailing B of a Down arrow into an independent Build.
function M.review_input(env, keys)
  local e = M.env(env)
  local input = setmetatable({}, { __index = env })
  local clock = env.clock or os.clock
  local sequence, escaped_at, form, paste
  local tail, after_c2 = 0, false
  local function feed(c)
    -- A continuation byte in ordinary UTF-8 can look like CSI or SS3.
    -- Keep counting across polls, including inside a bracketed paste.
    local byte = c:byte()
    local continuation = tail > 0 and byte >= 128 and byte < 192
    -- Only C2 9B and C2 8F encode the actual C1 controls in UTF-8.
    local encoded = continuation and after_c2
    after_c2 = byte == 194
    if continuation then
      tail = tail - 1
    elseif byte >= 194 and byte <= 244 then
      tail = char_at(c, 1) - 1
    else
      tail = 0
    end
    if c == ESC then
      sequence, escaped_at = ESC, clock()
    elseif (not continuation or encoded) and (c == "\155" or c == "\143") then
      sequence = c == "\155" and "[" or "O"
      form = encoded and "utf8" or "byte"
    elseif sequence == ESC then
      if c == "[" or c == "O" then
        sequence, form = c, "escape"
      else
        sequence = nil
        if not paste then
          return "esc"
        end
      end
    elseif sequence then
      -- CSI and SS3 end at a final byte. Bound storage, never the
      -- number of bytes consumed. Linux console F-keys start ESC [[.
      if byte >= 64 and byte <= 126 and not (sequence == "[" and c == "[") then
        local code = sequence .. c
        sequence = nil
        if paste then
          -- Only the same form of CSI can terminate this paste.
          if code == "[201~" and form == paste then
            paste = nil
          end
        elseif code == "[200~" then
          paste = form
        else
          return SEQUENCES[code:sub(2)] or "other"
        end
      elseif #sequence < 10 then
        sequence = sequence .. c
      end
    elseif not paste and byte < 128 then
      return c
    end
    return "other"
  end

  if keys then
    input.key = function()
      local c = e.key()
      if c then
        return feed(c)
      end
      -- A bare Escape can only close the pane. Once the introducer
      -- arrives, keep waiting for the last byte without a deadline.
      if sequence == ESC and not paste and clock() - escaped_at >= 0.2 then
        sequence = nil
        return "esc"
      end
      return nil
    end
  else
    input.wait = function()
      local line = e.wait()
      if line and (paste or line:find("[\27\155\143]")) then
        for i = 1, #line do
          feed(line:sub(i, i))
        end
        -- A paste can span lines. A key or paste delimiter cannot.
        sequence, tail, after_c2 = nil, 0, false
        return "other" -- ignore the whole line, including either delimiter
      end
      return line
    end
  end
  e.write(ESC .. "[?2004h")
  return input, function()
    e.write(ESC .. "[?2004l")
  end
end

--- The next key: a character, or the name of a key that sends an escape sequence ("up",
--- "pgdn", ..., "other" for one this doesn't know, "esc" for Escape itself). Nil when nothing
--- was typed.
---@param key fun(): string?
---@param sleep fun(seconds: number)
---@return string?
function M.read_key(key, sleep)
  local k = key()
  if k ~= ESC then
    return k
  end
  local intro = key()
  if intro == nil then
    -- The rest of a sequence may be a moment behind its ESC.
    sleep(0.02)
    intro = key()
  end
  if intro ~= "[" and intro ~= "O" then
    return "esc"
  end
  local seq = ""
  for _ = 1, 8 do
    local c = key()
    if c == nil then
      break
    end
    seq = seq .. c
    if c:byte() >= 64 and c:byte() <= 126 then
      break
    end
  end
  return SEQUENCES[seq] or "other"
end

--- Read one command. A closed stdin can return nil or raise.
---@param wait fun(): string?
---@return string?
function M.read_line(wait)
  local ok, input = pcall(wait)
  if ok and input then
    return (input:gsub("%s+$", ""))
  end
  return nil
end

local function app_info(client)
  local info = rex.call("client.inspect", { client_id = client })
  local app = info and info.client
  if not app or app.client_id ~= client or app.connection_state == "lost" or not app.info or app.info.kind ~= "app" then
    return nil
  end
  return info
end

local function supports_back(client)
  local info = app_info(client)
  if not info then
    return false
  end
  for _, action in ipairs(info.actions or {}) do
    if action.kind == "client" and action.name == "client.navigate.back" then
      return true
    end
  end
  return false
end

-- The desktop helper clears this permission before reusing a viewer.
-- Only an intact record for this exact pane can authorize the extra step.
local function desktop_back(path, view, block, layer)
  local bytes = require("clutch.core.fs").read_all(path)
  local record = bytes and Util.json_decode(bytes)
  local viewer = record and record.viewers and record.viewers[block]
  return viewer
    and viewer.back == true
    and record.session_id == view.session_id
    and record.window_id == view.active_window_id
    and layer
    and viewer.layer == layer
end

-- A closed, moved or minimized viewer may no longer be the focused float.
-- Another app looking at this session can also have taken ownership.
---@param view RexSessionViewResult
local function owns_layer(view, block, client, desktop_record, allow_unfocused)
  for _, window in ipairs(view.windows or {}) do
    if allow_unfocused or (window.window_id == view.active_window_id and window.focused_block_id == block) then
      for _, layer in ipairs(window.layers or {}) do
        if layer.kind == "floating" and (allow_unfocused or not layer.state or layer.state == "normal") then
          for _, b in ipairs(layer.blocks or {}) do
            if b.block_id == block and b.owner == client then
              if not desktop_record then
                return true
              end
              return desktop_back(desktop_record, view, block, layer.layer_id)
            end
          end
        end
      end
    end
  end
  return false
end

function M.same_server(instance)
  if type(instance) ~= "string" or instance == "" then
    return false
  end
  local status = rex.call("server.status")
  return status and status.instance_id == instance or false
end

-- While opening a review, focus can still be returning from the picker.
-- The original app must own the focused float to submit any decision.
function M.owns_viewer(client, instance, allow_unfocused)
  local block = os.getenv("REX_BLOCK")
  if not block or block == "" or not client or not M.same_server(instance) or not app_info(client) then
    return false
  end
  local view = rex.session.view({})
  return view and owns_layer(view, block, client, nil, allow_unfocused) or false
end

local function back(client, desktop_record)
  local block = os.getenv("REX_BLOCK")
  if not block or block == "" or not supports_back(client) then
    return
  end
  local view = rex.session.view({})
  if view and view.active_window_id and view.session_id and owns_layer(view, block, client, desktop_record) then
    -- Client history can move even if the answer is lost. Never retry.
    rex.call("client.perform", {
      client_id = client,
      session_id = view.session_id,
      block_id = block,
      action = "client.navigate.back",
      timeout_ms = 500,
    })
  end
end

--- Consume the viewer's history step before its terminal exits. A missing
--- connection or disabled Remote Control must never get in the way of closing.
---@param opts {back_client?: string, desktop_record?: string}
function M.navigate_back(opts)
  local client = opts.back_client
  if type(client) == "string" and client:match("^client:.+") then
    pcall(back, client, opts.desktop_record)
  end
end

--- Wait for an explicit quit in line mode. Enter may have been queued during the run.
---@param e table `M.env`
---@param keys boolean
---@param refocus fun(sleep?: fun(seconds: number))
---@return boolean dismissed Whether a key closed the viewer.
function M.close(e, keys, refocus)
  if not keys then
    e.write(M.SHOW_CURSOR)
    refocus(e.sleep)
    local k
    repeat
      e.write(DIM .. "Type q then Enter to close" .. RESET .. "\n")
      k = M.read_line(e.wait)
    until not k or k == "q" or k == "Q"
    return k ~= nil
  end
  e.write(M.SHOW_CURSOR .. DIM .. "Press any key to close" .. RESET .. "\n")
  -- Sleeping between looks, so Ctrl-C ends this as it ends a viewer's own loop.
  while true do
    local k = M.read_key(e.key, e.sleep)
    while k ~= nil do
      if not SCROLL_KEYS[k] then
        return true
      end
      k = M.read_key(e.key, e.sleep)
    end
    refocus()
    e.sleep(M.POLL_SECONDS)
  end
end

---@class ClutchPaneView
---@field title string
---@field items (string|ClutchPaneItem)[] the lines
---@field mark? "ok"|"warn"|"fail" how `headline` is marked
---@field headline? string the last line: what the lines above come to
---@field prompt? string fixed choices below a review, separate from its scrollable content
---@field choices? table<string,string> explicit commands accepted by a review
---@field confirm? boolean require the last page of the confirmation before accepting input

--- How to use a view that scrolls, from the most said to the least.
local SCROLL_HELP = { "↑↓ scroll · Space page · q close", "↑↓/Space scroll · q close", "q close" }

local LINE_HELP = { "Enter next · b back · q quit", "Enter next · q quit", "q quit" }
local LAST_HELP = { "Enter close · b back", "Enter close" }

--- A headline's mark: its color and its sign.
local MARKS = {
  ok = { GREEN, "✓ " },
  warn = { YELLOW, "! " },
  fail = { RED, "✗ " },
}

--- The most rows a headline takes: what doesn't fit in them is cut, so a pane too narrow for
--- it still has rows for the lines.
local HEADLINE_ROWS = 3

--- The screen rows of a view's headline, marked and wrapped to `width` columns (none without a
--- headline). The rows after the first start under the first one's text.
---@param v ClutchPaneView
---@param width integer
---@return string[]
local function headline_rows(v, width)
  if not v.headline then
    return {}
  end
  local mark = MARKS[v.mark]
  local color, sign = mark and mark[1] or "", mark and mark[2] or ""
  local out = {}
  for i, piece in ipairs(M.wrap(sign .. M.clean(v.headline), width, M.width(sign))) do
    if i > HEADLINE_ROWS then
      break
    end
    out[i] = color .. piece .. RESET
  end
  return out
end

--- How far a key moves a view of `page` rows that starts at row `top`; nil for a key that
--- doesn't scroll.
---@param k string
---@param top integer
---@param page integer
---@param last integer the highest row a view may start at
---@return integer?
local function scrolled(k, top, page, last)
  if k == "down" or k == "j" or k == "\r" or k == "\n" then
    return top + 1
  elseif k == "up" or k == "k" then
    return top - 1
  elseif k == "pgdn" or k == " " or k == "f" or k == "\6" or k == "d" or k == "\4" then
    return top + math.max(1, page - 1)
  elseif k == "pgup" or k == "b" or k == "\2" or k == "u" or k == "\21" then
    return top - math.max(1, page - 1)
  elseif k == "home" or k == "g" then
    return 1
  elseif k == "end" or k == "G" then
    return last
  end
  return nil
end

--- Show `v` and wait until it is closed.
---
--- In the pane with keys: the title, the lines wrapped to the pane's width, the headline, and
--- how to close it. Lines that fit are all shown, and any key closes. Otherwise the pane shows
--- as many as fit, and scrolls: arrows or j/k by a line, Space/b or Page Down/Up by a page,
--- g/G to either end, the wheel where the terminal sends it as arrows; q or Esc closes. It
--- follows the pane's size.
--- In the pane without keys: read one command per line. Enter advances a page or closes at the end.
--- Run by hand (`o.pane` false): the lines and the headline as they are, with no escape
--- sequences, and no wait.
---@param v ClutchPaneView
---@param o {pane?: boolean, keys?: boolean}
---@param env? ClutchPaneEnv
---@param refocus? fun(sleep?: fun(seconds: number)) see `M.focuser` (default: a new one)
---@return boolean dismissed Whether a key closed the viewer.
---@return string? choice Only for an explicit review command.
function M.view(v, o, env, refocus)
  local e = M.env(env)
  local write = e.write
  local pane = o.pane == true
  local keys = pane and o.keys == true
  refocus = refocus or M.focuser(pane, e.focus)

  if not pane then
    for _, item in ipairs(v.items) do
      write(M.clean(tostring(type(item) == "table" and item.text or item)) .. "\n")
    end
    if v.headline then
      write(M.clean(v.headline) .. "\n")
    end
    return false
  end

  local columns, rows = e.size()
  columns, rows = columns or 80, rows or 24

  -- The title and a blank row above the lines; a blank row, the headline, and the prompt below.
  local above = 2
  local lines, headline, page, last, scrolls, prompt, enabled
  local top = 1
  local alt = false
  local offered = false
  local function measure()
    lines = M.layout(v.items, columns - 1)
    headline = headline_rows(v, columns - 1)
    prompt = {}
    if v.prompt then
      prompt = M.wrap(M.clean(v.prompt) .. (keys and "" or " · then Enter"), columns - 1, 0)
    end
    local room = rows - above - 2 - #headline - #prompt
    enabled = room > 0 and columns >= 20
    if v.prompt and not enabled then
      prompt = { "Enlarge to choose · q close" }
    end
    page = math.max(1, rows - above - 2 - #headline - #prompt)
    scrolls = #lines > page
    last = scrolls and (#lines - page + 1) or 1
    top = math.max(1, math.min(top, last))
  end

  local function resized()
    local c, r = e.size()
    c, r = c or columns, r or rows
    if c == columns and r == rows then
      return false
    end
    columns, rows = c, r
    measure()
    return true
  end

  local function leave_screen()
    return alt and (WRAP_ON .. (keys and WHEEL_OFF or "") .. ALT_OFF) or ""
  end

  local function draw()
    local out = {}
    if scrolls ~= alt then
      -- Keep echoed commands out of scrollback. Only single-key mode can
      -- interpret the arrow sequences that alternate scrolling generates.
      out[#out + 1] = scrolls and (ALT_ON .. (keys and WHEEL_ON or "") .. WRAP_OFF) or leave_screen()
      alt = scrolls
    end
    out[#out + 1] = HOME
      .. M.HIDE_CURSOR
      .. BOLD
      .. M.fit(M.clean(v.title), columns - 1)
      .. RESET
      .. EOL
      .. "\n"
      .. EOL
      .. "\n"
    for i = top, scrolls and (top + page - 1) or #lines do
      out[#out + 1] = (lines[i] or "") .. EOL .. "\n"
    end
    out[#out + 1] = EOL .. "\n"
    for _, row in ipairs(headline) do
      out[#out + 1] = row .. EOL .. "\n"
    end
    -- A confirmation can wrap on a small screen. Only accept a choice
    -- after the final page was drawn, even if more keys are buffered.
    offered = enabled and (not v.confirm or top == last)
    for i, row in ipairs(prompt) do
      if enabled and not offered then
        row = i == 1 and "Scroll to confirm" or ""
      end
      out[#out + 1] = BOLD .. M.fit(row, columns - 1) .. RESET .. EOL .. "\n"
    end
    if scrolls then
      local where = ("%d–%d of %d"):format(top, math.min(#lines, top + page - 1), #lines)
      -- The longest way of saying it that fits beside where the view is.
      local how = ""
      local hints = keys and SCROLL_HELP or (top == last and not v.prompt and LAST_HELP or LINE_HELP)
      for _, text in ipairs(hints) do
        if M.width(text) + 3 + M.width(where) <= columns - 1 then
          how = text .. "   "
          break
        end
      end
      out[#out + 1] = DIM .. M.fit(how .. where, columns - 1) .. RESET .. EOL
    elseif not v.prompt then
      local close_hint = keys and "Press any key to close" or "Press Enter to close"
      out[#out + 1] = DIM .. M.fit(close_hint, columns - 1) .. RESET .. EOL
    else
      out[#out + 1] = EOL
    end
    out[#out + 1] = BELOW
    write(table.concat(out))
  end

  write(ESC .. "[2J")
  measure()
  if keys and v.choices then
    -- Keys typed while fetching or on the previous screen are not
    -- choices on this one. A queued quit must still cancel.
    while true do
      local k = M.read_key(e.key, e.sleep)
      if not k then
        break
      end
      if k == "q" or k == "Q" or k == "esc" or k == "\3" then
        write(M.SHOW_CURSOR)
        return true
      end
    end
  end
  draw()
  if not keys then
    refocus(e.sleep)
    local first = true
    -- Line input blocks. Redraw after each command to clear the echoed text
    -- and account for any resize while the user was reading.
    while true do
      local clock = env and env.clock or os.clock
      local started = clock()
      local k = M.read_line(e.wait)
      -- Rex's clock measures elapsed time. Line input cannot be polled,
      -- so treat an immediately available line as type-ahead.
      local fresh = clock() - started >= 0.1
      if not k then
        write(leave_screen())
        -- A terminal without readable input can't page. Leave the whole report
        -- in normal scrollback, using the same cleaned and wrapped rows.
        if first and scrolls then
          write(M.start(v.title) .. "\n" .. table.concat(lines, "\n") .. "\n")
          if #headline > 0 then
            write("\n" .. table.concat(headline, "\n") .. "\n")
          end
        end
        write(M.SHOW_CURSOR)
        return false
      end
      first = false
      local was_last = top == last
      local resized_now = resized()
      if k == "q" or k == "Q" or (k == "" and not v.prompt and was_last and top == last) then
        write(leave_screen() .. M.SHOW_CURSOR)
        return true
      end
      if fresh and offered and not resized_now and v.choices and v.choices[k] then
        write(leave_screen() .. M.SHOW_CURSOR)
        return true, v.choices[k]
      end
      local to = scrolled(k == "" and "f" or k, top, page, last)
      top = math.max(1, math.min(to or top, last))
      draw()
    end
  end
  local size_at = e.now()
  while true do
    local k = M.read_key(e.key, e.sleep)
    local moved = false
    local count, choice = 0, nil
    while k ~= nil do
      count = count + 1
      if k == "q" or k == "Q" or k == "esc" or k == "\3" then
        write(leave_screen() .. M.SHOW_CURSOR)
        return true
      end
      if offered and v.choices and v.choices[k] then
        choice = v.choices[k]
      elseif scrolls then
        local to = scrolled(k, top, page, last)
        if to then
          to = math.max(1, math.min(to, last))
          moved = moved or to ~= top
          top = to
        end
      elseif not v.prompt and not SCROLL_KEYS[k] then
        write(M.SHOW_CURSOR)
        return true
      end
      k = M.read_key(e.key, e.sleep)
    end
    -- A choice must be an isolated key. Never take one letter of a
    -- burst of text, even when a terminal omits the paste delimiters.
    if count == 1 and choice then
      if not resized() then
        write(leave_screen() .. M.SHOW_CURSOR)
        return true, choice
      end
      moved = true
    end
    if e.now() - size_at >= M.SIZE_SECONDS then
      size_at = e.now()
      moved = resized() or moved
    end
    if moved then
      draw()
    end
    refocus()
    e.sleep(M.POLL_SECONDS)
  end
end

return M
