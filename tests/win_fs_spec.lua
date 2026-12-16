-- The Windows runtime against a real Windows: files, links, the operation lock, hashing, the
-- background run's command line, and a shell build step, in directories whose names hold the
-- characters `cmd` gives a meaning. Skipped everywhere else; tests/win_spec.lua covers what any
-- OS can check.
--
--   rex do tests\win_fs_spec.lua        (on Windows, against a scratch Rex server)

local script_path = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("\\", "/")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Manage = require("clutch.manage")
local Oplock = require("clutch.manage.oplock")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Shell = require("clutch.manage.shell")
local Util = require("clutch.core.util")
local Win = require("clutch.core.win")
local clutch = require("clutch")

io.stderr:write("Running clutch.rex Windows file tests in " .. _VERSION .. "...\n")

if not Platform.windows then
  io.stderr:write("  SKIP  Windows file tests: this isn't Windows\n")
  return
end

local T = require("helpers.build").new("win_fs")

-- Every character `cmd` reads specially that a file name may hold, a space, and a letter
-- outside ASCII.
local ODD = "a & b (c) 100% %TEMP% ^ !x! é"
local base = Util.join(T.tmp, ODD)

local function write(path, content)
  local f = assert(io.open(path, "wb"))
  f:write(content or "x")
  f:close()
end

local function read(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local data = f:read("*a")
  f:close()
  return data
end

--- argv and environment of one `cmd` line, for a test that starts the process itself.
---@param line string
---@param paths? table<string, string>
---@param opts? ClutchWinCommandOpts
---@return string[] argv
---@return table<string, string> env
local function command(line, paths, opts)
  local argv, env = Win.command(line, paths, opts)
  assert(argv and type(env) == "table", tostring(env))
  ---@cast env table<string, string>
  return argv, env
end

--- A junction `link` to the directory `target` (no special rights needed).
local function junction(target, link)
  local res = Win.exec("mklink /j !B! !A! >nul", { A = target, B = link })
  assert(res and res.ok, "mklink /j failed for " .. link)
end

--- A symbolic link, which needs Developer Mode or an administrator. False when refused.
local function symlink(target, link, dir)
  local res = Win.exec((dir and "mklink /d" or "mklink") .. " !B! !A! >nul 2>&1", { A = target, B = link })
  return res ~= nil and res.ok
end

local function names(entries)
  local out = {}
  for _, e in ipairs(entries) do
    out[#out + 1] = e.name .. "=" .. e.type .. (e.broken and "!" or "")
  end
  return table.concat(out, " | ")
end

T.test("directories are created, with parents, where the name holds every odd character", function()
  local deep = Util.join(base, "one", "two")
  T.assert_eq(Fs.is_dir(base), false)
  local ok, err = Fs.mkdir_p(deep)
  T.assert_true(ok, err)
  T.assert_eq(Fs.is_dir(deep), true)
  T.assert_eq(Fs.exists(deep), true)
  T.assert_eq(Fs.is_file(deep), false)
  T.assert_true(Fs.mkdir_p(deep), "fine when it is there already")

  write(Util.join(base, "file.txt"))
  T.assert_eq(Fs.is_file(Util.join(base, "file.txt")), true)
  T.assert_eq(Fs.fast_file_exists(Util.join(base, "file.txt")), true)
  T.assert_eq(Fs.fast_file_exists(base), false, "a directory is no file")
  T.assert_eq(Fs.is_dir(Util.join(base, "file.txt")), false)
  ok, err = Fs.mkdir_p(Util.join(base, "file.txt"))
  T.assert_eq(ok, false, "a file is in the way")
  T.assert_true(err and err:find("Failed to create directory", 1, true), err)
  T.assert_eq(Fs.exists(Util.join(base, "nothing")), false)
end)

T.test("nothing at a path is told from something unreadable", function()
  local present, err = Fs.present(Util.join(base, "nothing"))
  T.assert_eq(present, false)
  T.assert_eq(err, nil)
  present = Fs.present(Util.join(base, "nothing", "under it"))
  T.assert_eq(present, false, "nor under a directory that isn't there")
  local data, rerr, missing = Fs.read_all(Util.join(base, "nothing"))
  T.assert_eq(data, nil)
  T.assert_eq(missing, true, rerr)
  present, err = Fs.present(base)
  T.assert_eq(present, true)
  T.assert_true(err ~= nil, "a directory is there but can't be read as a file")
  T.assert_eq(Fs.read_all(Util.join(base, "file.txt")), "x")
end)

T.test("mkdir creates one directory, and only where nothing is", function()
  local dir = Util.join(base, "claim")
  T.assert_true(Fs.mkdir(dir))
  local ok, err = Fs.mkdir(dir)
  T.assert_eq(ok, false, "there already")
  T.assert_true(err and err:find("already exists", 1, true), err)
  T.assert_eq((Fs.mkdir(Util.join(base, "file.txt"))), false, "a file is there")
  T.assert_eq((Fs.mkdir(Util.join(base, "no", "parent"))), false, "no parent, and none is made")
  T.assert_eq(Fs.exists(Util.join(base, "no")), false)
end)

T.test("of several processes creating one directory at once, exactly one succeeds", function()
  for round = 1, 20 do
    local dir = Util.join(base, "race-" .. round)
    local handles = {}
    for i = 1, 6 do
      local argv, env = command("mkdir !A!", { A = dir }, { extensions = false })
      handles[i] = assert(Process.start(argv, { env = env, stdout = false, stderr = false }))
    end
    local won = 0
    for _, h in ipairs(handles) do
      local res = h:wait(10)
      if res and res.ok then
        won = won + 1
      end
    end
    T.assert_eq(won, 1, "round " .. round)
  end
end)

T.test("rmdir removes an empty directory, and nothing else", function()
  local dir = Util.join(base, "claim")
  write(Util.join(dir, "inside.txt"))
  local ok, err = Fs.rmdir(dir)
  T.assert_eq(ok, false, "not empty")
  T.assert_true(err and err:find("not empty", 1, true), err)
  os.remove(Util.join(dir, "inside.txt"))
  T.assert_true(Fs.rmdir(dir))
  T.assert_eq(Fs.exists(dir), false)

  local target, link = Util.join(base, "rmdir-target"), Util.join(base, "rmdir-link")
  Fs.mkdir_p(target)
  junction(target, link)
  T.assert_eq((Fs.rmdir(link)), false, "a link to a directory is left alone")
  T.assert_eq(Fs.is_symlink(link), true)
  T.assert_eq((Fs.rmdir(Util.join(base, "file.txt"))), false, "nor a file")
  T.assert_eq((Fs.rmdir(Util.join(base, "nothing"))), false)
end)

T.test("a listing names every entry and tells links apart", function()
  local dir = Util.join(base, "list")
  Fs.mkdir_p(Util.join(dir, "sub dir"))
  Fs.mkdir_p(Util.join(base, "list-target"))
  for _, name in ipairs({ "a.lua", "B.LUA", "c [x].txt", "naïve ñ 日本.lua", "amp&caret^.txt" }) do
    write(Util.join(dir, name))
  end
  junction(Util.join(base, "list-target"), Util.join(dir, "jn [odd] name"))
  junction(Util.join(base, "list-nowhere"), Util.join(dir, "dangling"))
  local have_symlinks = symlink(Util.join(dir, "a.lua"), Util.join(dir, "sym"), false)

  local got = names(Fs.list_dir(dir))
  local want = "B.LUA=file | a.lua=file | amp&caret^.txt=file | c [x].txt=file | dangling=link! | jn [odd] name=link | "
    .. "naïve ñ 日本.lua=file | sub dir=directory"
    .. (have_symlinks and " | sym=link" or "")
  T.assert_eq(got, want)

  local found = {}
  for _, path in ipairs(Fs.list_files(dir, "*.lua")) do
    found[#found + 1] = Util.basename(path)
  end
  T.assert_eq(
    table.concat(found, " | "),
    "B.LUA | a.lua | naïve ñ 日本.lua",
    "by pattern, in any letter case; no links"
  )
  T.assert_eq(#Fs.list_files(dir), have_symlinks and 5 or 5)
  T.assert_eq(#Fs.list_dir(Util.join(base, "nothing")), 0)

  -- `dir` takes more options from DIRCMD. One a user set for their own listings changes
  -- nothing here: `/B` alone would drop the link marks, `/S` list what is under each
  -- directory, `/L` change the names' case.
  local function shape(entries)
    local out = {}
    for _, e in ipairs(entries) do
      out[#out + 1] = e.name .. "=" .. e.type
    end
    table.sort(out)
    return table.concat(out, " | ")
  end
  local plain = shape(assert(Win.list(dir)))
  T.assert_true(plain:find("jn [odd] name=link", 1, true), plain)
  for _, dircmd in ipairs({ "/B", "/S /L", "/O:-N /X /Q /W" }) do
    local argv, env = command(Win.LIST, { A = dir .. "/" }, { unicode = true })
    env.DIRCMD = dircmd
    local res = assert(Process.exec(argv, { env = env, timeout = 10, text = false }))
    local entries, why = Win.entries(Win.utf8(res.stdout))
    T.assert_true(entries, "DIRCMD=" .. dircmd .. ": " .. tostring(why))
    T.assert_eq(shape(entries or {}), plain, "DIRCMD=" .. dircmd)
  end

  -- The listing's last line: a directory that was read, one that isn't there, and a file.
  local empty = Util.join(base, "list-empty")
  Fs.mkdir_p(empty)
  local entries, lerr = Win.list(empty)
  T.assert_eq(lerr, nil)
  T.assert_eq(#assert(entries), 0, "an empty directory is read, and has nothing")
  entries, lerr = Win.list(Util.join(base, "nothing"))
  T.assert_eq(lerr, nil, "no directory there is not a failure")
  T.assert_eq(#assert(entries), 0)
  T.assert_eq(#assert(Win.list(Util.join(dir, "a.lua"))), 0, "nor is a file")
  local found_entry, serr = Win.stat(Util.join(base, "nothing", "x"))
  T.assert_eq(found_entry, nil)
  T.assert_eq(serr, nil, "nothing there, and that is known")

  T.assert_eq(Fs.is_symlink(Util.join(dir, "jn [odd] name")), true)
  T.assert_eq(Fs.is_symlink(Util.join(dir, "JN [ODD] NAME")), true, "in any letter case")
  T.assert_eq(Fs.is_symlink(Util.join(dir, "dangling")), true, "also when its target is gone")
  T.assert_eq(Fs.exists(Util.join(dir, "dangling")), false)
  T.assert_eq(Fs.is_symlink(Util.join(dir, "sub dir")), false)
  T.assert_eq(Fs.is_symlink(Util.join(dir, "a.lua")), false)
  T.assert_eq(Fs.is_symlink(Util.join(dir, "nothing")), false)
end)

T.test("removing a tree leaves what its links point to", function()
  local outside = Util.join(base, "outside")
  Fs.mkdir_p(Util.join(outside, "kept dir"))
  write(Util.join(outside, "kept.txt"), "kept")

  local tree = Util.join(base, "tree")
  Fs.mkdir_p(Util.join(tree, "in", "deep"))
  write(Util.join(tree, "in", "deep", "f.txt"))
  write(Util.join(tree, "read-only.txt"))
  assert(Win.exec("attrib +r !A!", { A = Util.join(tree, "read-only.txt") }))
  junction(outside, Util.join(tree, "in", "link out"))
  local ok, err = Fs.rm_rf(tree)
  T.assert_true(ok, err)
  T.assert_eq(Fs.exists(tree), false)
  T.assert_eq(read(Util.join(outside, "kept.txt")), "kept", "the link inside the tree wasn't followed")
  T.assert_eq(Fs.is_dir(Util.join(outside, "kept dir")), true)

  local link = Util.join(base, "link to outside")
  junction(outside, link)
  T.assert_true(Fs.rm_rf(link))
  T.assert_eq(Fs.is_symlink(link), false, "the link is gone")
  T.assert_eq(read(Util.join(outside, "kept.txt")), "kept", "and its target is whole")

  local gone = Util.join(base, "dangling link")
  junction(Util.join(base, "never there"), gone)
  T.assert_true(Fs.rm_rf(gone), "a link to nothing is removed too")
  T.assert_eq(Fs.is_symlink(gone), false)

  write(Util.join(base, "one file.txt"))
  T.assert_true(Fs.rm_rf(Util.join(base, "one file.txt")))
  T.assert_eq(Fs.exists(Util.join(base, "one file.txt")), false)
  T.assert_true(Fs.rm_rf(Util.join(base, "nothing")), "nothing there is fine")

  -- Single files git leaves behind: read-only (its objects), hidden, system.
  for name, attrs in pairs({ ["read-only file.txt"] = "+r", ["hidden system file.txt"] = "+h +s" }) do
    local path = Util.join(base, name)
    write(path)
    assert(Win.exec("attrib " .. attrs .. " !A!", { A = path }))
    local rok, rerr = Fs.rm_rf(path)
    T.assert_true(rok, rerr)
    T.assert_eq(Win.stat(path), nil, name .. " is gone")
  end
  local target = Util.join(outside, "kept.txt")
  if symlink(target, Util.join(base, "file link"), false) then
    T.assert_true(Fs.rm_rf(Util.join(base, "file link")))
    T.assert_eq(Win.stat(Util.join(base, "file link")), nil)
    T.assert_eq(read(target), "kept", "a link to a file: the link alone")
  end
end)

T.test("a stray whose name ends in a dot never costs the plugin beside it anything", function()
  local root = Util.join(base, "dots")
  local plugin = Util.join(root, "demo.rex")
  Fs.mkdir_p(plugin)
  write(Util.join(plugin, "kept.txt"), "kept")
  -- Only a path Windows takes as it is (`\\?\`) makes such a name.
  local dotted = { values = { D = '"\\\\?\\' .. Platform.native(root) .. '\\demo.rex."' } }
  local argv, env = command("mkdir !D!", nil, dotted)
  local made = Process.exec(argv, { env = env, timeout = 10 })
  T.assert_true(made and made.ok, made and made.stderr)
  T.assert_eq(#assert(Win.list(root)), 2, "both are there")

  clutch.setup({ { "owner/demo.rex" } }, {
    root = root,
    config_dir = Util.join(base, "dots config"),
    lockfile = Util.join(base, "dots config", "clutch-lock.json"),
    state_dir = Util.join(base, "dots state"),
    git = { filter = false },
    actions = { enabled = false },
    install = { missing = false },
  })
  local cleaned = clutch.clean()
  T.assert_eq(read(Util.join(plugin, "kept.txt")), "kept", "Clean leaves the configured plugin whole")
  T.assert_eq(#cleaned.removed, 0)
  T.assert_eq(#cleaned.failed, 0)

  for _, remove in ipairs({ Fs.rm_rf, Fs.rmdir }) do
    local ok, err = remove(Util.join(root, "demo.rex."))
    T.assert_eq(ok, false)
    T.assert_true(err and err:find("as another one", 1, true), tostring(err))
  end
  T.assert_eq(read(Util.join(plugin, "kept.txt")), "kept")
  -- Removing it by its exact name, as whoever made it would.
  argv, env = command("rmdir !D!", nil, dotted)
  Process.exec(argv, { env = env, timeout = 10 })
end)

T.test("what takes a file's place after the look loses nothing inside it", function()
  local outside = Util.join(base, "swap outside")
  Fs.mkdir_p(outside)
  write(Util.join(outside, "kept.txt"), "kept")

  --- `Fs.rm_rf(path)` whose first look says a file is there, whatever is.
  local function remove_as_file(path)
    local stat, looks = Win.stat, 0
    ---@diagnostic disable-next-line: duplicate-set-field -- the first look only; put back below
    Win.stat = function(p)
      looks = looks + 1
      if looks == 1 then
        return { name = Util.basename(path), type = "file", dir = false }, nil
      end
      return stat(p)
    end
    -- The native helper looks for itself, at what it has open.
    local ok, err = require("helpers.native").without(function()
      return Fs.rm_rf(path)
    end)
    Win.stat = stat
    return ok, err
  end

  -- A directory with a file in it: `del` would have emptied it.
  local dir = Util.join(base, "was a file")
  Fs.mkdir_p(dir)
  write(Util.join(dir, "theirs.txt"), "theirs")
  local ok, err = remove_as_file(dir)
  T.assert_eq(ok, false, "it stays")
  T.assert_true(err and err:find("Failed to remove", 1, true), tostring(err))
  T.assert_eq(read(Util.join(dir, "theirs.txt")), "theirs", "with what is in it")

  -- A junction: the link goes, and nothing behind it.
  local link = Util.join(base, "was a file too")
  junction(outside, link)
  ok, err = remove_as_file(link)
  T.assert_true(ok, err)
  T.assert_eq(Win.stat(link), nil)
  T.assert_eq(read(Util.join(outside, "kept.txt")), "kept")
end)

T.test("rename_noreplace moves a directory and never replaces anything", function()
  local src = Util.join(base, ".staging-x")
  Fs.mkdir_p(src)
  write(Util.join(src, "payload.txt"), "payload")

  local taken = Util.join(base, "taken dir")
  Fs.mkdir_p(taken)
  local ok, err = Fs.rename_noreplace(src, taken)
  T.assert_eq(ok, false, "an empty directory is there")
  T.assert_true(err and err:find("already exists", 1, true), err)
  write(Util.join(base, "taken file"))
  T.assert_eq((Fs.rename_noreplace(src, Util.join(base, "taken file"))), false, "a file is there")
  junction(Util.join(base, "never there"), Util.join(base, "taken link"))
  T.assert_eq((Fs.rename_noreplace(src, Util.join(base, "taken link"))), false, "a link to nothing is there")
  T.assert_eq(read(Util.join(src, "payload.txt")), "payload", "the source is where it was")
  T.assert_eq(Fs.is_dir(taken), true)
  T.assert_eq(Fs.is_file(Util.join(base, "taken file")), true)

  local dest = Util.join(base, "plugin & name")
  ok, err = Fs.rename_noreplace(src, dest)
  T.assert_true(ok, err)
  T.assert_eq(read(Util.join(dest, "payload.txt")), "payload")
  T.assert_eq(Fs.exists(src), false)
  ok, err = Fs.rename_noreplace(src, Util.join(base, "elsewhere"))
  T.assert_eq(ok, false, "nothing to move")
  T.assert_true(err and err:find("Could not move", 1, true), err)
end)

T.test("swap_dir replaces a directory and removes the old one", function()
  local from, to, aside = Util.join(base, "swap new"), Util.join(base, "swap live"), Util.join(base, ".old-swap")
  Fs.mkdir_p(from)
  Fs.mkdir_p(to)
  write(Util.join(from, "v.txt"), "new")
  write(Util.join(to, "v.txt"), "old")
  local ok, err = Fs.swap_dir(from, to, aside)
  T.assert_true(ok, err)
  T.assert_eq(read(Util.join(to, "v.txt")), "new")
  T.assert_eq(Fs.exists(from), false)
  T.assert_eq(Fs.exists(aside), false)
end)

T.test("a file is replaced even while another program reads it for a moment", function()
  local path = Util.join(base, "state file.json")
  write(path, "one")
  T.assert_true(Fs.write_file(path, "two"))
  T.assert_eq(read(path), "two")

  -- A reader that holds the file for about a third of a second (`ping` waits that long for an
  -- address that never answers), and says so in `ready` once it has the file.
  local ready = Util.join(base, "reader ready")
  local function reader()
    os.remove(ready)
    local argv, env = command("9<!A! ( echo ready>!B!& ping -n 1 -w 300 192.0.2.1 >nul )", { A = path, B = ready })
    local h = assert(Process.start(argv, { env = env, stdout = false, stderr = false }))
    local stop = os.clock() + 5
    while read(ready) == nil and os.clock() < stop do
      Win.pause(0.01)
    end
    T.assert_true(read(ready) ~= nil, "the reader has the file open")
    return h
  end
  local tries = Fs.RENAME_TRIES
  local h = reader()
  Fs.RENAME_TRIES = 0
  local held = not Fs.write_file(path, "three")
  Fs.RENAME_TRIES = tries
  h:wait(5)
  if not held then
    -- The reader had the file, so this is the system's doing, not a reader that came too late.
    io.stderr:write("  SKIP  (this Windows lets a file be replaced while it is read)\n")
    return
  end
  T.assert_eq(read(path), "two", "one try fails while the reader has the file")
  h = reader()
  local ok, err = Fs.write_file(path, "four")
  h:wait(5)
  T.assert_true(ok, err)
  T.assert_eq(read(path), "four", "trying again for a moment gets through")
end)

T.test("a move that is tried again stops once the lock is lost", function()
  Config.setup({ root = Util.join(base, "fence root") })
  Oplock.set_helpers(nil)
  local src = Util.join(base, ".staging-fence")
  local dest = Util.join(base, "fenced plugin")
  Fs.mkdir_p(src)
  write(Util.join(src, "held.txt"), "held")
  local ok, err = Oplock.acquire()
  T.assert_true(ok, err)
  local hold = assert(Oplock.current())

  -- A program has a file under the directory open, so the first rename fails.
  local ready = Util.join(base, "fence ready")
  local argv, env =
    command("9<!A! ( echo ready>!B!& ping -n 1 -w 1000 192.0.2.1 >nul )", { A = Util.join(src, "held.txt"), B = ready })
  local h = assert(Process.start(argv, { env = env, stdout = false, stderr = false }))
  local stop = os.clock() + 5
  while read(ready) == nil and os.clock() < stop do
    Win.pause(0.01)
  end
  T.assert_true(read(ready) ~= nil, "the reader has the file open")

  -- This run's own lock helper ends during the wait before the second try.
  local checks = 0
  local went, why = pcall(Fs.rename_noreplace, src, dest, function()
    checks = checks + 1
    if checks == 1 then
      hold.holder.close()
      local gone = os.clock() + 5
      while hold.holder.running() ~= false and os.clock() < gone do
        Win.pause(0.01)
      end
    end
    Oplock.ensure()
  end)
  h:wait(5)
  Oplock.release()
  if checks == 0 then
    io.stderr:write("  SKIP  (this Windows renames a directory while a file under it is open)\n")
    return
  end
  T.assert_eq(went, false, "the move stops")
  T.assert_true(tostring(why):find(Oplock.LOST, 1, true), tostring(why))
  T.assert_eq(read(Util.join(src, "held.txt")), "held", "nothing was moved")
  T.assert_eq(Fs.exists(dest), false)
  ok, err = Oplock.acquire()
  T.assert_true(ok, err)
  Oplock.release()
end)

T.test("SHA-256 comes from certutil, also for an empty file", function()
  write(Util.join(base, "abc ñ.txt"), "abc")
  write(Util.join(base, "empty.txt"), "")
  T.assert_eq(
    Shell.sha256(Util.join(base, "abc ñ.txt")),
    "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
  )
  T.assert_eq(
    Shell.sha256(Util.join(base, "empty.txt")),
    "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
  )
  T.assert_eq(Shell.sha256(Util.join(base, "nothing")), nil)
  T.assert_eq(Shell.sha256(base), nil, "a directory has no digest")
end)

T.test("the operation lock is held by one process at a time and freed when its holder ends", function()
  local root = Util.join(base, "lock root")
  Config.setup({ root = root })
  Oplock.set_helpers({}) -- no native one: `cmd` is always there
  T.assert_eq(assert(Oplock.helper()).name, "cmd")
  T.assert_eq((Oplock.held()), false, "no lock file yet")

  local ok, err = Oplock.acquire()
  T.assert_true(ok, err)
  T.assert_eq(Oplock.ensure(), true)
  local recorded = read(Oplock.path())
  T.assert_true(
    recorded and recorded:match("^%d+%-%d+%-%d+ 0%s*$"),
    "the holder wrote its line: " .. tostring(recorded)
  )

  local probe = assert(Win.exec(Win.PROBE, { A = Oplock.path() }))
  T.assert_eq(probe.code, 75, "a probe finds it held")
  local second = assert(Win.exec(Win.HOLD, { A = Oplock.path() }, { values = { ID = "other" }, stdin = "" }))
  T.assert_eq(second.code, 75)
  T.assert_eq(Util.trim(second.stdout), "busy", "a second holder is refused")
  T.assert_eq(read(Oplock.path()), recorded, "and leaves the file alone")
  T.assert_eq(Oplock.ensure(), true, "the lock is still ours")

  Oplock.release()
  probe = assert(Win.exec(Win.PROBE, { A = Oplock.path() }))
  T.assert_eq(probe.code, 0, "free once released")
  T.assert_eq((Oplock.held()), false)
  T.assert_eq(read(Oplock.path()), recorded, "the free probe never truncates the lock")

  -- Another process holds it: this one is told it is busy, and is free again when that one dies.
  local argv, env = command(Win.HOLD, { A = Oplock.path() }, { values = { ID = "9-9-9" } })
  local buf = ""
  local holder = assert(rex.exec.start(argv, {
    stdin = true,
    env = env,
    stdout = function(data)
      buf = buf .. data
    end,
  }))
  local stop = os.clock() + 5
  while not buf:find("\n", 1, true) and os.clock() < stop do
    holder:wait(0.02)
  end
  T.assert_eq(Util.trim(buf), "ok 0")
  T.assert_eq((Oplock.held()), true)
  T.assert_eq(Util.trim(assert(read(Oplock.path()))), "9-9-9 0", "the busy probe leaves the holder alone")
  ok, err = Oplock.acquire()
  T.assert_eq(ok, false)
  T.assert_true(err and err:find("Another clutch.rex operation is running", 1, true), err)
  holder:kill("SIGKILL")
  holder:wait(5)
  T.assert_eq((Oplock.held()), false, "a killed holder leaves nothing to clean up")
  ok, err = Oplock.acquire()
  T.assert_true(ok, err)
  Oplock.release()
end)

T.test("a background run's command line carries every argument whole", function()
  local cli = assert(Process.find_rex_cli(), "the rex CLI")
  local log, exitf = Util.join(base, "out & put.log"), Util.join(base, "exit")
  local script = Util.join(base, "args & more.lua")
  write(
    script,
    "local keys = {}\nfor k in pairs(rex.args) do keys[#keys + 1] = k end\ntable.sort(keys)\n"
      .. 'for _, k in ipairs(keys) do print(k .. "=[" .. tostring(rex.args[k]) .. "]") end\nrex.stop(7)\n'
  )
  local argv, env = Win.job({
    cli,
    "--autostart=false",
    "do",
    script,
    "a=x y & z 100% ^caret !bang!",
    "b=C:\\dir one\\",
    'c=say "hi" \\" end\\',
  }, log, exitf)
  assert(argv and type(env) == "table", tostring(env))
  local res = assert(Process.exec(argv, { env = env, timeout = 30 }))
  T.assert_eq(res.code, 0)
  T.assert_eq(
    (read(log) or ""):gsub("\r", ""),
    'a=[x y & z 100% ^caret !bang!]\nb=[C:\\dir one\\]\nc=[say "hi" \\" end\\]\n'
  )
  T.assert_eq(Util.trim(read(exitf) or ""), "7", "and the run's exit status is recorded")
end)

T.test("a string build step runs in Git's sh, with its tools on PATH", function()
  local dir = Util.join(base, "built plugin")
  Fs.mkdir_p(dir)
  write(Util.join(dir, "src.txt"), "source")
  Config.setup({ root = Util.join(base, "lock root") })
  local ok, err = Manage.build_plugin({
    name = "built",
    dir = dir,
    build = 'ls > listed.txt && cp src.txt "copy of it.txt" && printf "%s" "$REX_PLUGIN_DIR" > where.txt',
  })
  T.assert_true(ok, err)
  T.assert_eq(read(Util.join(dir, "copy of it.txt")), "source")
  T.assert_true((read(Util.join(dir, "listed.txt")) or ""):find("src.txt", 1, true), "ls ran")
  T.assert_eq(read(Util.join(dir, "where.txt")), dir)

  ok, err = Manage.build_plugin({ name = "built", dir = dir, build = "exit 3" })
  T.assert_eq(ok, false)
  T.assert_true(err and err:find("exit status 3", 1, true), err)
end)

T.test("git and the rex CLI are found", function()
  Process.clear_cache()
  local git = assert(Process.find_git(), "git")
  T.assert_true(git:lower():match("git%.exe$"), git)
  local cli = assert(Process.find_rex_cli(), "rex")
  T.assert_true(cli:lower():match("rex%.exe$"), cli)
end)

T.finish()
