-- The report viewer (`clutch.report`, `cmd=report`), the screen it shares with the run viewer
-- (`clutch.pane`), and the floating pane the Plugins actions open reports in.
--
--   tests/run.sh rex tests/report_spec.lua
--   luajit tests/report_spec.lua
--   lua5.4 tests/report_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Actions = require("clutch.actions")
local Config = require("clutch.core.config")
local Job = require("clutch.manage.job")
local Manage = require("clutch.manage")
local Pane = require("clutch.pane")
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
local function env(on_sleep, tick)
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
    [12] = "1–5 of 12",
    [8] = "1–5 of ",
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

T.test("pane: without keys everything is printed and Enter closes; run by hand nothing is drawn", function()
  local items = {}
  for i = 1, 30 do
    items[i] = "  ok         line " .. i
  end
  local view = { title = "Plugins: Long", items = items, mark = "ok", headline = "Thirty\27[2J lines" }
  local e = env()
  e.typed = { "q" }
  Pane.view(view, { pane = true }, e)
  local text = plain(e.text())
  has(text, "Plugins: Long\n\n  ok         line 1\n")
  has(text, "  ok         line 30\n\n✓ Thirty[2J lines\nPress Enter to close\n")
  assert_eq(e.waits, 1)
  assert_eq(#e.typed, 1, "no key is read")
  lacks(e.text(), "\27[?1049h")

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

  -- Run by hand: the lines, and a status that says whether something is wrong.
  e = env()
  e.invoke = answering({ ok = false, issues = { { name = "a", problems = { "x" } } }, verified = {}, skipped = {} })
  assert_eq(Report.main({ report = "verify", plugin = "a" }, e), 1)
  assert_eq(e.text(), "  ISSUE      a: x\n1 plugin has issues\n")
  assert_eq(asked[2].name, "clutch_verify")
  assert_eq(asked[2].args.plugin, "a")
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
  assert_eq(e.text(), "clutch.rex: no report nope[2J (reports: health, verify, profile, log, clean)\n")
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
  assert_true(Script.USAGE:find("report=health", 1, true), "usage lists the reports")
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
    assert_eq(command[1] .. " " .. command[2], "/bin/sh -c")
    assert_eq(command[3], Pane.SH)
    local line = table.concat(command, " ", 5)
    has(line, "/bin/rex --autostart=false ")
    has(line, " do " .. Job.script_path() .. " cmd=report ")
    has(line, " report=log")
    has(line, " plugin=beta")
    has(line, " limit=7")
    has(line, " pane=true")

    -- Every report: the pane, and nothing computed or asked here.
    local saved = { Manage.health, Manage.verify, Manage.profile, Manage.log, Manage.clean }
    local function never()
      error("the action made the report itself", 0)
    end
    Manage.health, Manage.verify, Manage.profile, Manage.log, Manage.clean = never, never, never, never, never
    local ok, err = pcall(function()
      for i, name in ipairs(Report.NAMES) do
        UI.report(name)
        local shown = table.concat(calls[#calls].layout.block.options.command, " ")
        assert_eq(#calls, 1 + i)
        assert_eq(shown:match(" pane=true report=(%S+)$"), name)
        lacks(shown, "plugin=")
      end
    end)
    Manage.health, Manage.verify, Manage.profile, Manage.log, Manage.clean =
      saved[1], saved[2], saved[3], saved[4], saved[5]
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
    assert_eq(#picks, 6)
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

T.test("ui: a session on another Rex server gets pickers, never a pane", function()
  -- There the pane would open on the other server's machine, where neither the viewer's
  -- command nor this server's actions are; and asking for it would wait on the client.
  setup("ui_remote")
  local remote = { origin = "palette", server = "windows" }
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
      assert_eq(why, "the session is on another Rex server")
      opened, why = UI.open_run("1-1-1", remote)
      assert_eq(opened, false)
      assert_eq(why, "the session is on another Rex server")
      assert_eq(asked, 0, "and no server was asked for its address")

      UI.report("health", nil, remote)
      assert_eq(picks[1].title, "Plugins: Health")
      UI.report("log", { plugin = "nope" }, remote)
      assert_eq(picks[2].title, "Log: nope")
      UI.show_started("Plugins: Sync", { started = true, id = "1-1-1", log = "/x/output.log" }, remote)
      assert_eq(picks[3].items[1].title, "Started in the background")
      UI.show_job(remote)
      assert_eq(picks[4].title, "Plugins: Last Background Run")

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
      has(calls[#calls], want)
    end
    opened("clutch_health", {}, " pane=true report=health")
    opened("clutch_verify", { plugin = "beta" }, " pane=true plugin=beta report=verify")
    opened("clutch_profile", {}, " pane=true report=profile")
    opened("clutch_log", { plugin = "beta", limit = 3 }, " limit=3 pane=true plugin=beta report=log")
    opened("clutch_log", {}, " report=log")
    opened("clutch_clean", { dry_run = true }, " report=clean")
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
    assert_eq(#calls, before, "no pane for a caller that isn't the palette or a key")
    assert_eq(#picks, 0)

    -- Each action passes its context on: from a session on another server, the picker answers.
    local remote = { origin = "palette", server = "windows" }
    for i, name in ipairs({ "clutch_health", "clutch_verify", "clutch_profile", "clutch_log", "clutch_clean" }) do
      actions[name].run(remote, { dry_run = true })
      assert_eq(#picks, i, name .. " answered in a picker")
    end
    actions.clutch_job.run(remote, {})
    assert_eq(#picks, 6, "and so does Last Background Run")
    assert_eq(#calls, before)
  end)
end)

T.finish()
