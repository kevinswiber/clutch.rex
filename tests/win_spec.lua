-- The Windows runtime, as far as any OS can check it: the `cmd` lines the library builds
-- (`clutch.core.win`), how it reads their answers, and what else differs on Windows (default
-- directories, drive and share paths, plugin names, git's hooks path). `Platform.windows` is
-- switched for one test, and the commands go to a stand-in for `cmd.exe`. What only a real
-- Windows can check is in tests/win_fs_spec.lua.
--
--   tests/run.sh rex tests/win_spec.lua
--   luajit tests/win_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("\\", "/")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Me = require("clutch.manage.me")
local Oplock = require("clutch.manage.oplock")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Script = require("clutch.script")
local Spec = require("clutch.core.spec")
local Util = require("clutch.core.util")
local Win = require("clutch.core.win")
local T = require("helpers.build").new("win")
-- What is tested here are the `cmd` lines, which the native helper replaces.
require("helpers.native").off()

io.stderr:write("Running clutch.rex Windows runtime tests in " .. _VERSION .. "...\n")

--- Run `fn` as on Windows, or as on any other OS. With `vars`, they are the whole environment.
---@param windows boolean
---@param vars? table<string, string>
---@param fn fun()
local function on(windows, vars, fn)
  local was, getenv = Platform.windows, os.getenv
  Platform.windows = windows
  if vars then
    -- `rawset`, because the linters treat `os` as read-only; it is put back below.
    rawset(os, "getenv", function(name)
      return vars[name]
    end)
  end
  local ok, err = pcall(fn)
  Platform.windows = was
  rawset(os, "getenv", getenv)
  if not ok then
    error(err, 0)
  end
end

--- Run `fn` with `answer(argv, opts)` standing in for every command the library runs.
---@param answer fun(argv: string[], opts: table): table?, string?
---@param fn fun()
local function with_commands(answer, fn)
  local was = Process._backend
  Process._backend = { exec = answer }
  local ok, err = pcall(fn)
  Process._backend = was
  if not ok then
    error(err, 0)
  end
end

--- The words of a `cmd` line after `/c`, joined by spaces, and the switches before it.
---@param argv string[]
---@return string line
---@return string switches
local function line_of(argv)
  local at
  for i, word in ipairs(argv) do
    if word == "/c" then
      at = i
      break
    end
  end
  assert(at, "no /c in " .. table.concat(argv, " "))
  return table.concat(argv, " ", at + 1), table.concat(argv, " ", 2, at)
end

--- UTF-8 as the UTF-16 `cmd /u` writes (characters of up to three bytes, which is all the
--- tests use).
---@param s string
---@return string
local function utf16(s)
  local out, i = {}, 1
  while i <= #s do
    local b = s:byte(i)
    local cp
    if b < 0x80 then
      cp, i = b, i + 1
    elseif b < 0xE0 then
      cp, i = (b - 0xC0) * 0x40 + (s:byte(i + 1) - 0x80), i + 2
    else
      cp, i = (b - 0xE0) * 0x1000 + (s:byte(i + 1) - 0x80) * 0x40 + (s:byte(i + 2) - 0x80), i + 3
    end
    out[#out + 1] = string.char(cp % 256, math.floor(cp / 256))
  end
  return table.concat(out)
end

local function ok_result(stdout)
  return { ok = true, code = 0, stdout = stdout or "", stderr = "", timed_out = false }
end

--- What `dir` prints for a directory holding a junction, a directory, a file with brackets in
--- its name, a file, and a OneDrive folder (which `dir /a:l` lists, without a target). German:
--- the junction's tag is translated.
local LISTING = table.concat({
  "*l",
  " Datenträger in Laufwerk C: hat keine Bezeichnung.",
  " Verzeichnis von C:\\root",
  "",
  "11.12.2026  10:00    <VERBINDUNG>   dev [C:\\src\\dev]",
  "11.12.2026  10:00    <SYMLINK>      note [C:\\root\\b [x].txt]",
  "11.12.2026  10:00    <DIR>          cloud",
  "               1 Datei(en),              0 Bytes",
  "*d",
  "cloud",
  "dev",
  "plain",
  "*f",
  "b [x].txt",
  "naïve 日本.lua",
  "note",
  "*e ok",
  "",
}, "\r\n")

--- Whether `line` is the listing's (`Win.LIST`), which starts by clearing `DIRCMD`.
---@param line string
---@return boolean
local function is_listing(line)
  return line:sub(1, 12) == "set DIRCMD=&"
end

T.test("a path operand is the native path in quotes, and never one Windows can't name", function()
  T.assert_eq(Win.operand("C:/Users/me/a b"), '"C:\\Users\\me\\a b"')
  T.assert_eq(Win.operand("C:/R&D (x) 100% ^ !/y"), '"C:\\R&D (x) 100% ^ !\\y"', "nothing here is special")
  for _, bad in ipairs({ "", 'C:/a" & calc & "', "C:/a/*", "C:/a?", "C:/a<b", "C:/a>b", "C:/a|b", "C:/a\nb" }) do
    local operand, err = Win.operand(bad)
    T.assert_eq(operand, nil, "refused: " .. bad)
    T.assert_true(err and err:find("Windows can name", 1, true), "says why")
  end
end)

T.test("a program argument is quoted the way a C program reads it", function()
  T.assert_eq(Win.arg("plain"), '"plain"')
  T.assert_eq(Win.arg("a b & c"), '"a b & c"')
  T.assert_eq(Win.arg("C:\\dir one\\"), '"C:\\dir one\\\\"', "backslashes before the closing quote are doubled")
  T.assert_eq(Win.arg('say "hi"'), '"say \\"hi\\""')
  T.assert_eq(Win.arg('a\\"b'), '"a\\\\\\"b"', "and so are the ones before a quote inside")
  T.assert_eq(Win.arg("a\\b"), '"a\\b"', "any other backslash is left alone")
  T.assert_eq(Win.arg(7), '"7"')
  T.assert_eq(Win.arg("a\nb"), nil, "no line break")
end)

T.test("a cmd line carries its operands in variables, never in its text", function()
  on(true, { ComSpec = "C:\\Windows\\System32\\cmd.exe" }, function()
    local argv, env = Win.command("rmdir /s /q !A!& if exist !A! (exit 1) else (exit 0)", { A = "C:/x y/z&w" })
    assert(argv and type(env) == "table")
    local line, switches = line_of(argv)
    T.assert_eq(argv[1], "C:\\Windows\\System32\\cmd.exe")
    T.assert_eq(switches, "/d /v:on /c")
    T.assert_eq(line, "rmdir /s /q !CLUTCH_A!& if exist !CLUTCH_A! (exit 1) else (exit 0)")
    T.assert_eq(env.CLUTCH_A, '"C:\\x y\\z&w"')
    for i = 2, #argv do
      -- Rex quotes an argument that holds a space or a quote, and cmd would read those quotes.
      T.assert_true(not argv[i]:find('[%s"]'), "argument " .. i .. " needs no quoting: " .. argv[i])
    end

    argv = Win.command("mkdir !A!", { A = "C:/x" }, { extensions = false })
    T.assert_eq(select(2, line_of(argv or {})), "/d /e:off /v:on /c")
    argv = Win.command("dir /b !A!", { A = "C:/x" }, { unicode = true })
    T.assert_eq(select(2, line_of(argv or {})), "/d /u /v:on /c")

    argv, env = Win.command("x !ID! >!LOG!& echo !errorlevel!", { LOG = "C:/l.txt" }, { values = { ID = "7-8-9" } })
    assert(argv and type(env) == "table")
    T.assert_eq((line_of(argv)), "x !CLUTCH_ID! >!CLUTCH_LOG!& echo !errorlevel!", "cmd's own variable is left alone")
    T.assert_eq(env.CLUTCH_ID, "7-8-9")

    argv, env = Win.command("del !A!", { A = "C:/x/*" })
    T.assert_eq(argv, nil, "no command for a path with a wildcard")
    T.assert_true(type(env) == "string" and env:find("Windows can name", 1, true))
  end)
  on(true, {}, function()
    T.assert_eq((Win.command("ver") or {})[1], "cmd.exe", "without ComSpec, cmd.exe from PATH")
  end)
end)

T.test("UTF-16 from cmd /u is read as UTF-8", function()
  T.assert_eq(Win.utf8(utf16("plain.lua\r\n")), "plain.lua\r\n")
  T.assert_eq(Win.utf8(utf16("naïve ñ 日本")), "naïve ñ 日本")
  -- U+1F600 as its two halves.
  T.assert_eq(Win.utf8("\61\216\0\222"), "\240\159\152\128")
  T.assert_eq(Win.utf8("a\0b"), "a", "half a character at the end is dropped")
  T.assert_eq(Win.utf8(""), "")
end)

T.test("a listing tells links from directories and files, in any language", function()
  on(true, {}, function()
    local asked
    with_commands(function(argv, opts)
      asked = { line = line_of(argv), switches = select(2, line_of(argv)), opts = opts }
      return ok_result(utf16(LISTING))
    end, function()
      local entries = assert(Win.list("C:/root"))
      local got = {}
      for _, e in ipairs(entries) do
        got[#got + 1] = ("%s=%s%s"):format(e.name, e.type, e.dir and "/" or "")
      end
      table.sort(got)
      T.assert_eq(
        table.concat(got, " | "),
        "b [x].txt=file | cloud=directory/ | dev=link/ | naïve 日本.lua=file | note=link | plain=directory/"
      )
      T.assert_eq(asked.switches, "/d /u /v:on /c")
      T.assert_eq(asked.opts.env.CLUTCH_A, '"C:\\root\\"', "the directory itself, never a link to it")
      T.assert_eq(asked.opts.text, false)
      -- A user's `DIRCMD` would change what `dir` prints: `/b` alone drops the link marks.
      T.assert_true(is_listing(asked.line), "DIRCMD is cleared before the first dir: " .. asked.line)
      T.assert_true(not asked.line:find("del ", 1, true))

      T.assert_eq(assert(Win.stat("C:/root/DEV")).type, "link", "names compare without regard to case")
      local missing, why = Win.stat("C:/root/missing")
      T.assert_eq(missing, nil)
      T.assert_eq(why, nil, "nothing there, and that is known")

      local files = Fs.list_files("C:/root", "*.LUA")
      -- `Fs.list_files` asks whether C:/root is a directory first, which it isn't here.
      T.assert_eq(#files, 0)
    end)
  end)
end)

T.test("a listing that failed is never taken for an empty directory", function()
  on(true, {}, function()
    ---@type table<string, table|false>
    local answers = {
      ["cut short"] = ok_result(utf16("*l\r\n*d\r\nplain\r\n")),
      ["unreadable"] = ok_result(utf16((LISTING:gsub("%*e ok", "*e failed")))),
      ["out of time"] = { ok = false, code = -1, stdout = "", stderr = "", timed_out = true },
      ["not started"] = false,
    }
    for label, answer in pairs(answers) do
      local ran = {}
      with_commands(function(argv)
        ran[#ran + 1] = line_of(argv)
        if not answer then
          return nil, "could not start cmd"
        end
        return answer
      end, function()
        local entries, err = Win.list("C:/root")
        T.assert_eq(entries, nil, label)
        T.assert_true(err and err:find("Could not list C:/root", 1, true), label .. ": " .. tostring(err))

        local entry, serr = Win.stat("C:/root/plain")
        T.assert_eq(entry, nil, label)
        T.assert_true(type(serr) == "string", label .. ": unknown is not the same as absent")

        local ok, rerr = Win.remove("C:/root/plain")
        T.assert_eq(ok, false, label .. ": remove doesn't claim it is gone")
        T.assert_true(rerr and rerr:find("Failed to remove: C:/root/plain", 1, true), label .. ": " .. tostring(rerr))
        T.assert_eq((Fs.rm_rf("C:/root/plain")), false, label)
        T.assert_eq((Win.rmdir("C:/root/plain")), false, label)
        local link, lerr = Fs.is_symlink("C:/root/dev")
        T.assert_eq(link, false, label)
        T.assert_true(type(lerr) == "string", label .. ": whether it is a link isn't known")
      end)
      for _, line in ipairs(ran) do
        T.assert_true(is_listing(line), label .. ": nothing but listings ran: " .. line)
      end
    end

    with_commands(function()
      return ok_result(utf16("*l\r\n*d\r\n*f\r\n*e none\r\n"))
    end, function()
      local entries, err = Win.list("C:/gone")
      T.assert_eq(err, nil)
      T.assert_eq(#assert(entries), 0, "no directory there: no entries")
      T.assert_eq((Win.remove("C:/gone/x")), true, "and nothing to remove")
    end)
  end)
end)

T.test("removing takes one name: never what a link points to or what a directory holds", function()
  -- Real files under the names LISTING shows, so `os.remove` has something to remove.
  local dir = Util.join(T.tmp, "rm")
  local target = Util.join(T.tmp, "rm target")
  Fs.mkdir_p(Util.join(dir, "plain"))
  Fs.mkdir_p(target)
  Fs.write_file(Util.join(target, "keep.txt"), "keep")
  Fs.write_file(Util.join(dir, "plain", "inner.txt"), "inner")
  Fs.write_file(Util.join(dir, "b [x].txt"), "x")
  Fs.write_file(Util.join(dir, "note"), "x")
  local link = Util.join(dir, "dev")
  if Platform.windows then
    assert(Win.exec("mklink /j !B! !A! >nul", { A = target, B = link }))
  else
    assert(Process.exec({ "/bin/ln", "-s", target, link }, { timeout = 5 }))
  end
  T.assert_eq(Fs.read_file(Util.join(link, "keep.txt")), "keep", "the link works")

  --- Remove `path` as on Windows, with `listings` as what each listing in turn shows (the last
  --- one again) and `rmdir` as what `rmdir` does before it reports success.
  local function remove(path, listings, rmdir)
    local ran, asked = {}, 0
    local ok, err
    on(true, {}, function()
      with_commands(function(argv)
        local line = line_of(argv)
        if is_listing(line) then
          asked = asked + 1
          return ok_result(utf16(listings and (listings[asked] or listings[#listings]) or LISTING))
        end
        ran[#ran + 1] = line
        if rmdir then
          rmdir()
        end
        return ok_result("")
      end, function()
        ok, err = Win.remove(path)
      end)
    end)
    return ok, err, table.concat(ran, " ; ")
  end

  do
    local ok, err, ran = remove(link)
    T.assert_true(ok, err)
    T.assert_eq(ran, "", "a link to a directory: no command, and so no del and no rmdir /s")
    ok, err, ran = remove(Util.join(dir, "note"))
    T.assert_true(ok, err)
    T.assert_eq(ran, "", "a link to a file")
    ok, err, ran = remove(Util.join(dir, "b [x].txt"))
    T.assert_true(ok, err)
    T.assert_eq(ran, "", "a file")
    -- `rmdir` and `if exist` both find nothing at a path that is too long for them.
    ok, err = remove(Util.join(dir, "plain"))
    T.assert_eq(ok, false, "a directory that is still there wasn't removed, whatever cmd says")
    T.assert_true(err and err:find("it is still there", 1, true), tostring(err))
    T.assert_eq(Fs.read_file(Util.join(dir, "plain", "inner.txt")), "inner")
    ok, err, ran = remove(Util.join(dir, "plain"), nil, function()
      assert(os.remove(Util.join(dir, "plain", "inner.txt")))
      assert(os.remove(Util.join(dir, "plain")))
    end)
    T.assert_true(ok, err)
    T.assert_eq(ran, "rmdir /s /q !CLUTCH_A!& if exist !CLUTCH_A! (exit 1) else (exit 0)", "a directory")
    ok, err, ran = remove(Util.join(dir, "missing"))
    T.assert_true(ok, err)
    T.assert_eq(ran, "", "nothing there: nothing to run")

    -- The listing called `note` a file; by the time of the removal a directory with a file in
    -- it has the name. `del` would have emptied it.
    T.assert_eq(Fs.exists(Util.join(dir, "note")), false, "the file is gone")
    Fs.write_file(Util.join(dir, "note", "theirs.txt"), "theirs")
    T.assert_eq(Fs.read_file(Util.join(dir, "note", "theirs.txt")), "theirs")
    ok, err, ran = remove(Util.join(dir, "note"))
    T.assert_eq(ok, false, "a directory that took the file's place stays")
    T.assert_true(err and err:find("Failed to remove", 1, true), tostring(err))
    T.assert_eq(ran, "")

    -- The listing shows a file that another program removes first: gone is what was wanted.
    ok, err = remove(Util.join(dir, "naïve 日本.lua"), { LISTING, (LISTING:gsub("naïve 日本%.lua\r\n", "")) })
    T.assert_true(ok, err)
    -- Still listed after a removal that failed: a failure.
    ok = remove(Util.join(dir, "naïve 日本.lua"))
    T.assert_eq(ok, false)
  end

  T.assert_eq(Fs.exists(link) or Fs.is_symlink(link), false, "the link is gone")
  T.assert_eq(Fs.read_file(Util.join(target, "keep.txt")), "keep", "what it pointed to is whole")
  T.assert_eq(Fs.exists(Util.join(dir, "b [x].txt")), false)
  T.assert_eq(Fs.read_file(Util.join(dir, "note", "theirs.txt")), "theirs", "nothing inside a directory was removed")
end)

T.test("rm_rf refuses a drive, a share, and the home directory in any letter case", function()
  on(true, { USERPROFILE = "C:\\Users\\Me" }, function()
    with_commands(function()
      error("nothing may run")
    end, function()
      for _, path in ipairs({ "C:", "C:/", "c:\\", "//server/share", "\\\\server\\share\\", "//server", "C:/Users/Me" }) do
        local ok, err = Fs.rm_rf(path)
        T.assert_eq(ok, false, path)
        T.assert_true(err and err:find("Refusing", 1, true), path)
      end
    end)
  end)
end)

T.test("nothing is removed by a name Windows reads as another", function()
  on(true, { USERPROFILE = "C:\\Users\\Me" }, function()
    with_commands(function()
      error("nothing may run")
    end, function()
      for _, path in ipairs({ "C:/p/demo.rex.", "C:/p/demo.rex ", "C:/p/demo.rex...", "C:/p/demo. /x", "C:/p/..." }) do
        for _, remove in ipairs({ Fs.rm_rf, Fs.rmdir }) do
          local ok, err = remove(path)
          T.assert_eq(ok, false, path)
          T.assert_true(err and err:find("reads a name that ends in a dot or a space as another", 1, true), path)
        end
      end
    end)
  end)
  on(false, { HOME = "/home/me" }, function()
    local ran = 0
    with_commands(function()
      ran = ran + 1
      return ok_result("")
    end, function()
      T.assert_true(Fs.rm_rf("/p/demo.rex."), "a name like any other elsewhere")
    end)
    T.assert_eq(ran, 1)
  end)
end)

T.test("a listing leaves out a name Windows reads as another", function()
  local kind = Platform.kind
  Platform.kind = function(path)
    return path == "C:/root" and "directory" or nil
  end
  local ok, err = pcall(on, true, {}, function()
    local listing = "*l\r\n*d\r\ndemo.rex\r\ndemo.rex.\r\ndemo.rex \r\n*f\r\na.lua\r\na.lua.\r\na.lua \r\n*e ok\r\n"
    with_commands(function()
      return ok_result(utf16(listing))
    end, function()
      T.assert_eq(#assert(Win.list("C:/root")), 6, "`dir` shows them all")
      local listed = {}
      for _, entry in ipairs(Fs.list_dir("C:/root")) do
        listed[#listed + 1] = entry.path
      end
      T.assert_eq(table.concat(listed, " | "), "C:/root/a.lua | C:/root/demo.rex")
      T.assert_eq(table.concat(Fs.list_files("C:/root"), " | "), "C:/root/a.lua")
    end)
  end)
  Platform.kind = kind
  T.assert_true(ok, err)
end)

T.test("rm_rf refuses the home directory and a root reached through . and ..", function()
  on(true, { USERPROFILE = "C:\\Users\\Me" }, function()
    with_commands(function()
      error("nothing may run")
    end, function()
      for _, path in ipairs({
        "C:/Users/./Me",
        "c:/users/x/../ME",
        "C:/Users/Me/.",
        "C:/x/..",
        "//server/share/x/..",
        "//server/share/x/../..",
      }) do
        local ok, err = Fs.rm_rf(path)
        T.assert_eq(ok, false, path)
        T.assert_true(err and err:find("Refusing", 1, true), path)
      end
    end)
  end)
  on(false, { HOME = "/home/me" }, function()
    local ran = {}
    with_commands(function(argv)
      ran[#ran + 1] = table.concat(argv, " ")
      return ok_result("")
    end, function()
      for _, path in ipairs({ "/home/./me", "/home/x/../me", "/home/me/.", "/home/me/x/..", "/x/..", "a/..", "a/../.." }) do
        local ok, err = Fs.rm_rf(path)
        T.assert_eq(ok, false, path)
        T.assert_true(err and err:find("Refusing", 1, true), path)
      end
      T.assert_eq(#ran, 0, "nothing ran")
      T.assert_eq((Fs.rm_rf("/home/me/x/../y")), true)
      T.assert_eq(ran[1], "/bin/rm -rf /home/me/x/../y", "the path as given, not as compared")
    end)
  end)
end)

T.test("a rename that is tried again asks the lock check before each further try", function()
  local src = Util.join(T.tmp, "ren", "src")
  local dest = Util.join(T.tmp, "ren", "dest")
  Fs.write_file(src, "x")
  local old = Util.join(T.tmp, "ren", "old dir")
  Fs.mkdir_p(old)
  local records = Util.join(T.tmp, "ren", "records.json")
  Fs.write_file(records, "theirs")
  local rename, pause = os.rename, Fs.RENAME_PAUSE
  local renames, checks = 0, 0
  -- A program has the file open: every rename fails.
  rawset(os, "rename", function()
    renames = renames + 1
    return nil, "Access is denied."
  end)
  Fs.RENAME_PAUSE = 0
  local ok, err = pcall(on, true, {}, function()
    local moved = Fs.rename(src, dest, function()
      checks = checks + 1
    end)
    T.assert_true(not moved)
    T.assert_eq(renames, 1 + Fs.RENAME_TRIES)
    T.assert_eq(checks, Fs.RENAME_TRIES, "once before each further try; the caller checked before the first")

    -- The lock is lost during the second wait: no rename after that.
    renames, checks = 0, 0
    local went, why = pcall(Fs.rename, src, dest, function()
      checks = checks + 1
      if checks == 2 then
        error("lost the lock", 0)
      end
    end)
    T.assert_eq(went, false)
    T.assert_eq(why, "lost the lock")
    T.assert_eq(renames, 2, "the first try and one more")

    renames = 0
    T.assert_true(not Fs.rename(src, dest), "without a check it is tried as before")
    T.assert_eq(renames, 1 + Fs.RENAME_TRIES)

    -- An atomic write hands its check on to its rename (review, 2026-12-11): the lockfile, the
    -- build records, and the shell approvals are written that way. Stopped by the check, it
    -- takes its temp file with it and leaves the file to the lock's new owner.
    renames, checks = 0, 0
    local wrote, werr = pcall(Fs.write_in_dir, records, "mine", function()
      checks = checks + 1
      if checks == 2 then
        error("lost the lock", 0)
      end
    end)
    T.assert_eq(wrote, false)
    T.assert_eq(werr, "lost the lock")
    T.assert_eq(renames, 2, "the first try and one more")
    renames = 0
    T.assert_eq((Fs.write_file(records, "mine", { parents = false })), false, "without a check, as before")
    T.assert_eq(renames, 1 + Fs.RENAME_TRIES)

    -- `swap_dir` hands its check on to the renames it makes.
    renames, checks = 0, 0
    local swapped, serr = Fs.swap_dir(src, old, old .. ".aside", function()
      checks = checks + 1
    end)
    T.assert_eq(swapped, false)
    T.assert_true(serr and serr:find("aside", 1, true), tostring(serr))
    T.assert_eq(checks, 1 + Fs.RENAME_TRIES)

    -- The move that never replaces: `ren` fails with nothing at the destination.
    local rens, listing = 0, LISTING
    with_commands(function(argv)
      local line = line_of(argv)
      if is_listing(line) then
        return ok_result(utf16(listing))
      end
      T.assert_eq(line, "ren !CLUTCH_A! !CLUTCH_B!")
      rens = rens + 1
      return { ok = false, code = 1, stdout = "", stderr = "Access is denied.\r\n", timed_out = false }
    end, function()
      checks = 0
      local done, nerr = Fs.rename_noreplace(src, dest, function()
        checks = checks + 1
      end)
      T.assert_eq(done, false)
      T.assert_true(nerr and nerr:find("Could not move", 1, true), tostring(nerr))
      T.assert_eq(rens, 1 + Fs.RENAME_TRIES)
      T.assert_eq(checks, Fs.RENAME_TRIES)

      rens, checks = 0, 0
      went, why = pcall(Fs.rename_noreplace, src, dest, function()
        error("lost the lock", 0)
      end)
      T.assert_eq(went, false)
      T.assert_eq(why, "lost the lock")
      T.assert_eq(rens, 1, "nothing is moved after the lock is lost")

      -- Whether something is at the destination can't be told: no further try, and no claim
      -- that something is there.
      rens, listing = 0, (LISTING:gsub("%*e ok", "*e failed"))
      done, nerr = Fs.rename_noreplace(src, dest)
      T.assert_eq(done, false)
      T.assert_eq(rens, 1)
      T.assert_true(nerr and not nerr:find("already exists", 1, true), tostring(nerr))
    end)
  end)
  rawset(os, "rename", rename)
  Fs.RENAME_PAUSE = pause
  T.assert_true(ok, err)
  T.assert_eq(Fs.read_file(src), "x")
  T.assert_eq(Fs.read_file(records), "theirs", "what the lock's next owner wrote is still there")
  for _, entry in ipairs(Fs.list_dir(Util.join(T.tmp, "ren"))) do
    T.assert_true(not entry.name:find(".tmp.", 1, true), "a temp file was left behind: " .. entry.name)
  end
end)

T.test("the files an operation rewrites under its lock hand the lock check to their write", function()
  local Builds = require("clutch.manage.builds")
  local Lock = require("clutch.manage.lock")
  local Shell = require("clutch.manage.shell")
  local base = Util.join(T.tmp, "guarded")
  require("clutch").setup({}, {
    root = Util.join(base, "data"),
    config_dir = Util.join(base, "config"),
    lockfile = Util.join(base, "config", "clutch-lock.json"),
    state_dir = Util.join(base, "state"),
    git = { filter = false },
    actions = { enabled = false },
    install = { missing = false },
  })
  Fs.write_file(Config.options.lockfile, "{}\n")
  -- The loaders are written once their directory exists.
  Fs.mkdir_p(Shell.loader_dir())
  Lock.reset()
  Builds.load()
  local write = Fs.write_file
  ---@type table<string, fun()|false>
  local guards = {}
  ---@diagnostic disable-next-line: duplicate-set-field -- records each write's check; put back below
  Fs.write_file = function(path, content, opts)
    guards[path] = opts and opts.guard or false
    return write(path, content, opts)
  end
  local ok, err = pcall(function()
    T.assert_true(Lock.update())
    T.assert_true(Builds.save())
    T.assert_true(Shell.save_trust({}))
    Shell.sync_loaders()
  end)
  Fs.write_file = write
  T.assert_true(ok, err)
  local written = { Config.options.lockfile, Builds.path(), Shell.trust_path() }
  for _, shell in ipairs(Shell.SHELLS) do
    written[#written + 1] = Shell.loader_path(shell)
  end
  for _, path in ipairs(written) do
    T.assert_eq(guards[path], Oplock.ensure, path)
  end
end)

T.test("the background run's line gives each argument a variable of its own", function()
  on(true, {}, function()
    local argv, env = Win.job(
      { "C:\\Program Files\\Rex Server\\rex.exe", "do", "C:/x/bin/clutch.lua", "plugin=a&b", "dir=C:\\x\\" },
      "C:/state/out & put.log",
      "C:/state/exit"
    )
    assert(argv and type(env) == "table")
    T.assert_eq(
      (line_of(argv)),
      "!CLUTCH_C1! !CLUTCH_C2! !CLUTCH_C3! !CLUTCH_C4! !CLUTCH_C5! >!CLUTCH_LOG! 2>&1 <nul& >!CLUTCH_EXIT! echo !errorlevel!"
    )
    T.assert_eq(env.CLUTCH_C1, '"C:\\Program Files\\Rex Server\\rex.exe"')
    T.assert_eq(env.CLUTCH_C4, '"plugin=a&b"')
    T.assert_eq(env.CLUTCH_C5, '"dir=C:\\x\\\\"')
    T.assert_eq(env.CLUTCH_LOG, '"C:\\state\\out & put.log"')
    T.assert_eq(env.CLUTCH_EXIT, '"C:\\state\\exit"')

    argv, env = Win.job({ "rex", "a\nb" }, "C:/l", "C:/e")
    T.assert_eq(argv, nil, "an argument with a line break starts nothing")
    T.assert_true(type(env) == "string" and env:find("line break", 1, true), "and says why")

    argv, env = Win.later({ "C:\\rex.exe", "config", "reload" }, 1)
    assert(argv and type(env) == "table")
    T.assert_eq((line_of(argv)), "ping -n 2 127.0.0.1 >nul& !CLUTCH_C1! !CLUTCH_C2! !CLUTCH_C3! >nul 2>&1 <nul")
  end)
end)

T.test("git sizes path batches for the current platform before the item limit", function()
  -- Each item uses 256 bytes including quoting and the repeated flag.
  local items = {}
  local flag = #"--cacheinfo" + 3
  for i = 1, 129 do
    items[i] = ("x"):rep(256 - 3 - flag)
  end
  on(true, nil, function()
    local ranges = Git.arg_ranges(items, flag)
    T.assert_eq(#ranges, 3)
    T.assert_eq(table.concat(ranges[1], "-"), "1-64")
    T.assert_eq(table.concat(ranges[2], "-"), "65-128")
    T.assert_eq(table.concat(ranges[3], "-"), "129-129")
  end)
  on(false, nil, function()
    local ranges = Git.arg_ranges(items, flag)
    T.assert_eq(#ranges, 1)
    T.assert_eq(table.concat(ranges[1], "-"), "1-129")
  end)
end)

T.test("git's hooks path is the null device of the system it runs on", function()
  on(false, nil, function()
    T.assert_eq(Git.no_hooks(), "/dev/null")
    T.assert_true(table.concat(Git.safe_flags(), " "):find("core.hooksPath=/dev/null", 1, true))
  end)
  on(true, nil, function()
    -- On Windows `/dev/null` is the directory \dev\null of the current drive.
    T.assert_eq(Git.no_hooks(), "NUL")
    local flags = table.concat(Git.safe_flags(), " ")
    T.assert_true(flags:find("core.hooksPath=NUL", 1, true))
    T.assert_true(not flags:find("/dev/null", 1, true))
    T.assert_true(flags:find("core.autocrlf=false", 1, true))
  end)
end)

T.test("Windows Log disables automatic signature checks and ignores inherited repository overrides", function()
  local repo = T.make_repo("logflags", "logflags")
  assert(Process.find_git())
  on(true, nil, function()
    local called = false
    with_commands(function(argv, opts)
      T.assert_true(table.concat(argv, " "):find("-c log.showSignature=false log ", 1, true))
      T.assert_eq(opts.env.GIT_DIR, false)
      T.assert_eq(opts.env.GIT_CONFIG_COUNT, false)
      called = true
      return { ok = true, code = 0, stdout = "", stderr = "" }
    end, function()
      Git.log(repo.work, { "-5" })
    end)
    T.assert_true(called)
  end)
end)

T.test("a string build step runs with /bin/sh everywhere but Windows", function()
  on(false, nil, function()
    local sh, path_dir = Git.shell()
    T.assert_eq(sh, "/bin/sh")
    T.assert_eq(path_dir, nil)
  end)
end)

T.test("the default directories on Windows are Rex's own, and an XDG variable still wins", function()
  local win = { APPDATA = "C:\\Users\\me\\AppData\\Roaming", LOCALAPPDATA = "C:\\Users\\me\\AppData\\Local" }
  on(true, win, function()
    local paths = Config.stdpaths()
    T.assert_eq(paths.config, "C:/Users/me/AppData/Roaming/rex")
    T.assert_eq(paths.data, "C:/Users/me/AppData/Local/rex")
    T.assert_eq(paths.state, "C:/Users/me/AppData/Local/rex/state")
    local defaults = Config.build_defaults()
    T.assert_eq(defaults.root, "C:/Users/me/AppData/Local/rex/clutch")
    T.assert_eq(defaults.lockfile, "C:/Users/me/AppData/Roaming/rex/clutch-lock.json")
    T.assert_eq(defaults.state_dir, "C:/Users/me/AppData/Local/rex/state/clutch")
  end)
  on(true, {
    APPDATA = win.APPDATA,
    LOCALAPPDATA = win.LOCALAPPDATA,
    XDG_CONFIG_HOME = "D:\\cfg",
    XDG_DATA_HOME = "D:\\data",
    XDG_STATE_HOME = "D:\\state",
  }, function()
    local paths = Config.stdpaths()
    T.assert_eq(paths.config, "D:/cfg/rex")
    T.assert_eq(paths.data, "D:/data/rex")
    T.assert_eq(paths.state, "D:/state/rex")
  end)
  on(true, { APPDATA = win.APPDATA, LOCALAPPDATA = win.LOCALAPPDATA, REX_CONFIG = "E:\\rex\\init.lua" }, function()
    T.assert_eq(Config.stdpaths().config, "E:/rex", "REX_CONFIG names the config directory")
    T.assert_eq(Config.stdpaths().data, "C:/Users/me/AppData/Local/rex")
  end)
  on(false, { APPDATA = win.APPDATA, LOCALAPPDATA = win.LOCALAPPDATA, XDG_DATA_HOME = "/x/data" }, function()
    T.assert_eq(Config.stdpaths().data, "/x/data/rex", "those variables mean nothing elsewhere")
  end)
end)

T.test("the script's default config file is the one in the directory setup() uses", function()
  local win = { APPDATA = "C:\\Users\\me\\AppData\\Roaming", LOCALAPPDATA = "C:\\Users\\me\\AppData\\Local" }
  on(true, win, function()
    T.assert_eq(Script.config_path({}), "C:/Users/me/AppData/Roaming/rex/init.lua")
    T.assert_eq(Util.dirname(Script.config_path({})), Config.build_defaults().config_dir)
    T.assert_eq(Script.config_path({ config = "D:\\x\\my.lua" }), "D:/x/my.lua", "config= comes first")
  end)
  on(true, { APPDATA = win.APPDATA, XDG_CONFIG_HOME = "D:\\cfg" }, function()
    T.assert_eq(Script.config_path({}), "D:/cfg/rex/init.lua", "an XDG variable still wins")
  end)
  on(true, { APPDATA = win.APPDATA, REX_CONFIG = "E:\\rex\\other.lua" }, function()
    T.assert_eq(Script.config_path({}), "E:/rex/other.lua", "REX_CONFIG names the file itself")
  end)
  on(false, { APPDATA = win.APPDATA }, function()
    T.assert_eq(
      Script.config_path({}),
      Util.join(Util.xdg("XDG_CONFIG_HOME", "/.config"), "rex", "init.lua"),
      "APPDATA means nothing elsewhere"
    )
  end)
end)

T.test("a drive's root and a share keep their shape on Windows", function()
  on(true, nil, function()
    T.assert_eq(Util.norm("C:\\"), "C:/")
    T.assert_eq(Util.norm("C:\\Users\\me\\"), "C:/Users/me")
    T.assert_eq(Util.dirname("C:/x"), "C:/", "not `C:`, which is the drive's working directory")
    T.assert_eq(Util.dirname("C:/"), "C:/")
    T.assert_eq(Util.join("C:/", "x"), "C:/x")
    T.assert_eq(Util.norm("\\\\server\\share\\dir\\"), "//server/share/dir")
    T.assert_eq(Util.join("//server/share", "a", "b"), "//server/share/a/b")
    T.assert_eq(Util.dirname("//server/share/a"), "//server/share")
    T.assert_eq(Util.norm("C:/a//b"), "C:/a/b")
  end)
  on(false, nil, function()
    T.assert_eq(Util.norm("//a//b/"), "/a/b", "elsewhere two slashes are one")
    T.assert_eq(Util.dirname("C:/x"), "C:")
  end)
end)

T.test("a relative path with a colon is something else on Windows", function()
  on(true, nil, function()
    T.assert_eq(Platform.is_plain_rel("shell/x.zsh"), true)
    T.assert_eq(Platform.is_plain_rel("C:x.zsh"), false, "relative to drive C's working directory")
    T.assert_eq(Platform.is_plain_rel("shell/x.zsh:stream"), false)
    T.assert_eq(Platform.is_plain_rel("C:/x.zsh"), false)
    T.assert_eq(Platform.is_plain_rel(""), false)
  end)
  on(false, nil, function()
    T.assert_eq(Platform.is_plain_rel("C:x.zsh"), true, "an ordinary name elsewhere")
    T.assert_eq(Platform.is_plain_rel("/x.zsh"), false)
  end)
end)

T.test("a plugin can't be named after a Windows device or end in a dot there", function()
  on(true, nil, function()
    for _, name in ipairs({ "nul", "NUL", "con.rex", "Aux.nvim", "com1", "LPT9.x", "trailing." }) do
      local ok, why = Spec.validate_name(name)
      T.assert_eq(ok, false, name)
      T.assert_true(why and why:find("Windows", 1, true), name)
    end
    for _, name in ipairs({ "null", "console.rex", "com10", "a.nul", "ok.rex" }) do
      T.assert_eq((Spec.validate_name(name)), true, name)
    end
  end)
  on(false, nil, function()
    T.assert_eq((Spec.validate_name("nul")), true, "fine elsewhere")
    T.assert_eq((Spec.validate_name("trailing.")), true)
  end)
end)

T.test("a plugin's block program isn't declared on Windows, and the plugin says why", function()
  local Block = require("clutch.core.block")
  local Loader = require("clutch.core.loader")
  local calls, logs = {}, {}
  local plugin =
    { name = "weather.rex", dir = "C:/p/weather.rex", block = "bin/weather-block", _ = { installed = true } }
  -- A path Windows reads as something else is wrong before anything else is asked.
  local odd = { name = "odd.rex", dir = "C:/p/odd.rex", block = "C:x", _ = { installed = true } }
  local saved = { Block._declare, Config.plugins, Util.log }
  Block._declare = function(entry)
    calls[#calls + 1] = entry
  end
  Config.plugins = { [plugin.name] = plugin, [odd.name] = odd }
  Util.log = function(level, msg)
    logs[#logs + 1] = level .. " " .. msg
  end
  local ok, err = pcall(on, true, nil, function()
    Block.reset()
    Block.declare_all(setmetatable({
      in_config_load = function()
        return true
      end,
    }, { __index = Loader }))
  end)
  Block._declare, Config.plugins, Util.log = saved[1], saved[2], saved[3]
  if not ok then
    error(err, 0)
  end
  T.assert_eq(#calls, 0)
  local state = plugin._.block
  T.assert_true(state.problem and state.unsupported, Util.inspect(state))
  T.assert_true(state.reason:find("Windows", 1, true), state.reason)
  T.assert_true(odd._.block.invalid, Util.inspect(odd._.block))
  table.sort(logs)
  T.assert_eq(#logs, 2, Util.inspect(logs))
  T.assert_true(logs[1]:find("^error Not declaring the block of `odd.rex`"), logs[1])
  T.assert_true(logs[2]:find("^warn Not starting the blocks of weather.rex: .*Windows"), logs[2])
end)

T.test("Windows' own words for a missing file count as missing", function()
  on(true, nil, function()
    T.assert_eq(Fs.is_missing("open C:\\x\\y: The system cannot find the file specified.", 1), true)
    T.assert_eq(Fs.is_missing("open C:\\x\\y: The system cannot find the path specified.", 1), true)
    T.assert_eq(Fs.is_missing("open C:\\x\\y: Access is denied.", 1), false)
    T.assert_eq(Fs.is_missing("open C:\\x\\y: The system cannot find the file specified.", nil), false)
  end)
  on(false, nil, function()
    T.assert_eq(Fs.is_missing("open C:\\x\\y: The system cannot find the file specified.", 1), false)
    T.assert_eq(Fs.is_missing("open /x/y: no such file or directory", 1), true)
  end)
end)

T.test("a program is found on PATH by opening files, with PATHEXT's extensions", function()
  local bin = Util.join(T.tmp, "bin dir")
  Fs.mkdir_p(bin)
  Fs.write_file(Util.join(bin, "tool.exe"), "x")
  Fs.write_file(Util.join(bin, "other.cmd"), "x")
  on(true, { PATH = "C:\\nowhere;" .. bin .. "\\", PATHEXT = ".COM;.EXE;.CMD" }, function()
    Process.clear_cache()
    T.assert_eq(Process.which("tool"), Platform.native(bin) .. "\\tool.exe")
    T.assert_eq(Process.which("other"), Platform.native(bin) .. "\\other.cmd")
    T.assert_eq(Process.which("tool.exe"), Platform.native(bin) .. "\\tool.exe", "a name with its extension")
    T.assert_eq(Process.which("absent"), nil)
    T.assert_eq(
      Process.which("git", { Util.join(bin, "tool") }),
      Platform.native(bin) .. "\\tool.exe",
      "extra paths first"
    )
  end)
  Process.clear_cache()
end)

T.test("Windows starts both pane viewers directly, even with spaces in the CLI path", function()
  local UI = require("clutch.ui")
  Config.setup({ root = Util.join(T.tmp, "pane root") })
  T.assert_eq(type(Config.options.ui.pane), "table", "the pane is on by default")
  local had = type(rex) == "table"
  if not had then
    ---@diagnostic disable-next-line: missing-fields -- a bare stand-in; the test fills in what is used
    _G.rex = {}
  end
  local saved = { session = rex.session, layout = rex.layout, find = Process.find_rex_cli }
  local cli = "C:/Program Files/Rex/rex.exe"
  Process.find_rex_cli = function()
    return cli
  end
  local opened = 0
  local command
  local selected
  rex.session = {
    new_layer = function(args)
      local options = args.layout.block.options
      T.assert_eq(options.shell, "none")
      T.assert_eq(options.command[1], cli)
      T.assert_eq(options.command[2], "--autostart=false")
      command = table.concat(options.command, " ")
      opened = opened + 1
      return { layer_id = "layer:1", block_ids = { "block:1" }, revision = 2 }
    end,
  }
  rex.layout = {
    block = function(b)
      return { block = b }
    end,
  }
  local ok, err = pcall(on, true, nil, function()
    T.assert_true(UI.open_run("1-2-3"))
    T.assert_true(UI.open_report("health"))
    T.assert_eq(command:find(" checkouts=", 1, true), nil)
    -- A relative test filename can make the real checkout ".". Exercise
    -- the Windows command length limit with known absolute paths in both cases.
    local manage = require("clutch.manage")
    local select_repos = manage.log_repos
    local dir = "C:/Plugins/one"
    manage.log_repos = function()
      return { { name = "one", dir = dir } }
    end
    local small = UI.open_report("log")
    local short_command = command
    T.assert_true(UI.open_report("log", { plugin = "one", limit = 4 }))
    selected = assert(Util.json_decode(assert(command:match(" %-%-args (.+)$"))))
    dir = "C:/" .. string.rep("a", 17000)
    local shown = UI.open_report("log")
    local long_command = command
    T.assert_true(UI.open_report("log", { plugin = "1e3", limit = 4 }))
    local named = assert(Util.json_decode(assert(command:match(" %-%-args (.+)$"))))
    T.assert_eq(named.plugin, "1e3")
    T.assert_eq(named.limit, 4)
    T.assert_eq(named.checkouts, nil)
    T.assert_true(#command < 32767)
    manage.log_repos = select_repos
    T.assert_true(small)
    T.assert_true(short_command:find(" checkouts=", 1, true))
    T.assert_true(shown)
    T.assert_eq(long_command:find(" checkouts=", 1, true), nil)
    T.assert_eq(opened, 6)
  end)
  Process.find_rex_cli = saved.find
  rex.session, rex.layout = saved.session, saved.layout
  if not had then
    _G.rex = nil
  end
  T.assert_true(ok, err)
  T.assert_eq(selected.plugin, "one")
  T.assert_true(Util.is_list(selected.checkouts), "the named Log must carry an array of checkouts")
  T.assert_eq(selected.checkouts[1].name, "one")
  T.assert_eq(selected.checkouts[1].dir, "C:/Plugins/one")
  local output = {}
  local log, find, console = Git.log, Process.find_git, Process.has_console
  Process.find_git = function()
    return "git.exe"
  end
  Git.log = function(dir, args)
    T.assert_eq(dir, "C:/Plugins/one")
    T.assert_eq(args[1], "-4")
    return { { commit = "abc1234", short = "abc1234", date = "2026-12-16", author = "Dev", subject = "local commit" } }
  end
  local ran, code = pcall(on, true, nil, function()
    local status = Script.main(selected, {
      report = {
        invoke = function()
          error("the named viewer has the checkouts already")
        end,
        write = function(text)
          output[#output + 1] = text
        end,
        focus = function() end,
        sleep = function() end,
        size = function()
          return 100, 24
        end,
        wait = function()
          return "q"
        end,
      },
    })
    T.assert_eq(status, 0, table.concat(output))
  end)
  Git.log, Process.find_git, Process.has_console = log, find, console
  T.assert_true(ran, code)
  T.assert_true(table.concat(output):find("local commit", 1, true))
end)

T.test("cmd finding no directory counts only when Rex finds none either", function()
  -- What `cmd` answers for a path that is too long for it, or on a share it can't reach.
  local none = ok_result(utf16("*l\r\n*d\r\n*f\r\n*e none\r\n"))
  local dir = Util.join(T.tmp, "beyond cmd")
  Fs.mkdir_p(Util.join(dir, "empty"))
  Fs.write_file(Util.join(dir, "file"), "x")
  local ran = {}
  local open = io.open
  local ok, err = pcall(on, true, {}, function()
    with_commands(function(argv)
      ran[#ran + 1] = line_of(argv)
      return none
    end, function()
      local entries, lerr = Win.list(dir)
      T.assert_eq(entries, nil, "the directory is there")
      T.assert_true(lerr and lerr:find("may be too long", 1, true), tostring(lerr))
      T.assert_eq((Win.remove(Util.join(dir, "file"))), false, "what it holds is unknown, so not gone")
      local gone, rerr = Win.rmdir(Util.join(dir, "empty"))
      T.assert_eq(gone, false)
      T.assert_true(rerr and rerr:find("may be too long", 1, true), tostring(rerr))
      T.assert_eq(#assert(Win.list(Util.join(dir, "gone"))), 0, "nothing for either: no entries")

      local share = "//server/share/plugins"
      rawset(io, "open", function(name, mode)
        if name:sub(1, #share) == share then
          return nil, name .. ": The network path was not found.", 53
        end
        return open(name, mode)
      end)
      entries, lerr = Win.list(share)
      T.assert_eq(entries, nil, "a share that is out of reach isn't empty")
      T.assert_true(lerr and lerr:find("network path was not found", 1, true), tostring(lerr))
      T.assert_eq((Win.remove(share .. "/a.rex")), false)
    end)
  end)
  rawset(io, "open", open)
  T.assert_true(ok, err)
  for _, line in ipairs(ran) do
    T.assert_true(is_listing(line), "nothing but listings ran: " .. line)
  end
  T.assert_eq(Fs.read_file(Util.join(dir, "file")), "x")
end)

T.test("a file in the way is never taken for the directory to create", function()
  local file = Util.join(T.tmp, "in the way")
  Fs.write_file(file, "x")
  on(true, {}, function()
    -- What `cmd` answers on a share, where `if exist` finds `file/` too.
    with_commands(function()
      return ok_result("")
    end, function()
      local ok, err = Win.mkdir_p(file)
      T.assert_eq(ok, false)
      T.assert_true(err and err:find("a file is there", 1, true), tostring(err))

      -- One that another program holds for itself can't be opened to see what it is.
      local open = io.open
      rawset(io, "open", function(name, mode)
        if name == file then
          return nil, name .. ": The process cannot access the file.", 32
        end
        return open(name, mode)
      end)
      ok, err = Win.mkdir_p(file)
      rawset(io, "open", open)
      T.assert_eq(ok, false, "a file that can't be opened")
      T.assert_true(err and err:find("Failed to create directory", 1, true), tostring(err))
    end)

    -- Another program makes a file between the look and the command.
    local late = Util.join(T.tmp, "late")
    with_commands(function()
      assert(Fs.write_file(late, "x"))
      return ok_result("")
    end, function()
      local ok, err = Win.mkdir_p(late)
      T.assert_eq(ok, false, "a file that came after the look")
      T.assert_true(err and err:find("a file is there", 1, true), tostring(err))
    end)
  end)
  T.assert_eq(Fs.read_file(file), "x")
end)

T.test("a listing that failed stops what would open, replace, or remove a link", function()
  local root = Util.join(T.tmp, "unlisted")
  Config.setup({ root = root })
  local lock, new, live = Oplock.path(), Util.join(root, "new"), Util.join(root, Me.NAME)
  local olds = {}
  for i = 1, 2 do
    local name = Me.OLD_PREFIX .. i .. "-1"
    olds[i] = { name = name, path = Util.join(root, name), type = "directory" }
    assert(Fs.write_file(Util.join(olds[i].path, "f"), "old " .. i))
  end
  assert(Fs.write_file(lock, "9-9-9 0\n"))
  assert(Fs.write_file(Util.join(new, "f"), "new"))
  local hold, was_me, started = Process.hold, Config.me, 0
  ---@diagnostic disable-next-line: duplicate-set-field -- a stand-in for the helper; put back below
  Process.hold = function()
    started = started + 1
    return "busy", nil
  end
  Config.me = nil
  local ok, err = pcall(on, true, nil, function()
    Oplock.set_helpers(nil)
    with_commands(function(argv)
      T.assert_true(is_listing(line_of(argv)), "nothing but listings ran: " .. line_of(argv))
      return ok_result(utf16("*l\r\n*d\r\n*f\r\n*e failed\r\n"))
    end, function()
      local got, why = Oplock.acquire()
      T.assert_eq(got, false)
      T.assert_eq(started, 0, "no helper opens a lock file that may be a link")
      T.assert_true(why and why:find("Could not take the operation lock", 1, true), tostring(why))
      T.assert_true(why and why:find("can't be read", 1, true), tostring(why))

      -- Nothing opens `live`: it may be a link to nothing, or not there.
      got, why = Fs.swap_dir(new, live, Util.join(root, "aside"))
      T.assert_eq(got, false)
      T.assert_true(why and why:find("can't be read", 1, true), tostring(why))
      T.assert_eq(Me.recover(olds), nil)
    end)
  end)
  Process.hold, Config.me = hold, was_me
  Oplock.set_helpers(nil)
  T.assert_true(ok, err)
  T.assert_eq(Fs.read_file(lock), "9-9-9 0\n")
  T.assert_eq(Fs.read_file(Util.join(new, "f")), "new", "the new one wasn't moved")
  T.assert_eq(Fs.exists(live), false)
  for i, old in ipairs(olds) do
    T.assert_eq(Fs.read_file(Util.join(old.path, "f")), "old " .. i, "every old one is kept")
  end
end)

T.test("the operation lock's helper on Windows is cmd", function()
  on(true, { ComSpec = "C:\\Windows\\System32\\cmd.exe" }, function()
    Oplock.set_helpers(nil)
    local helper = assert(Oplock.helper())
    T.assert_eq(helper.name, "cmd")
    T.assert_eq(helper.bin, "C:\\Windows\\System32\\cmd.exe")
    T.assert_eq(helper.busy, 75)
  end)
  Oplock.set_helpers(nil)
  if not Platform.windows then
    T.assert_true((Oplock.helper() or {}).name ~= "cmd", "found anew elsewhere")
  end
end)

T.test("a Windows lock that can't be opened for writing is held only if the probe says so", function()
  Config.setup({ root = Util.join(T.tmp, "probed lock") })
  local path = Oplock.path()
  T.assert_true(Fs.write_file(path, "9-9-9 0\n"))
  local open = io.open
  local function held(readable, answer)
    local asked = 0
    Oplock.set_helpers(nil)
    rawset(io, "open", function(name, mode)
      if name == path and (mode == "r+" or not readable) then
        return nil, name .. ": Permission denied", 13
      end
      return open(name, mode)
    end)
    local res
    local ok, err = pcall(on, true, nil, function()
      with_commands(function(argv)
        asked = asked + 1
        T.assert_eq(line_of(argv), line_of((assert(Win.command(Win.PROBE, { A = path })))))
        return answer[1], answer[2]
      end, function()
        res = { Oplock.held() }
      end)
    end)
    rawset(io, "open", open)
    Oplock.set_helpers(nil)
    T.assert_true(ok, err)
    return res[1], res[4], asked
  end
  local function exit(code, timed_out)
    return { { ok = code == 0, code = code, stdout = "", stderr = "", timed_out = timed_out == true } }
  end
  T.assert_eq((held(true, exit(75))), true)
  T.assert_eq((held(true, exit(0))), false)
  for why, answer in pairs({
    ["exit status 1"] = exit(1),
    ["it timed out"] = exit(75, true),
    ["no cmd"] = { nil, "no cmd" },
  }) do
    local answered, err, asked = held(true, answer)
    T.assert_eq(answered, nil, why)
    T.assert_true(tostring(err):find(why, 1, true), tostring(err))
    T.assert_eq(asked, 1)
  end
  -- A holder lets others read the file. One that can't be read says nothing about the lock.
  local answered, err, asked = held(false, exit(75))
  T.assert_eq(answered, nil)
  T.assert_true(tostring(err):find("Permission denied", 1, true), tostring(err))
  T.assert_eq(asked, 0)
end)

T.test("a free Windows lock needs no command and keeps its holder line", function()
  local root = Util.join(T.tmp, "free lock")
  Config.setup({ root = root })
  local path = Oplock.path()
  T.assert_true(Fs.write_file(path, "9-9-9 0\n"))
  Oplock.set_helpers(nil)
  local ok, err = pcall(on, true, nil, function()
    with_commands(function()
      error("a free lock started a command")
    end, function()
      T.assert_eq((Oplock.held()), false)
    end)
  end)
  Oplock.set_helpers(nil)
  T.assert_true(ok, err)
  T.assert_eq(Fs.read_file(path), "9-9-9 0\n")
end)

T.test("each try for the lock that is told busy closes its helper", function()
  local root = Util.join(T.tmp, "busy root")
  Fs.mkdir_p(root)
  Config.setup({ root = root })
  T.assert_true(Fs.write_file(Oplock.path(), "9-9-9 0\n"))
  local hold = Process.hold
  local started, closed = 0, 0
  ---@diagnostic disable-next-line: duplicate-set-field -- a stand-in for the helper; put back below
  Process.hold = function()
    started = started + 1
    local open = true
    return "busy",
      {
        close = function()
          if open then
            open = false
            closed = closed + 1
          end
        end,
        running = function()
          return open
        end,
      }
  end
  local open, denied = io.open, true
  rawset(io, "open", function(name, mode)
    if denied and name == Oplock.path() and mode == "r+" then
      return nil, name .. ": The process cannot access the file.", 32
    end
    return open(name, mode)
  end)
  local ok, err = pcall(on, true, { ComSpec = "C:\\Windows\\System32\\cmd.exe" }, function()
    Oplock.set_helpers(nil)
    with_commands(function(argv)
      if is_listing(line_of(argv)) then
        return ok_result(utf16("*l\r\n*d\r\n*f\r\n.oplock\r\n*e ok\r\n"))
      end
      return { ok = false, code = 75, stdout = "", stderr = "", timed_out = false }
    end, function()
      local got, why = Oplock.acquire()
      T.assert_eq(got, false)
      T.assert_true(why and why:find("Another clutch.rex operation", 1, true), tostring(why))
      T.assert_eq(started, Oplock.WINDOWS_TRIES)
      T.assert_eq(closed, started, "none is left running")

      -- `cmd` says the same of a file it can't open or create: a free one that is there, and none.
      denied = false
      for _, label in ipairs({ "a free lock file", "no lock file" }) do
        got, why = Oplock.acquire()
        T.assert_eq(got, false, label)
        T.assert_true(why and why:find("Could not take the operation lock", 1, true), label .. ": " .. tostring(why))
        T.assert_true(why and why:find("may be too long", 1, true), label .. ": " .. tostring(why))
        T.assert_eq(closed, started, label)
        os.remove(Oplock.path())
      end
    end)
  end)
  rawset(io, "open", open)
  Process.hold = hold
  Oplock.set_helpers(nil)
  T.assert_true(ok, err)
end)

T.test("Windows menu and busy responses read only the run files", function()
  local Job = require("clutch.manage.job")
  Job.pin(T.tmp .. "/menu")
  local ok, err = pcall(function()
    local id = assert(Job.reserve())
    local line = "10-20-30 0"
    Job.write_run(id, { state = "running", cmd = "sync" })
    Job.publish(id)
    assert(Job.note_lock(id, line))
    assert(Fs.write_file(Job.pid_path(id), "4242\n"))
    on(true, { SystemRoot = "C:/Windows" }, function()
      with_commands(function()
        error("server started a command")
      end, function()
        T.assert_eq(assert(Job.last()).state, "running")
        T.assert_eq(Job.lock_holder(line), id)
      end)
    end)
  end)
  Job.pin(nil)
  T.assert_true(ok, err)
end)

T.test("Windows PID checks need positive evidence and pass only data to PowerShell", function()
  local Job = require("clutch.manage.job")
  on(true, { SystemRoot = "C:/Windows" }, function()
    local answer, refused
    with_commands(function(argv, opts)
      T.assert_true(argv[1]:find("powershell.exe", 1, true))
      T.assert_eq(argv[2], "-NoProfile")
      T.assert_eq(argv[3], "-NonInteractive")
      if opts.env then
        -- A liveness check: a viewer waits for it, so it keeps the short limit.
        T.assert_eq(opts.env.CLUTCH_PID, "4242")
        T.assert_true(not argv[5]:find("4242", 1, true))
        T.assert_eq(opts.timeout, 5)
      else
        -- The worker's own lookup: once per run, with the long limit.
        T.assert_eq(opts.timeout, Win.OWN_PID_SECONDS)
      end
      return answer, refused
    end, function()
      -- Decision 33: a cold Windows PowerShell start has taken more than 5 seconds.
      T.assert_eq(Win.OWN_PID_SECONDS, 30)
      T.assert_true(Job.alive(4242))
      for _, case in ipairs({
        { { ok = false, code = 1, stdout = "dead", stderr = "broken\r\n" }, "failed (exit 1): broken" },
        { { ok = true, timed_out = true, stdout = "dead" }, ("no answer in %d seconds"):format(Win.OWN_PID_SECONDS) },
        { { ok = true, stderr = "denied", stdout = "dead" }, "wrote an error: denied" },
        { { ok = true, stdout = "other\ndead" }, "answered: other\ndead" },
        { { ok = true, stdout = "" }, "answered: " },
      }) do
        answer = case[1]
        T.assert_true(Job.alive(4242))
        local pid, why = Win.own_pid()
        T.assert_eq(pid, nil)
        T.assert_true(type(why) == "string" and why:find(case[2], 1, true) ~= nil, tostring(why))
      end
      -- A PowerShell that can't be started says nothing about any process.
      answer, refused = nil, "not found"
      T.assert_true(Job.alive(4242))
      local absent_pid, absent_why = Win.own_pid()
      T.assert_eq(absent_pid, nil)
      T.assert_true(tostring(absent_why):find("did not run: not found", 1, true) ~= nil, tostring(absent_why))
      refused = nil
      -- A word that isn't a number is no pid either.
      answer = { ok = true, stdout = "dead\r\n" }
      local word_pid, word_why = Win.own_pid()
      T.assert_eq(word_pid, nil)
      T.assert_true(tostring(word_why):find("answered: dead", 1, true) ~= nil, tostring(word_why))
      T.assert_true(not Job.alive(4242))
      T.assert_true(Job.alive("4242&echo dead"))
      answer = { ok = true, stdout = "4242\r\n" }
      T.assert_eq(Win.own_pid(), 4242)
    end)
  end)
  -- Without `SystemRoot` there is no PowerShell to name, and nothing is started.
  on(true, {}, function()
    with_commands(function()
      error("started a command without SystemRoot")
    end, function()
      local pid, why = Win.own_pid()
      T.assert_eq(pid, nil)
      T.assert_eq(why, "SystemRoot is not set")
      T.assert_true(Job.alive(4242))
    end)
  end)
end)

--- Run `fn` with `answer(method, args)` standing in for `rex.call`, also where there is no Rex.
local function with_call(answer, fn)
  local was = rawget(_G, "rex")
  rawset(_G, "rex", { exec = {}, call = answer })
  local ok, err = pcall(fn)
  rawset(_G, "rex", was)
  if not ok then
    error(err, 0)
  end
end

T.test("a Windows worker takes its PID from the server only when it was told the server is here", function()
  local Job = require("clutch.manage.job")
  local id = "1-1-1"
  Job.pin(Util.join(T.tmp, "server-pid"))
  Fs.mkdir_p(Job.run_dir(id))
  local function recorded(answer, here)
    os.remove(Job.pid_path(id))
    local asked, probed = 0, 0
    local pid
    on(true, { SystemRoot = "C:/Windows" }, function()
      with_call(function(method)
        T.assert_eq(method, "server.whoami")
        asked = asked + 1
        return answer()
      end, function()
        with_commands(function(argv)
          T.assert_true(argv[1]:find("powershell.exe", 1, true))
          probed = probed + 1
          return ok_result("77\r\n")
        end, function()
          pid = Job.record_own_pid(id, here)
        end)
      end)
    end)
    T.assert_eq(tonumber(Fs.read_file(Job.pid_path(id))), pid)
    return pid, asked, probed
  end
  local function whoami(fields)
    local principal = { kind = "windows_peer", transport = "named_pipe", pid = 4242 }
    for k, v in pairs(fields or {}) do
      principal[k] = v
    end
    return function()
      return { principal = principal }
    end
  end
  local ok, err = pcall(function()
    local pid, asked, probed = recorded(whoami(), true)
    T.assert_eq(pid, 4242)
    T.assert_eq(asked, 1)
    T.assert_eq(probed, 0, "PowerShell isn't started")
    -- The PID may be another machine's when nobody said where the server is.
    for _, here in ipairs({ false, "true" }) do
      pid, asked, probed = recorded(whoami(), here)
      T.assert_eq(pid, 77)
      T.assert_eq(asked, 0, "not asked")
      T.assert_eq(probed, 1)
    end
    pid, asked = recorded(whoami(), nil)
    T.assert_eq(pid, 77)
    T.assert_eq(asked, 0, "not asked")
    -- An answer that doesn't identify this process is no answer.
    for why, answer in pairs({
      ["an error"] = function()
        return nil, "timed out"
      end,
      ["a raised error"] = function()
        error("no connection")
      end,
      ["no principal"] = function()
        return {}
      end,
      ["another kind of client"] = whoami({ kind = "tailscale" }),
      ["another transport"] = whoami({ transport = "tcp" }),
      ["no pid"] = whoami({ pid = false }),
      ["a pid in words"] = whoami({ pid = "4242" }),
      ["pid 0"] = whoami({ pid = 0 }),
      ["half a pid"] = whoami({ pid = 42.5 }),
      ["a pid too large to look up"] = whoami({ pid = 2147483648 }),
    }) do
      pid, asked, probed = recorded(answer, true)
      T.assert_eq(pid, 77, why)
      T.assert_eq(asked, 1, why)
      T.assert_eq(probed, 1, why)
    end
  end)
  Job.pin(nil)
  T.assert_true(ok, err)
end)

T.test("a Windows run is told that its server is on this machine only when its address says so", function()
  local Job = require("clutch.manage.job")
  Config.setup({ root = Util.join(T.tmp, "local server"), state_dir = Util.join(T.tmp, "local server state") })
  local find, reserve, backend = Process.find_rex_cli, Job.reserve, Process._backend
  ---@type string[]
  local started = {}
  Process.find_rex_cli = function()
    return "C:/rex.exe"
  end
  Job.reserve = function()
    Fs.mkdir_p(Job.run_dir("1-1-1"))
    return "1-1-1"
  end
  Process._backend = {
    start = function(argv, opts)
      started = require("helpers.host").launch(argv, opts)
      return { pid = 1 }
    end,
  }
  --- What the run is told, by the address it is given and by how its arguments travel.
  local function told(address, args)
    started = {}
    -- Off Windows the directories are made before the switch: `cmd` makes them there.
    Fs.mkdir_p(Job.run_dir("1-1-1"))
    on(true, { ComSpec = "cmd.exe", REX_SERVER = address }, function()
      local res = Job.start("sync", args, { at_load = true })
      T.assert_true(res.started, Util.inspect(res))
    end)
    -- Only a plugin makes the arguments travel as JSON. Look for either form.
    local line = table.concat(started, " ")
    return (line:find('local_server\\":true', 1, true) or line:find(" local_server=true", 1, true)) ~= nil, line
  end
  local ok, err = pcall(function()
    for _, case in ipairs({ {}, { args = { plugin = "one" } } }) do
      local args = case.args
      -- Without an address the CLI takes the server on this machine.
      for _, address in ipairs({ "", "npipe:////./pipe/rex-S-1-5-21", "\\\\.\\pipe\\rex" }) do
        local yes, line = told(address, args)
        T.assert_true(yes, line)
      end
      for _, address in ipairs({
        "studio",
        "ssh://studio",
        "https://studio:7000",
        "tcp://127.0.0.1:7000",
        "npipe:////studio/pipe/rex",
        "npipe:////x/pipe/rex",
      }) do
        local yes, line = told(address, args)
        T.assert_true(not yes, line)
      end
    end
    -- Nobody else decides it.
    for _, args in ipairs({ { local_server = true }, { local_server = true, plugin = "one" } }) do
      local yes, line = told("studio", args)
      T.assert_true(not yes, line)
    end
  end)
  Process.find_rex_cli, Job.reserve, Process._backend = find, reserve, backend
  T.assert_true(ok, err)
end)

T.test("Windows bootstrap detaches, honors data roots and never clones a missing development path", function()
  local guide = assert(Fs.read_file(root_dir .. "/docs/windows.md")):gsub("\r", "")
  local code = assert(guide:match("```lua\n(.-)\n```"))
  local compile = loadstring
  local run = assert(compile("local rex, io, os = ...\n" .. code))
  local vars = { LOCALAPPDATA = "C:\\local & data", SystemRoot = "C:\\Windows" }
  local calls = 0
  local function start(argv, opts)
    calls = calls + 1
    T.assert_true(opts.detach and opts.stdout == false and opts.stderr == false)
    T.assert_eq(opts.env.GIT_TERMINAL_PROMPT, "0")
    local data = (vars.XDG_DATA_HOME or vars.LOCALAPPDATA):gsub("\\", "/")
    T.assert_eq(opts.env.CLUTCH_DEST, data .. "/rex/clutch/clutch.rex")
    T.assert_true(not table.concat(argv, " "):find(data, 1, true))
    return {}
  end
  local function missing()
    run({ exec = { start = start } }, {
      open = function()
        return nil
      end,
    }, {
      getenv = function(k)
        return vars[k]
      end,
    })
  end
  missing()
  vars.XDG_DATA_HOME = "D:/other"
  missing()
  vars.REX_CLUTCH_PATH = "D:/dev"
  local ok, err = pcall(missing)
  T.assert_true(not ok and tostring(err):find("REX_CLUTCH_PATH", 1, true))
  T.assert_eq(calls, 2)
end)

T.finish()
