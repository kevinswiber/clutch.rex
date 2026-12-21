-- Rex 1.1 can say itself what is at a path and what is in a directory (`rex.fs`), so on macOS and
-- Linux `Fs` asks it before the native helper and before `test` and `find` (docs/decisions.md 50).
-- The answers have to stay the same. The first test builds a tree with everything that could make
-- them differ and compares the two ways, path by path, so a Rex that answers otherwise fails here.
-- It needs a Rex with `rex.fs`. The other tests put their own `rex.fs` there and run everywhere.
--
--   tests/run.sh rex tests/rex_fs_spec.lua
--   luajit tests/rex_fs_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("\\", "/")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Native = require("clutch.core.native")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")

io.stderr:write("Running clutch.rex rex.fs tests in " .. _VERSION .. "...\n")

local T = require("helpers.build").new("rex_fs")
require("helpers.native").off()
local assert_eq, assert_true = T.assert_eq, T.assert_true

--- Run `fn` with `api` in place of Rex's own `rex.fs` (nil: Rex's own; false: a Rex without it).
--- Also gives how many processes it started.
---@param api table|false|nil
---@param fn fun(): any
---@return any result
---@return integer processes
local function with_api(api, fn)
  local saved, saved_api = Process._backend, Fs._rex_fs
  local processes, counter = 0, {}
  function counter.exec(argv, opts)
    processes = processes + 1
    Process._backend = saved
    local res, err = Process.exec(argv, opts)
    Process._backend = counter
    return res, err
  end
  Process._backend, Fs._rex_fs = counter, api
  local ok, res = pcall(fn)
  Process._backend, Fs._rex_fs = saved, saved_api
  if not ok then
    error(res, 0)
  end
  return res, processes
end

T.test("Windows never asks rex.fs", function()
  local asked = {}
  local function ask(path)
    asked[#asked + 1] = path
    return nil, path .. ": not found"
  end
  local windows, backend = Platform.windows, Process._backend
  Platform.windows, Fs._rex_fs = true, { stat = ask, list = ask }
  Process._backend = {
    exec = function()
      return nil, "nothing runs here"
    end,
  }
  local ok, err = pcall(function()
    assert_eq(Fs.is_dir(T.tmp), true)
    Fs.is_file(T.tmp)
    Fs.exists(T.tmp)
    Fs.is_symlink(T.tmp)
    Fs.list_dir(T.tmp)
    Fs.list_files(T.tmp, "*.lua")
  end)
  Platform.windows, Fs._rex_fs, Process._backend = windows, nil, backend
  assert_true(ok, err)
  assert_eq(#asked, 0, table.concat(asked, ", "))
end)

if Platform.windows then
  io.stderr:write("  SKIP  rex.fs isn't used on Windows\n")
  T.finish()
  return
end

---@param ... string
local function run(...)
  local argv = { ... }
  local res = assert(Process.exec(argv, { timeout = 5 }))
  assert(res.ok, table.concat(argv, " ") .. ": " .. tostring(res.stderr))
end

---@param target string
---@param path string
local function link(target, path)
  run("/bin/ln", "-s", target, path)
end

local tree = Util.join(T.tmp, "tree")

--- Everything in here is made before a directory loses its permissions, and `open_tree` gives them
--- back, so that the fixtures can be removed.
local MODES = { ["closed"] = "000", ["no-list"] = "311", ["no-search"] = "444", ["no-search-files"] = "444" }

local function build_tree()
  local function file(rel)
    return Fs.write_file(tree .. "/" .. rel, "x")
  end
  for _, rel in ipairs({
    "plain/a.lua",
    "plain/b.txt",
    "plain/.hidden",
    "plain/.lua",
    "plain/sp ace.lua",
    "plain/trailing ",
    "plain/UPPER.LUA",
    "plain/ü.lua",
    "plain/a[b]*?.lua",
    "plain/%d-$^.lua",
    "plain/-type",
    "plain/sub/inner.lua",
    "plain/.dir/inner.lua",
    "newline/one\ntwo.lua",
    "newline/other.lua",
    "in a\nline/x.lua",
    "closed/in/x.lua",
    "no-list/x.lua",
    "no-list/in/x.lua",
    "no-search/x.lua",
    "no-search/in/x.lua",
    "no-search-files/x.lua",
    "loops/x.lua",
    "unreachable/x.lua",
    "through-file/x.lua",
    "dead/x.lua",
  }) do
    assert_true(file(rel))
  end
  -- `Fs.write_file` reads a backslash in the directory's name as a slash, not one in the file's.
  local f = assert(io.open(tree .. "/plain/none", "wb"))
  f:close()
  assert_true(Fs.mkdir_p(tree .. "/backslash"))
  assert_true(Fs.mkdir_p(tree .. "/empty"))
  assert_true(Fs.mkdir_p(tree .. "/bytes"))
  f = assert(io.open(tree .. "/backslash/a\\b.lua", "wb"))
  f:close()
  -- macOS refuses a name that isn't UTF-8.
  local bad = io.open(tree .. "/bytes/\255bad\254.lua", "wb")
  if bad then
    bad:close()
  else
    io.stderr:write("        (this filesystem takes no name that isn't UTF-8)\n")
  end
  local mkfifo = assert(Process.which("mkfifo"))
  run(mkfifo, tree .. "/plain/fifo")
  run(mkfifo, tree .. "/plain/fifo.lua")
  link("a.lua", tree .. "/plain/to-file.lua")
  link("sub", tree .. "/plain/to-dir")
  link(tree .. "/plain/sub/", tree .. "/plain/to-dir-slash")
  link("fifo", tree .. "/plain/to-fifo")
  link("to-file.lua", tree .. "/plain/to-link")
  link("nowhere", tree .. "/dead/dead.lua")
  link("dead.lua", tree .. "/dead/to-dead")
  link("self", tree .. "/loops/self")
  link("two", tree .. "/loops/one")
  link("one", tree .. "/loops/two")
  link(tree .. "/closed/in/x.lua", tree .. "/unreachable/link")
  link(tree .. "/plain/a.lua/x", tree .. "/through-file/link")
  link("x.lua", tree .. "/no-search/link")
  link(tree .. "/plain", tree .. "/no-list/link")
  link("plain", tree .. "/linked")
  link("nowhere", tree .. "/linked-dead")
  link("linked-loop", tree .. "/linked-loop")
  link("plain/a.lua", tree .. "/linked-file")
  link(tree .. "/closed", tree .. "/linked-closed")
  for rel, mode in pairs(MODES) do
    run("/bin/chmod", mode, tree .. "/" .. rel)
  end
end

local function open_tree()
  for rel in pairs(MODES) do
    run("/bin/chmod", "755", tree .. "/" .. rel)
  end
end

--- Directories to list. `free` ones are the everyday kind: Rex has to answer for them, or nothing
--- was gained.
local LISTED = {
  { "plain", free = true },
  { "plain/sub", free = true },
  { "plain/.dir", free = true },
  { "plain/to-dir", free = true },
  { "plain/to-dir/" },
  { "plain/", free = true },
  { "plain//sub//", free = true },
  { "plain/." },
  { "plain/sub/.." },
  { "plain/to-dir/." },
  { "plain/a.lua" },
  { "plain/fifo" },
  { "empty", free = true },
  { "dead", free = true },
  { "linked", free = true },
  { "linked/sub", free = true },
  { "linked-dead", free = true },
  { "linked-loop" },
  { "linked-file" },
  { "linked-closed" },
  { "missing", free = true },
  { "missing/below", free = true },
  { "plain/a.lua/below" },
  { "newline" },
  { "in a\nline" },
  { "backslash" },
  { "bytes", free = true },
  { "loops" },
  { "unreachable" },
  { "through-file" },
  { "closed" },
  { "closed/in" },
  { "no-list" },
  { "no-list/in" },
  { "no-list/link" },
  { "no-search" },
  { "no-search-files" },
  { "PLAIN" },
  { "LINKED" },
  { "" },
}

--- Paths to look at, besides every name in the tree.
local LOOKED_AT = {
  { "plain", free = true },
  { "plain/" },
  { "plain/." },
  { "plain/.." },
  { "plain/a.lua/" },
  { "plain/a.lua/." },
  { "plain/a.lua/below" },
  { "plain/to-dir/" },
  { "plain/to-dir/." },
  { "plain/to-dir/../a.lua", free = true },
  { "plain/to-file.lua/" },
  { "plain//a.lua" },
  { "plain/A.LUA" },
  { "plain/TO-FILE.LUA" },
  { "plain/u\204\136.lua" },
  { "linked/a.lua", free = true },
  -- `find` says nothing about what is in these.
  { "closed/in" },
  { "closed/in/x.lua" },
  { "no-list/x.lua" },
  { "no-list/link" },
  { "no-list/none" },
  { "no-search/x.lua" },
  { "no-search/in" },
  { "no-search/link" },
  { "no-search/none" },
  { "missing" },
  { "missing/below" },
  { "missing/" },
  { ("n"):rep(300) },
  { ("deep/"):rep(1000) },
}

---@param op string
---@param path string
---@param free boolean? whether Rex has to answer without a process
---@param fn fun(): any
local function same(op, path, free, fn)
  local what = ("%s(%q)"):format(op, path)
  local ours, processes = with_api(nil, fn)
  local theirs = with_api(false, fn)
  assert_eq(Util.inspect(ours, 8), Util.inspect(theirs, 8), what .. " with rex.fs, and without it")
  if free then
    assert_eq(processes, 0, what .. " started a process")
  end
end

--- Every name in the tree, taken from the shell so that neither way under test has a say.
---@return string[]
local function names()
  local res = assert(Process.exec({ "/usr/bin/find", tree, "-print0" }, { timeout = 10 }))
  local found = {}
  for path in res.stdout:gmatch("([^%z]+)") do
    found[#found + 1] = path
  end
  assert_true(#found > 50, #found .. " names")
  return found
end

if type(rex) == "table" and type(rex.fs) == "table" then
  T.test("rex.fs and the system's own tools say the same about everything", function()
    build_tree()
    local ok, err = pcall(function()
      ---@param path string
      ---@param free boolean?
      local function look(path, free)
        for _, op in ipairs({ "is_dir", "is_file", "exists", "is_symlink" }) do
          same(op, path, free, function()
            return Fs[op](path)
          end)
        end
      end
      for _, path in ipairs(names()) do
        look(path)
      end
      for _, item in ipairs(LOOKED_AT) do
        look(tree .. "/" .. item[1], item.free)
      end
      for _, path in ipairs({ "", "/", "/.", "//", "~", "~/", ".", "..", "tests", "/dev/null", tree .. "/plain\0" }) do
        look(path)
      end
      for _, item in ipairs(LISTED) do
        local dir = item[1] ~= "" and tree .. "/" .. item[1] or ""
        same("list_dir", dir, item.free, function()
          return Fs.list_dir(dir)
        end)
        same("list_files", dir, item.free, function()
          return Fs.list_files(dir)
        end)
        for glob, plain in pairs({ ["*.lua"] = true, ["*"] = true, ["a*"] = true, ["?.lua"] = false, ["[ab]*"] = false }) do
          same("list_files " .. glob, dir, item.free and plain, function()
            return Fs.list_files(dir, glob)
          end)
        end
      end
    end)
    open_tree()
    assert_true(ok, err)
  end)

  T.test("what is listed is what is there", function()
    -- The comparison says that both ways agree, this one that they aren't both wrong.
    local dir = Util.join(T.tmp, "listed")
    for _, name in ipairs({ "b.lua", "a.lua", "c.txt", "sub/x" }) do
      assert_true(Fs.write_file(Util.join(dir, name), ""))
    end
    link("nowhere", Util.join(dir, "dead"))
    link("sub", Util.join(dir, "link"))
    local said = with_api(nil, function()
      local out = {}
      for _, e in ipairs(Fs.list_dir(dir)) do
        out[#out + 1] = e.name .. "=" .. e.type .. (e.broken and "!" or "")
        assert_eq(e.path, Util.join(dir, e.name))
      end
      return out
    end)
    assert_eq(table.concat(said, " "), "a.lua=file b.lua=file c.txt=file dead=link! link=link sub=directory")
    assert_eq(#with_api(nil, function()
      return Fs.list_files(dir, "*.lua")
    end), 2)
  end)
else
  io.stderr:write("  SKIP  comparing rex.fs with the system's own tools: there is no rex.fs here\n")
end

T.test("Fs.mkdir refuses a directory that is there, whatever rex.fs.mkdir says", function()
  local dir = Util.join(T.tmp, "taken")
  assert_true(Fs.mkdir_p(dir))
  local made = {}
  local stand_in = {
    mkdir = function(path)
      made[#made + 1] = path
      return true
    end,
  }
  for _, api in ipairs({ stand_in, "own" }) do
    with_api(api ~= "own" and api or nil, function()
      assert_eq((Fs.mkdir(dir)), false, "a directory has the name")
      assert_eq((Fs.mkdir(Util.join(dir, "no", "parent"))), false, "no parent, and none is made")
      return nil
    end)
  end
  assert_eq(#made, 0, "rex.fs.mkdir was called for " .. table.concat(made, ", "))
end)

--- A tree in which the system's own tools find one file, one directory and one link.
local real = Util.join(T.tmp, "real")
assert(Fs.write_file(Util.join(real, "file.lua"), ""))
assert(Fs.mkdir_p(Util.join(real, "dir")))
link("file.lua", Util.join(real, "link"))

--- What `Fs` says about that tree when Rex answers with `stat` and `list`, and what it started.
---@param stat any
---@param list any
---@return string
---@return integer processes
local function said(stat, list)
  return with_api({ stat = stat, list = list }, function()
    local out = {}
    for _, name in ipairs({ "file.lua", "dir", "link", "none" }) do
      local path = Util.join(real, name)
      for _, op in ipairs({ "is_file", "is_dir", "exists", "is_symlink" }) do
        out[#out + 1] = Fs[op](path) and "1" or "0"
      end
    end
    for _, e in ipairs(Fs.list_dir(real)) do
      out[#out + 1] = e.name .. "=" .. e.type
    end
    out[#out + 1] = tostring(#Fs.list_files(real, "*.lua"))
    return table.concat(out, " ")
  end)
end

T.test("an answer that isn't one is asked again another way", function()
  local truth = said(nil, nil)
  assert_eq(truth, "1 0 1 0 0 1 1 0 1 0 1 1 0 0 0 0 dir=directory file.lua=file link=link 1")
  local function fails(reason)
    return function(path)
      return nil, path .. ": " .. reason
    end
  end
  local function gives(value)
    return function()
      return value
    end
  end
  for label, answer in pairs({
    ["no permission"] = fails("permission denied"),
    ["a loop"] = fails("too many levels of symbolic links"),
    ["not found, of another path"] = gives(nil),
    ["a reason that only starts like it"] = fails("not found, or something else"),
    ["an error of its own"] = function()
      error("rex.fs: path must not be empty")
    end,
    ["false"] = gives(false),
    ["true"] = gives(true),
    ["a string"] = gives("directory"),
    ["a kind nobody knows"] = gives({ kind = "whiteout" }),
    ["an entry nobody knows"] = gives({ { name = "x", kind = "whiteout" } }),
    ["an entry without a kind"] = gives({ { name = "x" } }),
    ["an entry that isn't a table"] = gives({ "x" }),
    ["an entry without a name"] = gives({ { kind = "file" } }),
    ["an empty name"] = gives({ { name = "", kind = "file" } }),
    ["a path as a name"] = gives({ { name = "../x", kind = "file" } }),
    ["the directory above"] = gives({ { name = "..", kind = "directory" } }),
    ["a NUL in a name"] = gives({ { name = "x\0y", kind = "file" } }),
    ["a link that isn't true"] = gives({ { name = "x", kind = "file", link = "no" } }),
    ["fields instead of a list"] = gives({ name = "x", link = true }),
  }) do
    assert_eq(said(answer, answer), truth, label)
  end
  assert_eq(said("stat", {}), truth, "functions that aren't")
end)

T.test("only `not found` means that nothing is there", function()
  local missing = function(path)
    return nil, path .. ": not found"
  end
  local answers, processes = said(missing, missing)
  -- `is_symlink` still asks: a listing that lacks a name doesn't say that no other spelling is there.
  assert_eq(answers, "0 0 0 0 0 0 0 0 0 0 0 1 0 0 0 0 0")
  assert_true(processes <= 5, processes .. " processes")
end)

T.test("a relative path isn't given to Rex, which refuses it in init.lua", function()
  local asked = 0
  local function count()
    asked = asked + 1
    return nil
  end
  with_api({ stat = count, list = count }, function()
    for _, path in ipairs({ ".", "tests", "~", "~x/y", "" }) do
      Fs.is_dir(path)
      Fs.is_file(path)
      Fs.exists(path)
      Fs.is_symlink(path)
    end
    Fs.list_dir("some/where")
    Fs.list_files("some/where", "*.lua")
    return nil
  end)
  assert_eq(asked, 0)
end)

T.test("Rex is asked before the native helper, and the helper before a process", function()
  local call, order = Native.call, {}
  Native.call = function(op)
    order[#order + 1] = op
    if op == "fs.stat" then
      return { "directory" }
    end
    return {}
  end
  local answer = { kind = "directory" }
  local function stat()
    order[#order + 1] = "rex"
    return answer
  end
  local ok, res, processes = pcall(with_api, { stat = stat }, function()
    local first = Fs.is_dir("/somewhere")
    answer = nil
    return { first, Fs.is_dir("/somewhere"), #Fs.list_dir("/somewhere") }
  end)
  Native.call = call
  assert_true(ok, res)
  assert_eq(Util.inspect(res), Util.inspect({ true, true, 0 }))
  assert_eq(table.concat(order, " "), "rex rex fs.stat fs.list")
  assert_eq(processes, 0)
end)

T.finish()
