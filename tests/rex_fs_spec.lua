-- Rex 1.1 can say itself what is at a path and what is in a directory (`rex.fs`), so on macOS and
-- Linux `Fs` asks it before the native helper and before `test` and `find` (docs/decisions.md 50).
-- The answers have to stay the same. The first test builds a tree with everything that could make
-- them differ and compares the two ways, path by path, so a Rex that answers otherwise fails here.
-- It needs a Rex with `rex.fs`. The other tests put their own `rex.fs` there and run everywhere.
--
-- `rex.fs.stat` can look at a link itself only since 1.1.0-preview.3. Before that it ignores the
-- option that asks for it. `older` makes such a Rex out of any other.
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

local Server = require("helpers.server")
local T = require("helpers.build").new("rex_fs")
require("helpers.native").off()
local assert_eq, assert_true = T.assert_eq, T.assert_true

--- Rex's own, when this runs in a Rex that has it.
---@type table?
local rex_fs = type(rex) == "table" and rex.fs or nil

--- `api` with the `exists` that goes with its `stat`, when it has none of its own. It leaves
--- everything but `not found` to `stat`, so that each answer of that is heard.
---@param api table|false|nil
---@return table|false|nil
local function complete(api)
  if type(api) ~= "table" or api.exists ~= nil or type(api.stat) ~= "function" then
    return api
  end
  local out = {}
  for name, fn in pairs(api) do
    out[name] = fn
  end
  function out.exists(path)
    local ran, found, err = pcall(api.stat, path)
    return not (ran and found == nil and err == path .. ": not found")
  end
  return out
end

--- Run `fn` with `api` in place of Rex's own `rex.fs` (nil: Rex's own; false: a Rex without it).
--- Also gives how many processes it started. An `api` without `exists` gets one (`complete`).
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
  Process._backend, Fs._rex_fs = counter, complete(api)
  local ok, res = pcall(fn)
  Process._backend, Fs._rex_fs = saved, saved_api
  if not ok then
    error(res, 0)
  end
  return res, processes
end

--- A Rex before 1.1.0-preview.3, made out of `api`: it ignores every option without a word.
---@param api table
---@return table
local function older(api)
  local out = {}
  for name, fn in pairs(api) do
    out[name] = function(path)
      return fn(path)
    end
  end
  return out
end

T.test("Windows never asks rex.fs", function()
  local asked = {}
  local function ask(path)
    asked[#asked + 1] = path
    return nil, path .. ": not found"
  end
  local windows, backend = Platform.windows, Process._backend
  Platform.windows, Fs._rex_fs = true, { exists = ask, stat = ask, list = ask }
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
  assert_true(file("long-names/" .. ("f"):rep(200) .. ".lua"))
  link("../plain/a.lua", tree .. "/long-names/" .. ("l"):rep(200))
  link("nowhere", tree .. "/long-names/" .. ("d"):rep(200))
  -- macOS counts what a link leads to together with the rest of the path.
  link(("./"):rep(505) .. "plain", tree .. "/long-target")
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
  { "long-names", free = true },
  { "long-target" },
  { "long-target/sub" },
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
  { "long-target/a.lua" },
  { "long-target/to-file.lua" },
  { "missing" },
  { "missing/below" },
  { "missing/" },
  { ("n"):rep(300) },
  { ("deep/"):rep(1000) },
}

--- The `rex.fs` that is compared with the system's own tools: nil for Rex's own.
---@type table?
local compared

--- What the system's own tools said, so that comparing them again takes no second run of each.
---@type table<string, string>
local tools_said = {}

---@param op string
---@param path string
---@param free boolean? whether Rex has to answer without a process
---@param fn fun(): any
local function same(op, path, free, fn)
  local what = ("%s(%q)"):format(op, path)
  local ours, processes = with_api(compared, fn)
  if not tools_said[what] then
    local theirs = with_api(false, fn)
    tools_said[what] = Util.inspect(theirs, 8)
  end
  assert_eq(Util.inspect(ours, 8), tools_said[what], what .. " with rex.fs, and without it")
  if free then
    assert_eq(processes, 0, what .. " started a process")
  end
end

--- The path of `rel` in the tree, made longer without leading anywhere else.
---@param rel string
---@param bytes integer
---@return string
local function padded(rel, bytes)
  local missing = bytes - #(tree .. "/" .. rel)
  return tree .. "/" .. ("./"):rep(math.floor(missing / 2)) .. (missing % 2 == 1 and "/" or "") .. rel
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

if rex_fs then
  T.test("rex.fs and the system's own tools say the same about everything", function()
    build_tree()
    local function compare()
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
      -- Around the longest path that Rex is asked about, that macOS takes and that Linux takes. A
      -- directory can be below the limit when what is in it is above.
      for _, limit in ipairs({ 1000, 1024, 4096 }) do
        for bytes = limit - 16, limit + 2 do
          look(padded("plain/to-file.lua", bytes))
        end
        for bytes = limit - 12, limit + 2, 2 do
          for _, rel in ipairs({ "plain", "dead", "long-names" }) do
            local dir = padded(rel, bytes)
            same("list_dir", dir, false, function()
              return Fs.list_dir(dir)
            end)
            same("list_files", dir, false, function()
              return Fs.list_files(dir, "*.lua")
            end)
          end
        end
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
    end
    local ok, err = pcall(compare)
    if ok then
      compared = older(rex_fs)
      ok, err = pcall(compare)
      compared = nil
      err = not ok and "a Rex that ignores options: " .. tostring(err) or nil
    end
    open_tree()
    assert_true(ok, err)
  end)

  T.test("a Rex that can look at a link is asked about the path alone, where something is", function()
    local seen = rex_fs.stat("/dev/stdin", { follow = false })
    if not seen or seen.kind ~= "link" then
      io.stderr:write("  SKIP  (this Rex always follows links)\n")
      return
    end
    local dir = Util.join(T.tmp, "looked-at")
    assert_true(Fs.write_file(Util.join(dir, "file"), ""))
    link("nowhere", Util.join(dir, "dead"))
    local listed = 0
    link("file", Util.join(dir, "link"))
    local api = {
      exists = rex_fs.exists,
      stat = rex_fs.stat,
      list = function(path)
        listed = listed + 1
        return rex_fs.list(path)
      end,
    }
    local function look(...)
      local names_ = { ... }
      return with_api(api, function()
        local out = {}
        for _, name in ipairs(names_) do
          out[#out + 1] = tostring(Fs.is_symlink(Util.join(dir, name)))
        end
        return table.concat(out, " ")
      end)
    end
    local answers, processes = look("file", "link", "none/below", "file/below")
    assert_eq(answers, "false true false false")
    assert_eq(processes, 0)
    assert_eq(listed, 0, "how often a directory was listed")
    answers, processes = look("dead")
    assert_eq(answers, "true")
    assert_eq(processes, 0)
    assert_eq(listed, 1, "only the listing tells a dead link from nothing")
    -- `dead` may be what the filesystem finds under another name.
    answers, processes = look("none", "DEAD")
    assert_eq(answers, "false " .. tostring(with_api(false, function()
      return Fs.is_symlink(Util.join(dir, "DEAD"))
    end)))
    assert_true(processes >= 2, processes .. " processes")
    assert(os.remove(Util.join(dir, "dead")))
    answers, processes = look("none", "dead")
    assert_eq(answers, "false false")
    assert_eq(processes, 0, "without a dead link there, nothing is there")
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

  T.test("a config load gets no warning for what isn't there, or for what Rex can't look at", function()
    local dir = Util.join(T.tmp, "warned")
    for _, rel in ipairs({ "root/one/lua/one/init.lua", "root/file", "closed/in/x.lua", "no-search/x.lua" }) do
      assert_true(Fs.write_file(Util.join(dir, rel), "return { setup = function() end }"))
    end
    link("nowhere", Util.join(dir, "root/dead"))
    link("loop", Util.join(dir, "root/loop"))
    run("/bin/chmod", "000", dir .. "/closed")
    run("/bin/chmod", "444", dir .. "/no-search")
    --- The warnings of a config load that runs `lines`.
    ---@param lines string[]
    ---@return string
    local function warnings(lines)
      local config = Util.join(dir, "init.lua")
      assert_true(Fs.write_file(config, table.concat(lines, "\n") .. "\n"))
      local rex_bin = assert(Server.find_rex({ inside = true }))
      local res = assert(Process.exec({ rex_bin, "--autostart=false", "config", "check", config }, { timeout = 30 }))
      local text = res.stdout .. "\n" .. res.stderr
      assert_true(res.ok, text)
      local found = {}
      for line in text:gmatch("[^\n]+") do
        found[#found + 1] = line:match("^warning.*")
      end
      return table.concat(found, "\n")
    end
    if warnings({ ("rex.fs.stat(%q)"):format(dir .. "/none") }) == "" then
      io.stderr:write("        (this Rex adds no warning for a rex.fs.stat that fails)\n")
    end
    --- A config that asks about all of it, and one of clutch.rex's with plugins that aren't there.
    ---@param strict boolean
    ---@return string[]
    local function config_lines(strict)
      return {
        ("package.path = %q .. package.path"):format(root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;"),
        'local Fs = require("clutch.core.fs")',
        ("for _, name in ipairs({ %q, %q, %q, %q, %q, %q, %q, %q, %q, %q }) do"):format(
          "none",
          "none/below",
          "root/dead",
          "root/loop",
          "root/file",
          "root/file/below",
          "root",
          "closed",
          "closed/in",
          "no-search"
        ),
        ("  local path = %q .. name"):format(dir .. "/"),
        '  for _, op in ipairs({ "is_dir", "is_file", "exists", "is_symlink", "list_dir", "list_files" }) do',
        "    Fs[op](path)",
        "  end",
        "end",
        -- `one` has no `plugin` and no `rex/lua`, as most plugins, and the others aren't there.
        "local specs = {",
        '  { url = "file:///nowhere/one", name = "one", opts = {} },',
        '  { url = "file:///nowhere/two", name = "two" },',
        ("  { dir = %q, name = 'three' },"):format(dir .. "/none"),
        "}",
        'require("clutch").setup(specs, {',
        ("  root = %q, config_dir = %q, state_dir = %q,"):format(dir .. "/root", dir .. "/config", dir .. "/state"),
        ("  lockfile = %q, install = { missing = false }, git = { filter = false },"):format(dir .. "/lock.json"),
        ("  security = { strict_lockfile = %s },"):format(tostring(strict)),
        "})",
      }
    end
    local ok, given = pcall(function()
      return warnings(config_lines(false)) .. warnings(config_lines(true))
    end)
    run("/bin/chmod", "755", dir .. "/closed", dir .. "/no-search")
    assert_true(ok, given)
    assert_eq(given, "")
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

--- What `Fs` says about that tree, and what it started.
---@param api table|false
---@return string
---@return integer processes
local function said(api)
  return with_api(api, function()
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

local TRUTH = "1 0 1 0 0 1 1 0 1 0 1 1 0 0 0 0 dir=directory file.lua=file link=link 1"
--- The same with `stand_in`'s listing.
local HEARD = TRUTH:gsub(" 1$", " only-rex.lua=file 2")

--- A `rex.fs` that is right about the tree, but for one file more in its listing: `only-rex.lua`
--- tells what Rex listed from what the system's own tools did.
---@return {stat: function, list: function, exists: function?}
local function stand_in()
  local kinds = {
    [T.tmp] = "directory",
    [real] = "directory",
    [real .. "/file.lua"] = "file",
    [real .. "/dir"] = "directory",
    [real .. "/link"] = "file",
  }
  local api = {}
  function api.stat(path)
    local kind = kinds[(path:gsub("/%.$", ""))]
    if kind then
      return { kind = kind, size = 0, mtime = 0, executable = false }
    end
    return nil, path .. ": not found"
  end
  function api.list(path)
    if path == T.tmp then
      return { { name = "real", kind = "directory" } }
    elseif path == real then
      return {
        { name = "dir", kind = "directory" },
        { name = "file.lua", kind = "file" },
        { name = "link", kind = "file", link = true },
        { name = "only-rex.lua", kind = "file" },
      }
    end
    return nil, path .. ": not found"
  end
  return api
end

--- `stand_in`, with another answer to one question.
---@param op "stat"|"list"
---@param asked string the path
---@param answer fun(path: string): any, string?
---@return table
local function but(op, asked, answer)
  local api = stand_in()
  local right = api[op]
  api[op] = function(path)
    if path == asked then
      return answer(path)
    end
    return right(path)
  end
  return api
end

--- Answers that are none, whatever was asked.
local function no_answers()
  return {
    ["no permission"] = function(path)
      return nil, path .. ": permission denied"
    end,
    ["a loop"] = function(path)
      return nil, path .. ": too many levels of symbolic links"
    end,
    ["not found, of another path"] = function()
      return nil, "/somewhere/else: not found"
    end,
    ["a reason that only starts like it"] = function(path)
      return nil, path .. ": not found, or something else"
    end,
    ["an error of its own"] = function()
      error("rex.fs: path must not be empty")
    end,
    ["false"] = function()
      return false
    end,
    ["false, and not found"] = function(path)
      return false, path .. ": not found"
    end,
    ["true"] = function()
      return true
    end,
  }
end

--- Every case has to end with `expected`. All of them are tried, so that a failure names each case
--- that is wrong.
---@param cases table<string, table> what stands in for `rex.fs`
---@param expected string
local function all_say(cases, expected)
  local wrong = {}
  for label, api in pairs(cases) do
    local ran, answers = pcall(said, api)
    if not ran or answers ~= expected then
      wrong[#wrong + 1] = ("%s: %s"):format(label, tostring(answers))
    end
  end
  table.sort(wrong)
  assert_eq(table.concat(wrong, "\n"), "")
end

T.test("a right answer is taken", function()
  -- Without this the tests below would pass for a Rex that is never listened to.
  assert_eq((said(false)), TRUTH)
  assert_eq((said(stand_in())), HEARD)
end)

T.test("an answer about a path that isn't one is asked again another way", function()
  local answers, cases = no_answers(), {}
  answers["a kind nobody knows"] = function()
    return { kind = "whiteout" }
  end
  answers["a kind that is false"] = function()
    return { kind = false }
  end
  answers["a kind, and an error"] = function(path)
    return { kind = "file" }, path .. ": permission denied"
  end
  for label, answer in pairs(answers) do
    cases[label] = but("stat", real .. "/dir", answer)
  end
  all_say(cases, HEARD) -- the listing is still Rex's
  all_say({ ["no function"] = { stat = "stat", list = "list" }, ["no functions"] = {} }, TRUTH)
end)

T.test("a listing that isn't one is asked again another way", function()
  local answers, cases = no_answers(), {}
  answers["a string"] = function()
    return "directory"
  end
  answers["a listing, and an error"] = function(path)
    return stand_in().list(path), path .. ": permission denied"
  end
  --- Rex's right listing after `change` was at it.
  local function changed(label, change)
    answers[label] = function(path)
      local list = stand_in().list(path)
      return change(list) or list
    end
  end
  changed("nothing at 1", function(list)
    return { [2] = list[2] }
  end)
  changed("a gap", function(list)
    list[2] = nil
  end)
  changed("a key before the first", function(list)
    list[0] = { name = "zero", kind = "file" }
  end)
  changed("a field in the list", function(list)
    list.more = { name = "more", kind = "file" }
  end)
  changed("fields instead of a list", function()
    return { name = "x", kind = "file" }
  end)
  changed("a name twice", function(list)
    list[5] = { name = "dir", kind = "directory" }
  end)
  changed("a link that isn't marked as one", function(list)
    list[3] = { name = "link", kind = "link" }
  end)
  for label, entry in pairs({
    ["a kind nobody knows"] = { name = "x", kind = "whiteout" },
    ["no kind"] = { name = "x" },
    ["no table"] = "x",
    ["no name"] = { kind = "file" },
    ["a name that is a number"] = { name = 5, kind = "file" },
    ["an empty name"] = { name = "", kind = "file" },
    ["a path as a name"] = { name = "../x", kind = "file" },
    ["the directory itself"] = { name = ".", kind = "directory" },
    ["the directory above"] = { name = "..", kind = "directory" },
    ["a NUL in a name"] = { name = "x\0y", kind = "file" },
    ["a mark that isn't true"] = { name = "x", kind = "file", link = "no" },
    ["a mark that is false"] = { name = "x", kind = "file", link = false },
  }) do
    changed(label, function(list)
      list[5] = entry
    end)
  end
  for label, answer in pairs(answers) do
    cases[label] = but("list", real, answer)
  end
  cases["a directory that can't be searched"] = but("stat", real .. "/.", function(path)
    return nil, path .. ": permission denied"
  end)
  all_say(cases, TRUTH)
end)

T.test("a directory that may be a link isn't listed by what is behind it", function()
  local DIRECTORY = { { name = "real", kind = "directory" } }
  local LINK = { { name = "real", kind = "directory", link = true } }
  local truth = "dir file.lua link; file.lua"
  -- What the directory above says before Rex lists `real`, and once it does.
  for _, case in ipairs({
    {
      "a directory",
      DIRECTORY,
      DIRECTORY,
      gives = "dir file.lua link only-rex.lua; file.lua only-rex.lua",
      listed = 2,
    },
    { "a link", LINK, LINK, gives = "; ", listed = 0 },
    { "a link that would be a directory by then", LINK, DIRECTORY, gives = "; ", listed = 0 },
    { "a directory that is a link by then", DIRECTORY, LINK, gives = truth, listed = 2 },
    { "nobody can say", nil, nil, gives = truth, listed = 0 },
    { "nobody can say before", nil, DIRECTORY, gives = truth, listed = 0 },
    { "nobody can say after", DIRECTORY, nil, gives = truth, listed = 2 },
    { "a directory that has no name by then", DIRECTORY, {}, gives = truth, listed = 2 },
  }) do
    local api = stand_in()
    local list, above, listed = api.list, nil, 0
    api.list = function(path)
      if path == T.tmp then
        if above == nil then
          return nil, path .. ": permission denied"
        end
        return above
      end
      listed = listed + 1
      above = case[3]
      return list(path)
    end
    local given = with_api(api, function()
      local entries, files = {}, {}
      above = case[2]
      for _, entry in ipairs(Fs.list_dir(real)) do
        entries[#entries + 1] = entry.name
      end
      above = case[2]
      for _, path in ipairs(Fs.list_files(real, "*.lua")) do
        files[#files + 1] = Util.basename(path)
      end
      return table.concat(entries, " ") .. "; " .. table.concat(files, " ")
    end)
    assert_eq(given, case.gives, case[1])
    assert_eq(listed, case.listed, case[1] .. ": how often Rex listed it")
  end
end)

T.test("where `exists` says that nothing is there, or can't say, nothing else is asked", function()
  local asked = 0
  local function count(path)
    asked = asked + 1
    return nil, path .. ": permission denied"
  end
  local cases, answers = {}, no_answers()
  answers["true"] = nil
  answers["false"] = nil
  for label, answer in pairs(answers) do
    cases[label] = { exists = answer, stat = count, list = count }
  end
  cases["no function"] = { exists = "exists", stat = count, list = count }
  all_say(cases, TRUTH) -- the system's own tools say it all
  assert_eq(asked, 0)
  local never = {
    exists = function()
      return false
    end,
    stat = count,
    list = count,
  }
  with_api(never, function()
    return { Fs.is_dir(real), Fs.is_file(real), Fs.exists(real), Fs.is_symlink(real), Fs.list_dir(real) }
  end)
  assert_eq(asked, 0)
end)

T.test("only `not found` means that nothing is there", function()
  local missing = function(path)
    return nil, path .. ": not found"
  end
  local answers, processes = said({ stat = missing, list = missing })
  -- For Rex the directory isn't there either, so nothing can be in it.
  assert_eq(answers, "0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0")
  assert_eq(processes, 0)
end)

T.test("a relative path isn't given to Rex, which refuses it in init.lua, and a long one neither", function()
  local asked = 0
  local function count()
    asked = asked + 1
    return nil
  end
  with_api({ exists = count, stat = count, list = count }, function()
    local long = "/" .. ("x/"):rep(501)
    for _, path in ipairs({ ".", "tests", "~", "~x/y", "", long }) do
      Fs.is_dir(path)
      Fs.is_file(path)
      Fs.exists(path)
      Fs.is_symlink(path)
    end
    Fs.list_dir("some/where")
    Fs.list_files("some/where", "*.lua")
    Fs.list_dir(long)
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
    if order[#order] ~= "rex" then -- one listing takes several questions
      order[#order + 1] = "rex"
    end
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
  assert_eq(table.concat(order, " "), "rex fs.stat rex fs.list")
  assert_eq(processes, 0)
end)

--- A `rex.fs` that looks at a link itself when it is told to (`stand_in` doesn't), with `answer` for
--- what is at `asked` itself.
---@param asked? string
---@param answer? fun(path: string): any, string?
---@return table
local function seeing(asked, answer)
  local api = stand_in()
  local follow = api.stat
  api.exists = function(path)
    return path == "/dev/stdin" or follow(path) ~= nil
  end
  api.stat = function(path, opts)
    if opts == nil or opts.follow ~= false then
      return follow(path)
    elseif path == asked and answer then
      return answer(path)
    elseif path == "/dev/stdin" or path == real .. "/link" then
      return { kind = "link" }
    end
    return follow(path)
  end
  return api
end

T.test("an answer about a link itself that isn't one is asked again another way", function()
  all_say({ ["a right answer"] = seeing() }, HEARD)
  local answers, cases = no_answers(), {}
  answers["a kind nobody knows"] = function()
    return { kind = "whiteout" }
  end
  answers["no kind"] = function()
    return {}
  end
  answers["a kind, and an error"] = function(path)
    return { kind = "directory" }, path .. ": permission denied"
  end
  for label, answer in pairs(answers) do
    cases[label] = seeing(real .. "/link", answer)
  end
  all_say(cases, HEARD)
  -- Without a word about the directory itself its listing isn't taken either.
  for label, answer in pairs(answers) do
    cases[label] = seeing(real, answer)
  end
  all_say(cases, TRUTH)
end)

T.test("a dead link is found another way when Rex can't say what is in the directory above", function()
  local dir = Util.join(T.tmp, "above")
  local dead = Util.join(dir, "dead")
  assert_true(Fs.mkdir_p(dir))
  link("nowhere", dead)
  for _, op in ipairs({ "exists", "stat", "list" }) do
    for label, answer in pairs(no_answers()) do
      if op ~= "exists" or (label ~= "true" and label ~= "false") then -- which `exists` may say
        local api = {
          exists = function(path)
            return path ~= dead
          end,
          stat = function()
            return { kind = "directory" }
          end,
          list = function()
            return {}
          end,
        }
        local right = api[op]
        api[op] = function(path)
          return (path == dir and answer or right)(path)
        end
        local found = with_api(api, function()
          return Fs.is_symlink(dead)
        end)
        assert_eq(found, true, op .. " says " .. label)
      end
    end
  end
end)

T.test("a directory that Rex looks at itself has to be one before it is listed and after", function()
  local truth = "dir file.lua link"
  for _, case in ipairs({
    { "directory", "directory", gives = "dir file.lua link only-rex.lua", listed = 1 },
    { "link", "directory", gives = "", listed = 0 },
    { "directory", "link", gives = truth, listed = 1 },
    { "directory", "file", gives = truth, listed = 1 },
    { "directory", nil, gives = truth, listed = 1 },
    { nil, "directory", gives = truth, listed = 0 },
  }) do
    local kind, listed = case[1], 0
    local api = seeing(real, function(path)
      if kind then
        return { kind = kind }
      end
      return nil, path .. ": not found"
    end)
    local list = api.list
    api.list = function(path)
      listed, kind = listed + 1, case[2]
      return list(path)
    end
    local label = tostring(case[1]) .. ", then " .. tostring(case[2])
    assert_eq(
      with_api(api, function()
        local names_ = {}
        for _, entry in ipairs(Fs.list_dir(real)) do
          names_[#names_ + 1] = entry.name
        end
        return table.concat(names_, " ")
      end),
      case.gives,
      label
    )
    assert_eq(listed, case.listed, label .. ": how often Rex listed it")
  end
end)

T.finish()
