-- Paths longer than 260 characters and plugin roots on a network share, on a real Windows: what
-- the `cmd` commands can't see is an error and never "nothing there", and install, update,
-- restore, and clean work or fail without losing anything. Skipped everywhere else. The share is
-- this machine's own `C$`, and those tests are skipped where it can't be written.
--
--   rex do tests\win_long_paths_spec.lua        (on Windows, against a scratch Rex server)

local script_path = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("\\", "/")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Oplock = require("clutch.manage.oplock")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local Win = require("clutch.core.win")
local clutch = require("clutch")
-- What is tested here are the `cmd` lines, which the native helper replaces.
require("helpers.native").off()

io.stderr:write("Running clutch.rex Windows long path tests in " .. _VERSION .. "...\n")

if not Platform.windows then
  io.stderr:write("  SKIP  Windows long path tests: this isn't Windows\n")
  return
end

local TestGit = require("helpers.git")
local T = require("helpers.build").new("win_long")

local LONG_PATHS = "[core]\n\tlongpaths = true\n"
local SAFE = "[safe]\n\tdirectory = *\n"

--- `path` with the prefix that lets the fixtures' own `cmd` commands use any length.
---@param path string
---@return string
local function raw(path)
  local native = Platform.native(path)
  return native:sub(1, 2) == "\\\\" and "\\\\?\\UNC" .. native:sub(2) or "\\\\?\\" .. native
end

---@param path string
local function mkdir(path)
  if Platform.kind(path) == "directory" then
    return
  end
  mkdir(Util.dirname(path))
  local res = assert(Win.exec("mkdir !A!", nil, { values = { A = '"' .. raw(path) .. '"' } }))
  assert(res.ok, "mkdir failed for " .. path .. ": " .. res.stderr)
end

--- How long Windows says the path is, which counts UTF-16 units: one for a character of up to
--- three bytes in UTF-8, two for a longer one. The user's name may put some of them in `T.tmp`.
---@param path string
---@return integer
local function units(path)
  local _, characters = path:gsub("[^\128-\191]", "")
  local _, long = path:gsub("[\240-\247]", "")
  return characters + long
end

--- `dir` with names added until the path is `length` units long.
---@param dir string
---@param length integer
---@return string
local function reach(dir, length)
  while length - units(dir) > 200 do
    dir = dir .. "/" .. ("p"):rep(99)
  end
  return dir .. "/" .. ("p"):rep(length - units(dir) - 1)
end

--- Run `fn` with `text` as the user's Git config, and no other.
---@param text string
---@param fn fun()
local function with_git_config(text, fn)
  local path = Util.join(T.tmp, "gitconfig-" .. #text)
  assert(Fs.write_file(path, text))
  local was, backend = Process._backend, {}
  -- Clones and fetches go through `start`, and every other command through `exec`.
  for _, how in ipairs({ "exec", "start" }) do
    backend[how] = function(argv, opts)
      local same = {}
      for k, v in pairs(opts or {}) do
        same[k] = v
      end
      same.env = Util.tbl_deep_extend("force", { GIT_CONFIG_NOSYSTEM = "1", GIT_CONFIG_GLOBAL = path }, same.env or {})
      Process._backend = was
      local res, err = Process[how](argv, same)
      Process._backend = backend
      return res, err
    end
  end
  Process._backend = backend
  local ok, err = pcall(fn)
  Process._backend = was
  if not ok then
    error(err, 0)
  end
end

local PART = ("d"):rep(40)
local DEEP = { "lua", "long", PART, PART, PART, PART, PART, "leaf.lua" }

--- The files of one commit of the plugin: `long` gives back what its leaf says, which is at the
--- end of a path of more than 200 characters when `deep`.
---@param text string
---@param deep boolean
---@return table<string, string>
local function files(text, deep)
  local leaf = deep and table.concat(DEEP, "/") or "lua/long/leaf.lua"
  local module = leaf:gsub("^lua/", ""):gsub("%.lua$", ""):gsub("/", ".")
  return {
    [leaf] = "return '" .. text .. "'\n",
    ["lua/long/init.lua"] = "local M = {}\nfunction M.setup() _G.__long = require('" .. module .. "') end\nreturn M\n",
  }
end

--- A managed root under `base`, with a file beside it that nothing may touch.
---@param base string
---@param url string
local function managed(base, url)
  mkdir(base)
  local opts = T.options(base)
  local spec = { { url = url, name = "long", opts = {} } }
  assert(Fs.write_file(Util.join(base, "sentinel.txt"), "keep"))
  local M = { dir = Util.join(opts.root, "long"), opts = opts }
  --- Load the config as Rex would, and say what the plugin's `setup()` found.
  function M.load(with)
    for name in pairs(package.loaded) do
      if name:sub(1, 5) == "long." then
        package.loaded[name] = nil
      end
    end
    T.load(with or spec, opts, { "long" })
    return rawget(_G, "__long")
  end
  function M.pin()
    local lock = Util.json_decode(Fs.read_file(opts.lockfile) or "{}") or {}
    return lock.long and lock.long.commit
  end
  --- What the root holds, by the names in it.
  function M.root()
    local names = {}
    for _, entry in ipairs(assert(Win.list(opts.root))) do
      if entry.name ~= Util.basename(Oplock.path()) then
        names[#names + 1] = entry.name
      end
    end
    return table.concat(names, " ")
  end
  function M.sentinel()
    return Fs.read_file(Util.join(base, "sentinel.txt"))
  end
  M.load()
  return M
end

--- Install, update, restore, and clean one plugin under `base`.
---@param label string
---@param base string
---@param deep boolean
local function lifecycle(label, base, deep)
  local repo = Util.join(T.tmp, "remote " .. label .. ".git")
  local one = TestGit.import(repo, { { files = files("one", deep), message = "one" } })[1]
  local M = managed(base, "file:///" .. repo)
  if deep then
    T.assert_true(units(Util.join(M.dir, table.concat(DEEP, "/"))) > 260, "a path past the limit")
  end

  local res = clutch.install()
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(Git.head_commit(M.dir), one)
  T.assert_eq(M.pin(), one)
  T.assert_eq(M.load(), "one", "the plugin loads")
  T.assert_eq(Git.info(M.dir).dirty, false)
  local pinned = assert(Fs.read_file(M.opts.lockfile))

  local two = TestGit.import(repo, { { files = files("two", deep), message = "two" } })[1]
  res = clutch.update()
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(Git.head_commit(M.dir), two)
  T.assert_eq(M.pin(), two)
  T.assert_eq(M.load(), "two")

  assert(Fs.write_file(M.opts.lockfile, pinned))
  res = clutch.restore()
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(Git.head_commit(M.dir), one)
  T.assert_eq(M.load(), "one")

  M.load({})
  res = clutch.clean()
  T.assert_eq(#(res.failed or {}), 0, Util.inspect(res))
  T.assert_eq(M.root(), "", "clean removed the checkout")
  T.assert_eq(M.sentinel(), "keep")
end

--- An open file under an existing checkout makes Windows refuse to move it.
---@param base string
---@param deep boolean
local function failed_moves(base, deep)
  local from, to, aside = Util.join(base, "new"), Util.join(base, "live"), Util.join(base, ".old-live")
  local rel = deep and table.concat(DEEP, "/") or "lua/long/leaf.lua"
  for dir, text in pairs({ [from] = "new", [to] = "live" }) do
    mkdir(Util.dirname(Util.join(dir, rel)))
    assert(Fs.write_file(Util.join(dir, rel), text))
  end
  local function whole(what)
    T.assert_eq(Fs.read_file(Util.join(to, rel)), "live", what .. ": the existing checkout is kept")
    T.assert_eq(Fs.read_file(Util.join(from, rel)), "new", what .. ": and so is the new one")
    T.assert_eq(Fs.present(Util.join(aside, rel)), false, what .. ": nothing is left aside")
  end

  T.assert_eq((Fs.rename_noreplace(from, to)), false)
  whole("a destination that is taken")

  local tries = Fs.RENAME_TRIES
  Fs.RENAME_TRIES = 0
  for what, held in pairs({ ["the old one is in use"] = to, ["the new one is in use"] = from }) do
    local f = assert(io.open(Util.join(held, rel), "rb"))
    local ok, err = Fs.swap_dir(from, to, aside)
    f:close()
    if ok then
      Fs.RENAME_TRIES = tries
      error("Windows moved a directory while a file under it was open", 0)
    end
    T.assert_true(type(err) == "string", what)
    whole(what)
  end
  Fs.RENAME_TRIES = tries

  local ok, err = Fs.swap_dir(from, to, aside)
  T.assert_true(ok, err)
  T.assert_eq(Fs.read_file(Util.join(to, rel)), "new")
  T.assert_eq(Fs.exists(aside), false)
end

T.test("a directory past cmd's limit is never read as empty or taken for removed", function()
  local parent = reach(T.tmp, 240)
  for _, length in ipairs({ 258, 259, 260, 300 }) do
    local dir = parent .. "/" .. ("n"):rep(length - units(parent) - 1)
    T.assert_eq(units(dir), length)
    mkdir(dir)
    local file = Util.join(dir, "kept.txt")
    assert(Fs.write_file(file, "kept"))
    local entries, err = Win.list(dir)
    T.assert_eq(entries, nil, length .. ": it holds a file")
    T.assert_true(err and err:find("Could not list", 1, true), tostring(err))
    for name, remove in pairs({ rmdir = Win.rmdir, rm_rf = Fs.rm_rf }) do
      local ok, rerr = remove(dir)
      T.assert_eq(ok, false, length .. ": " .. name .. " doesn't claim it is gone")
      T.assert_true(rerr and rerr:find("Failed to remove", 1, true), tostring(rerr))
    end
    T.assert_eq(Fs.read_file(file), "kept")
    -- `os.remove` has no such limit.
    T.assert_true(Fs.write_file(file, "again"))
    T.assert_true(os.remove(file))
    T.assert_eq(Fs.exists(file), false)
  end
end)

T.test("a directory that can be named is removed with files past the limit in it", function()
  local tree = Util.join(T.tmp, "deep tree")
  local file = Util.join(reach(tree, 300), "f.txt")
  mkdir(Util.dirname(file))
  assert(Fs.write_file(file, "x"))
  local ok, err = Fs.rm_rf(tree)
  T.assert_true(ok, err)
  T.assert_eq(Platform.kind(tree), nil)
  T.assert_eq(Fs.present(file), false)
end)

T.test("a root too long for the operation lock says so, and nothing in it changes", function()
  local opts = T.options(Util.join(T.tmp, "long root"))
  -- The lock file's own path is then 260 characters, one more than `cmd` opens.
  opts.root = reach(T.tmp, 260 - #"/.oplock")
  mkdir(Util.join(opts.root, "stray"))
  assert(Fs.write_file(Util.join(opts.root, "stray", "kept.txt"), "kept"))
  T.load({}, opts, {})
  T.assert_eq(units(Oplock.path()), 260)
  local ok, err
  -- With no lock file yet, and with one that was left when the root had a shorter name.
  for _, label in ipairs({ "no lock file", "a free lock file" }) do
    ok, err = Oplock.acquire()
    T.assert_eq(ok, false, label)
    T.assert_true(err and err:find("Could not take the operation lock", 1, true), label .. ": " .. tostring(err))
    T.assert_true(err and err:find("may be too long", 1, true), label .. ": " .. tostring(err))
    assert(Fs.write_file(Oplock.path(), "9-9-9 0\n"))
  end
  T.assert_true(clutch.clean().busy, "clean does nothing without the lock")
  T.assert_eq(Fs.read_file(Util.join(opts.root, "stray", "kept.txt")), "kept")

  -- One character less works, in a directory that is there (`mkdir` stops at 247).
  opts.root = Util.dirname(opts.root) .. "/" .. Util.basename(opts.root):sub(2)
  mkdir(opts.root)
  T.load({}, opts, {})
  T.assert_eq(units(Oplock.path()), 259)
  ok, err = Oplock.acquire()
  T.assert_true(ok, err)
  Oplock.release()
end)

T.test("a share that isn't there is an error, not an empty root or a held lock", function()
  local share = "//localhost/clutch-no-such-share/plugins"
  local entries, err = Win.list(share)
  T.assert_eq(entries, nil)
  T.assert_true(err and err:find("Could not list", 1, true), tostring(err))
  T.assert_eq((Win.remove(Util.join(share, "a.rex"))), false)
  local opts = T.options(Util.join(T.tmp, "no share"), { root = share })
  T.load({}, opts, {})
  local ok, why = Oplock.acquire()
  T.assert_eq(ok, false)
  T.assert_true(why and why:find("Could not take the operation lock", 1, true), tostring(why))
end)

T.test("files past the limit go through install, update, restore, and clean", function()
  with_git_config(LONG_PATHS, function()
    lifecycle("deep", Util.join(T.tmp, "deep"), true)
  end)
end)

T.test("a failed move keeps a checkout that holds files past the limit", function()
  failed_moves(Util.join(T.tmp, "deep moves"), true)
end)

T.test("without core.longpaths a checkout that needs it fails and costs nothing", function()
  local repo = Util.join(T.tmp, "remote refused.git")
  with_git_config("", function()
    -- An update that adds the file: the old commit stays, and Restore puts its files back.
    local one = TestGit.import(repo, { { files = files("one", false), message = "one" } })[1]
    local M = managed(Util.join(T.tmp, "refused update"), "file:///" .. repo)
    T.assert_eq(#clutch.install().failed, 0)
    local pinned = Fs.read_file(M.opts.lockfile)
    TestGit.import(repo, { { files = files("two", true), message = "two" } })
    local res = clutch.update()
    T.assert_eq(#res.failed, 1, Util.inspect(res))
    T.assert_true(res.failed[1].error:find("Filename too long", 1, true), res.failed[1].error)
    T.assert_eq(Git.head_commit(M.dir), one)
    T.assert_eq(Fs.read_file(M.opts.lockfile), pinned, "the pin is the old one")
    T.assert_eq(#clutch.restore().failed, 0)
    T.assert_eq(M.load(), "one")
    T.assert_eq(M.sentinel(), "keep")

    -- Git may write another file before it fails. Only a forced Restore replaces what is in it.
    local three = files("three", true)
    three["lua/long/a.lua"] = "return 'three'\n"
    repo = Util.join(T.tmp, "remote changed.git")
    local before = files("one", false)
    before["lua/long/a.lua"] = "return 'one'\n"
    TestGit.import(repo, { { files = before, message = "one" } })
    M = managed(Util.join(T.tmp, "changed update"), "file:///" .. repo)
    T.assert_eq(#clutch.install().failed, 0)
    TestGit.import(repo, { { files = three, message = "three" } })
    T.assert_eq(#clutch.update().failed, 1)
    res = clutch.restore()
    T.assert_eq(#res.failed, 1, Util.inspect(res))
    T.assert_eq(Fs.read_file(Util.join(M.dir, "lua/long/a.lua")), "return 'three'\n")
    T.assert_eq(#clutch.restore({ force = true }).failed, 0)
    T.assert_eq(Fs.read_file(Util.join(M.dir, "lua/long/a.lua")), "return 'one'\n")
    T.assert_eq(M.load(), "one")

    repo = Util.join(T.tmp, "remote refused.git")
    M = managed(Util.join(T.tmp, "refused install"), "file:///" .. repo)
    res = clutch.install()
    T.assert_eq(#res.failed, 1, Util.inspect(res))
    T.assert_true(res.failed[1].error:find("Filename too long", 1, true), res.failed[1].error)
    T.assert_eq(M.root(), "", "no checkout and no staging directory")
    T.assert_eq(M.pin(), nil)
    T.assert_eq(M.sentinel(), "keep")
  end)
end)

-- `C:/x` as `//localhost/C$/x`, which an administrator can write.
local shared = T.tmp:gsub("^(%a):", "//localhost/%1$")
--- Whether this user can write there, asked without what these tests are about.
local function writable()
  local f = shared ~= T.tmp and io.open(shared .. "/writable.txt", "wb")
  if not f then
    return false
  end
  local wrote = f:write("x")
  return f:close() and wrote and true or false
end
if not writable() then
  io.stderr:write("  SKIP  a plugin root on a share: can't write " .. shared .. "\n")
else
  T.test("names on a share come back as they are, and only what is named is removed", function()
    local dir = Util.join(shared, "names", "a & b (c) 100% %TEMP% ^ !x! é")
    local ok, err = Fs.mkdir_p(Util.join(dir, "sub 日本"))
    T.assert_true(ok, err)
    assert(Fs.write_file(Util.join(dir, "file ñ [x].txt"), "x"))
    assert(Fs.write_file(Util.join(dir, "sub 日本", "in.txt"), "in"))
    local names = {}
    for _, entry in ipairs(Fs.list_dir(dir)) do
      names[#names + 1] = entry.name .. "=" .. entry.type
    end
    T.assert_eq(table.concat(names, " | "), "file ñ [x].txt=file | sub 日本=directory")
    T.assert_eq(Fs.read_file(Util.join(T.tmp, dir:sub(#shared + 2), "sub 日本", "in.txt")), "in", "the same files")

    T.assert_eq((Fs.mkdir(dir)), false, "there already")
    T.assert_eq((Fs.mkdir_p(Util.join(dir, "file ñ [x].txt"))), false, "a file is in the way")
    T.assert_eq((Fs.rmdir(Util.join(dir, "sub 日本"))), false, "not empty")
    ok, err = Fs.rm_rf(Util.join(dir, "file ñ [x].txt"))
    T.assert_true(ok, err)
    T.assert_eq(#Fs.list_dir(dir), 1)
    ok, err = Fs.rm_rf(Util.join(dir, "sub 日本"))
    T.assert_true(ok, err)
    T.assert_eq(#Fs.list_dir(dir), 0)
    T.assert_true(Fs.rmdir(dir))
    T.assert_eq(Fs.exists(dir), false)
  end)

  T.test("a root on a share goes through install, update, restore, and clean", function()
    with_git_config(SAFE, function()
      lifecycle("share", Util.join(shared, "on share"), false)
    end)
    with_git_config(SAFE .. LONG_PATHS, function()
      lifecycle("deep share", Util.join(shared, "deep on share"), true)
    end)
  end)

  T.test("a failed move keeps the checkout on a share", function()
    failed_moves(Util.join(shared, "share moves"), false)
  end)

  T.test("the operation lock on a share is held by one at a time, under either name", function()
    local root = Util.join(T.tmp, "shared lock")
    Config.setup({ root = Util.join(shared, "shared lock") })
    local ok, err = Oplock.acquire()
    T.assert_true(ok, err)
    for _, path in ipairs({ Oplock.path(), Util.join(root, Util.basename(Oplock.path())) }) do
      local second = assert(Win.exec(Win.HOLD, { A = path }, { values = { ID = "other" }, stdin = "" }))
      T.assert_eq(Util.trim(second.stdout), "busy", path)
    end
    T.assert_eq(Oplock.ensure(), true)
    Oplock.release()
    T.assert_eq((Oplock.held()), false)
  end)

  T.test("an install that Git won't read again is refused, with the setting that allows it", function()
    local repo = Util.join(T.tmp, "remote unsafe.git")
    TestGit.import(repo, { { files = files("one", false), message = "one" } })
    with_git_config("", function()
      -- Git itself says whether it takes this share's files for the user's own.
      local own = shared .. "/own"
      mkdir(own)
      local git = assert(Process.find_git())
      assert(assert(Process.exec({ git, "init", "-q", own })).ok)
      if assert(Process.exec({ git, "-C", own, "status" })).ok then
        io.stderr:write("  SKIP  (Git takes this share's files for the user's own)\n")
        return
      end
      local M = managed(Util.join(shared, "unsafe"), "file:///" .. repo)
      local res = clutch.install()
      T.assert_eq(#res.failed, 1, Util.inspect(res))
      T.assert_true(
        res.failed[1].error:find("Add " .. M.opts.root .. "/* to safe.directory", 1, true),
        res.failed[1].error
      )
      T.assert_eq(M.root(), "", "no checkout and no staging directory")
      T.assert_eq(M.pin(), nil)
      T.assert_eq(M.sentinel(), "keep")

      with_git_config("[safe]\n\tdirectory = " .. M.opts.root .. "/*\n", function()
        res = clutch.install()
        T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
        T.assert_eq(M.load(), "one")
      end)

      -- Without the setting again, nothing about the installed plugin changes.
      local pinned = Fs.read_file(M.opts.lockfile)
      res = clutch.update()
      T.assert_eq(#res.failed, 1, Util.inspect(res))
      T.assert_true(res.failed[1].error:find("dubious ownership", 1, true), res.failed[1].error)
      T.assert_eq(M.load(), "one")
      T.assert_eq(Fs.read_file(M.opts.lockfile), pinned)
    end)
  end)
end

T.finish()
