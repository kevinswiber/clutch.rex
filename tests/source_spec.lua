-- `clutch.core.source`: compiling a Lua file through the host's own module searcher (the second
-- `package.loaders` entry, with `package.path` set to the file for the call), which is how Rex
-- comes to count the file as part of the config; falling back to `loadfile` wherever the
-- searcher gives no chunk; and the record of what a config load did for plugins, which the
-- searcher reads as a file named after the record's SHA-256. What Rex's hash then covers is
-- tests/config_hash_spec.lua's.
--
--   tests/run.sh rex tests/source_spec.lua
--   luajit tests/source_spec.lua
--   lua5.4 tests/source_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Loader = require("clutch.core.loader")
local Platform = require("clutch.core.platform")
local Source = require("clutch.core.source")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("source")

io.stderr:write("Running clutch.rex source tests in " .. _VERSION .. "...\n")

-- `package.searchers` on Lua 5.2+, where `package.loaders` is gone.
---@diagnostic disable-next-line: deprecated
local loaders = package.loaders or package.searchers

--- Write `content` to `rel` under the test's directory and return the path.
local function file(rel, content)
  local path = Util.join(T.tmp, rel)
  Fs.mkdir_p(Util.dirname(path))
  assert(Fs.write_file(path, content))
  return path
end

--- Run `fn(calls)` with `stand_in` as the host's searcher (the real one when nil), recording
--- each call's name and the `package.path` it saw. Puts the real one back.
local function with_searcher(stand_in, fn)
  local real = loaders[2]
  local calls = {}
  loaders[2] = function(name)
    calls[#calls + 1] = { name = name, path = package.path }
    if stand_in then
      return stand_in(name)
    end
    return real(name)
  end
  local ok, err = pcall(fn, calls)
  loaders[2] = real
  if not ok then
    error(err, 0)
  end
end

T.test("load compiles a file as loadfile does, and doesn't run it", function()
  local path = file("plain/mod.lua", "_G.__source_ran = (_G.__source_ran or 0) + 1\nreturn { v = 7, n = ... }\n")
  _G.__source_ran = nil
  local chunk, err = Source.load(path)
  T.assert_true(type(chunk) == "function", "a chunk: " .. tostring(err))
  T.assert_eq(_G.__source_ran, nil, "compiling doesn't run the file")
  ---@cast chunk function
  local mod = chunk("arg")
  T.assert_eq(mod.v, 7)
  T.assert_eq(mod.n, "arg", "the chunk takes arguments")
  T.assert_eq(_G.__source_ran, 1)
  local plain = assert(loadfile(path))
  T.assert_eq(debug.getinfo(chunk, "S").source, debug.getinfo(plain, "S").source, "named as loadfile names it")
  _G.__source_ran = nil
end)

T.test("load asks the host's searcher with package.path set to the file, and puts it back", function()
  local path = file("asked/mod.lua", "return 'asked'\n")
  local before = package.path
  with_searcher(nil, function(calls)
    local chunk = assert(Source.load(path))
    T.assert_eq(chunk(), "asked")
    T.assert_eq(#calls, 1, "one call to the searcher")
    T.assert_eq(calls[1].path, path, "package.path was the file's path during the call")
  end)
  T.assert_eq(package.path, before, "package.path is back")
end)

T.test("a file that doesn't compile gives loadfile's error, and package.path is back", function()
  local path = file("broken/mod.lua", "return {\n  this is not lua\n")
  local before = package.path
  local chunk, err = Source.load(path)
  local _, plain_err = loadfile(path)
  T.assert_eq(chunk, nil)
  T.assert_eq(err, plain_err, "the same reason loadfile gives")
  T.assert_true(tostring(err):find("mod.lua", 1, true), tostring(err))
  T.assert_eq(package.path, before)
end)

T.test("a missing file gives nil and a reason", function()
  local chunk, err = Source.load(Util.join(T.tmp, "no", "such.lua"))
  T.assert_eq(chunk, nil)
  T.assert_true(type(err) == "string" and err ~= "", "a reason")
end)

T.test("load compiles the file itself when the searcher gives no chunk, raises, or isn't there", function()
  local path = file("fallback/mod.lua", "return 'own'\n")
  local before = package.path
  with_searcher(function()
    return "\n\tno file here"
  end, function(calls)
    T.assert_eq(assert(Source.load(path))(), "own", "a searcher that finds nothing")
    T.assert_eq(#calls, 1)
  end)
  with_searcher(function()
    error("searcher broke")
  end, function()
    T.assert_eq(assert(Source.load(path))(), "own", "a searcher that raises")
    T.assert_eq(package.path, before, "package.path is back after the searcher raised")
  end)
  local real = loaders[2]
  loaders[2] = false
  local ok, chunk = pcall(Source.load, path)
  loaders[2] = real
  T.assert_true(ok and type(chunk) == "function", "no searcher: " .. tostring(chunk))
  ---@cast chunk function
  T.assert_eq(chunk(), "own")
end)

T.test("a path that package.path can't name isn't given to the searcher", function()
  -- `;` ends a path in package.path. It is a legal character in a directory's name everywhere.
  local semi = file("semi;colon/mod.lua", "return 'semi'\n")
  with_searcher(nil, function(calls)
    T.assert_eq(assert(Source.load(semi))(), "semi")
    T.assert_eq(#calls, 0, "a path with a `;`")
    -- `?` stands for the module's name. Windows has no such file names.
    if not Platform.windows then
      local mark = file("what?/mod.lua", "return 'mark'\n")
      T.assert_eq(assert(Source.load(mark))(), "mark")
      T.assert_eq(#calls, 0, "a path with a `?`")
    end
  end)
end)

-- A plugin given as `./name` has relative paths. Rex's searcher looks one up in the working
-- directory, as `loadfile` does, so it gets the path as it is.
T.test("a relative path goes to the searcher as it is", function()
  with_searcher(function()
    return function()
      return "from the searcher"
    end
  end, function(calls)
    T.assert_eq(assert(Source.load("./rel/lua/rel/init.lua"))(), "from the searcher")
    T.assert_eq(#calls, 1)
    T.assert_eq(calls[1].path, "./rel/lua/rel/init.lua", "package.path was the path as given")
  end)
  -- This file's own path is relative when the interpreter was given a relative one.
  if not Platform.is_abs(script_path) then
    with_searcher(nil, function(calls)
      local chunk = assert(Source.load(script_path))
      T.assert_eq(#calls, 1, "the host's searcher was asked")
      T.assert_eq(debug.getinfo(chunk, "S").source, debug.getinfo(assert(loadfile(script_path)), "S").source)
    end)
  end
end)

T.test("note has the searcher read a file and never runs it", function()
  local path = file("noted/meta.lua", "_G.__source_noted = true\nreturn {}\n")
  _G.__source_noted = nil
  with_searcher(nil, function(calls)
    T.assert_eq(Source.note(path), true)
    T.assert_eq(#calls, 1, "the searcher read it")
    T.assert_eq(calls[1].path, path)
  end)
  T.assert_eq(_G.__source_noted, nil, "the file never ran")
  T.assert_eq(Source.note(Util.join(T.tmp, "noted", "missing.lua")), false, "a missing file")
  T.assert_eq(Source.note(file("noted/broken.lua", "return {{\n")), false, "a file that doesn't compile")
end)

--- The lines `Source.did` recorded, as one text.
local function did()
  return table.concat(Source._did, " | ")
end

--- Whether `Source.did` recorded a line that starts with these fields.
local function did_line(...)
  local prefix = table.concat({ ... }, "\t")
  for _, line in ipairs(Source._did) do
    if line == prefix or line:sub(1, #prefix + 1) == prefix .. "\t" then
      return true
    end
  end
  return false
end

T.test("did records one line that is the same whenever the value is", function()
  Source.reset()
  T.assert_eq(Source.pending(), false, "nothing recorded yet")
  local one, other = {}, {}
  for _, k in ipairs({ "a", "b", "c", "d", "e", "f" }) do
    one[k] = k:upper()
  end
  for _, k in ipairs({ "f", "e", "d", "c", "b", "a" }) do
    other[k] = k:upper()
  end
  Source.did("key", "p", "ctrl+a", "act", one)
  Source.did("key", "p", "ctrl+a", "act", other)
  T.assert_eq(Source._did[1], Source._did[2], "a table's entries in the order of their keys")
  T.assert_eq(Source._did[1], 'key\t"p"\t"ctrl+a"\t"act"\t{"a"="A","b"="B","c"="C","d"="D","e"="E","f"="F"}')
  T.assert_eq(Source.pending(), true)

  Source.reset()
  Source.did("action", "p", "act", { name = "act", run = function() end, nested = { 1, { x = true } } })
  T.assert_eq(Source._did[1], 'action\t"p"\t"act"\t{"name"="act","nested"={1=1,2={"x"=true}},"run"=function}')

  -- Nothing in a line ends it or starts another field, and two texts never come out the same.
  Source.reset()
  Source.did("key", "p", "a\nb\tc", 'say "hi"', nil)
  Source.did("key", "p", "a\\010b\\009c", "say \\034hi\\034", nil)
  T.assert_eq(Source._did[1], 'key\t"p"\t"a\\010b\\009c"\t"say \\034hi\\034"\tnil')
  T.assert_true(Source._did[1] ~= Source._did[2], "a text with an escape in it isn't the text it stands for")
  for _, line in ipairs(Source._did) do
    T.assert_true(not line:find("[%z\1-\8\10-\31\127]"), "no control character but the tabs between fields")
  end

  -- A table inside itself ends.
  Source.reset()
  local loop = { name = "loop" }
  loop.self = loop
  Source.did("mode", "p", "m", loop)
  T.assert_eq(Source._did[1], 'mode\t"p"\t"m"\t{"name"="loop","self"=...}')
  Source.reset()
  T.assert_eq(#Source._did, 0, "reset forgets")
end)

--- The files in `dir`, as names in order.
local function names_in(dir)
  local names = {}
  for _, path in ipairs(Fs.list_files(dir)) do
    names[#names + 1] = Util.basename(path)
  end
  table.sort(names)
  return names
end

--- Record `load` for each of `plugins`, as a config load that loaded them would.
local function record(plugins)
  Source.reset()
  for _, name in ipairs(plugins) do
    Source.did("load", name)
  end
end

--- A stand-in for Rex's searcher that reads the file it is asked for and compiles nothing.
--- `seen` gets what each file said when it was read (false for a file that wasn't there).
local function reading(seen)
  return function()
    local text = Fs.read_file(package.path)
    seen[#seen + 1] = text or false
    return text and function() end or "\n\tno file"
  end
end

T.test("publish has the searcher read a file named after the record's SHA-256, with nothing else in it", function()
  local dir = Util.join(T.tmp, "pub", "state", "config-load")
  Source.reset()
  Source.did("key", "p", "ctrl+a", "send", { text = "a secret token" })
  Source.did("set", "p", "some.setting", { command = { "/bin/secret-tool" } })
  local digest = Source.digest()
  T.assert_true(#digest == 64 and digest:match("^[0-9a-f]+$") ~= nil, "a SHA-256: " .. digest)
  local seen = {}
  with_searcher(reading(seen), function(calls)
    local ok, err = Source.publish(dir)
    T.assert_true(ok, "published: " .. tostring(err))
    T.assert_eq(#calls, 1, "the searcher read one file")
    T.assert_eq(calls[1].path, Util.join(dir, digest .. ".lua"), "the one named after the record")
  end)
  T.assert_eq(Source.pending(), false, "Rex has what was recorded")
  T.assert_eq(table.concat(names_in(dir), " "), digest .. ".lua", "one file")
  local text = seen[1]
  T.assert_true(type(text) == "string", "the file was there when the searcher read it")
  T.assert_true(text:find("-- " .. digest .. "\n", 1, true), "it holds the SHA-256: " .. text)
  for _, word in ipairs({ "secret", "ctrl+a", "some.setting", "send" }) do
    T.assert_true(not text:find(word, 1, true), "and nothing of what was recorded (" .. word .. ")")
  end
  for line in text:gmatch("[^\n]+") do
    T.assert_eq(line:sub(1, 2), "--", "every line is a comment")
  end
  local chunk = assert(loadfile(Util.join(dir, digest .. ".lua")))
  T.assert_eq(chunk(), nil, "it compiles, and running it does nothing")

  Source.did("load", "d")
  T.assert_eq(Source.pending(), true, "something new since the last publish")
  Source.reset()
end)

T.test("the same record gives the same file, and another record another one", function()
  local dir = Util.join(T.tmp, "same", "config-load")
  local function publish(plugins)
    record(plugins)
    with_searcher(reading({}), function()
      assert(Source.publish(dir))
    end)
    return Source.digest()
  end
  local first = publish({ "b", "a", "c" })
  T.assert_eq(publish({ "b", "a", "c" }), first, "the same things in the same order")
  T.assert_eq(table.concat(names_in(dir), " "), first .. ".lua")
  local second = publish({ "a", "b" })
  T.assert_true(second ~= first, "something else happened")
  local both = { first .. ".lua", second .. ".lua" }
  table.sort(both)
  T.assert_eq(table.concat(names_in(dir), " "), table.concat(both, " "), "a load removes nothing")
  record({})
  T.assert_true(Source.digest() ~= second and Source.digest() ~= first, "nothing recorded is a record too")
  Source.reset()
end)

-- Rex tries the bindings of a key in the order they were registered, so two plugins that bind
-- the same key swap when their order does, and nothing else about the load is different.
T.test("the same things in another order are another record", function()
  local function digest_of(order)
    Source.reset()
    for _, name in ipairs(order) do
      Source.did("key", name, "ctrl+cmd+5", name .. "_act", nil)
    end
    return Source.digest()
  end
  local one = digest_of({ "first", "second" })
  T.assert_true(digest_of({ "second", "first" }) ~= one, "the other plugin's key is registered first")
  T.assert_eq(digest_of({ "first", "second" }), one, "the same order again is the same record")
  Source.reset()
end)

T.test("publish writes the file only when it isn't there or says something else", function()
  local dir = Util.join(T.tmp, "once", "config-load")
  local real_write = Fs.write_file
  local writes = 0
  ---@diagnostic disable-next-line: duplicate-set-field
  Fs.write_file = function(...)
    writes = writes + 1
    return real_write(...)
  end
  local ok, err = pcall(function()
    local seen = {}
    with_searcher(reading(seen), function(calls)
      record({ "a" })
      local path = Util.join(dir, Source.digest() .. ".lua")
      assert(Source.publish(dir))
      local first = writes
      T.assert_true(first >= 1, "the first publish writes the file")
      local text = Fs.read_file(path)
      record({ "a" })
      assert(Source.publish(dir))
      T.assert_eq(writes, first, "the same record again writes nothing")
      T.assert_eq(#calls, 2, "but the searcher reads the file at every load")

      -- A file under the record's name that says something else isn't the record.
      assert(real_write(path, "-- not this\n"))
      assert(Source.publish(dir))
      T.assert_eq(writes, first + 1, "it is written again")
      T.assert_eq(seen[#seen], text, "before the searcher reads it")
    end)
  end)
  Fs.write_file = real_write
  Source.reset()
  if not ok then
    error(err, 0)
  end
end)

-- Loads share the state directory: two servers, or a server and `rex config check`. A load
-- that did something else publishes between this load's write and Rex's read of its file.
T.test("another load's record never stands in for this load's", function()
  local dir = Util.join(T.tmp, "race", "config-load")
  record({ "old" })
  local old_path = Util.join(dir, Source.digest() .. ".lua")
  with_searcher(reading({}), function()
    assert(Source.publish(dir))
  end)
  local old_text = Fs.read_file(old_path)

  --- Publish what a load that loaded `plugins` did, while another load that did what the load
  --- before did publishes just before Rex reads. Returns what Rex read, each time it read.
  local function publish_beside_the_other(plugins)
    record(plugins)
    local mine = Source.digest()
    local other_load = false
    local seen = {}
    with_searcher(function()
      if other_load then
        -- The other load's own Rex.
        return function() end
      end
      local lines, published, path = Source._did, Source._published, package.path
      other_load = true
      record({ "old" })
      assert(Source.publish(dir))
      Source._did, Source._published, other_load, package.path = lines, published, false, path
      return reading(seen)()
    end, function(calls)
      local ok, err = Source.publish(dir)
      T.assert_true(ok, "published: " .. tostring(err))
      T.assert_eq(calls[1].path, Util.join(dir, mine .. ".lua"), "Rex is asked for this load's file")
    end)
    local text = seen[#seen]
    T.assert_true(type(text) == "string" and text:find("-- " .. mine .. "\n", 1, true), "Rex read what this load did")
    T.assert_true(text ~= old_text, "and not what the other one did")
    return seen
  end

  -- The other load's file is there already: it writes nothing.
  local seen = publish_beside_the_other({ "new" })
  T.assert_eq(#seen, 1, "Rex read this load's file the first time")

  -- The other load's file isn't there yet: it writes it, next to this load's.
  os.remove(old_path)
  seen = publish_beside_the_other({ "newer" })
  T.assert_eq(#seen, 1, "Rex read this load's file the first time")
  T.assert_eq(Fs.read_file(old_path), old_text, "and the other load's file is its own")
  Source.reset()
end)

-- A run tidies the directory before it asks for a reload (`Source.prune`), whatever another
-- server's load is doing at that moment.
T.test("publish writes its file again when it was removed before Rex read it", function()
  local dir = Util.join(T.tmp, "removed", "config-load")
  record({ "a" })
  local path = Util.join(dir, Source.digest() .. ".lua")
  local removals = 1
  local seen = {}
  with_searcher(function()
    if removals > 0 then
      removals = removals - 1
      os.remove(path)
    end
    return reading(seen)()
  end, function(calls)
    local ok, err = Source.publish(dir)
    T.assert_true(ok, "published: " .. tostring(err))
    T.assert_eq(#calls, 2, "the searcher was asked again")
    T.assert_eq(seen[1], false, "the first time there was no file")
    T.assert_true(type(seen[2]) == "string", "the second time it was back")
  end)
  T.assert_eq(Source.pending(), false)

  -- It doesn't go on for ever.
  record({ "a" })
  removals = 100
  with_searcher(function()
    removals = removals - 1
    os.remove(path)
    return reading(seen)()
  end, function(calls)
    local ok, err = Source.publish(dir)
    T.assert_eq(ok, false)
    T.assert_true(tostring(err):find("did not read", 1, true), tostring(err))
    T.assert_eq(#calls, Source.PUBLISH_TRIES)
    T.assert_eq(Source.pending(), true, "the record is still owed")
  end)
  Source.reset()
end)

T.test("prune removes every record, and nothing else", function()
  local dir = Util.join(T.tmp, "tidy", "config-load")
  local kept = {
    "notes.lua", -- not named like a record
    ("0123456789abcdef"):rep(4) .. ".lua.tmp.1.2", -- a record a load is still writing
    ("0123456789abcdef"):rep(4) .. ".txt",
    ("g"):rep(64) .. ".lua", -- 64 characters that aren't a SHA-256
  }
  file("tidy/config-load/" .. ("0123456789abcdef"):rep(4) .. ".lua", "-- some load's\n")
  for _, name in ipairs(kept) do
    file("tidy/config-load/" .. name, "-- keep\n")
  end
  record({ "a" })
  with_searcher(reading({}), function()
    assert(Source.publish(dir))
  end)
  T.assert_eq(#names_in(dir), #kept + 2, "a load's own record, and the one that was there")

  T.assert_eq(Source.prune(dir), 2, "both records")
  table.sort(kept)
  T.assert_eq(table.concat(names_in(dir), " "), table.concat(kept, " "), "only the records are gone")
  T.assert_eq(Source.prune(dir), 0, "nothing left to remove")
  T.assert_eq(Source.prune(Util.join(T.tmp, "tidy", "no-such-directory")), 0, "a directory that isn't there")

  -- The load that follows writes the record it needs.
  record({ "a" })
  with_searcher(reading({}), function()
    assert(Source.publish(dir))
  end)
  T.assert_true(Fs.fast_file_exists(Util.join(dir, Source.digest() .. ".lua")), "the record is back")
  Source.reset()
end)

T.test("publish says why Rex doesn't have the record", function()
  record({ "a" })
  -- A file where the directory should be: nothing can be written under it.
  local blocker = file("blocked/state", "a file\n")
  with_searcher(reading({}), function(calls)
    local ok, err = Source.publish(Util.join(blocker, "config-load"))
    T.assert_eq(ok, false)
    T.assert_true(tostring(err):find("could not write", 1, true), tostring(err))
    T.assert_eq(#calls, 0, "the searcher isn't given a file that couldn't be written")
    T.assert_eq(Source.pending(), true, "the record is still owed")
  end)

  local real = loaders[2]
  loaders[2] = false
  local ran, ok, err = pcall(Source.publish, Util.join(T.tmp, "unread", "config-load"))
  loaders[2] = real
  T.assert_true(ran, tostring(ok))
  T.assert_eq(ok, false, "no searcher to read it")
  T.assert_true(tostring(err):find("did not read", 1, true), tostring(err))
  T.assert_eq(Source.pending(), true)
  Source.reset()
end)

-- What decides that a plugin gets its declared actions and keys, runs its `init`, or loads is
-- in no file that Rex reads, so the handlers and the loader record each of those.
T.test("setup records what it registers and runs for each plugin", function()
  local base = Util.join(T.tmp, "does")
  local function dir(name)
    file("does/" .. name .. "/README.md", "# " .. name .. "\n")
    return Util.join(base, name)
  end
  local wanted = false
  local function spec()
    return {
      {
        dir = dir("lz"),
        name = "lz",
        lazy = true,
        init = function() end,
        cond = function()
          return wanted
        end,
        actions = { { name = "lz_act", title = "Lz", run = function() end } },
        keys = { { "ctrl+cmd+5", "lz_act", args = { n = 1 } } },
      },
      {
        dir = dir("eg"),
        name = "eg",
        -- Declared keys make a plugin lazy unless it says otherwise.
        lazy = false,
        config = function() end,
        settings = { ["resume.trust.eg"] = { command = { "/bin/sh" } } },
        keys = { { "ctrl+cmd+4", "pane.close" } },
      },
      -- Not installed: its directory isn't there.
      {
        dir = Util.join(base, "missing"),
        name = "gone",
        init = function() end,
        keys = { { "ctrl+cmd+3", "pane.close" } },
      },
    }
  end

  clutch.setup(spec(), T.options(base))
  T.assert_true(not did_line("init", '"lz"') and not did_line("action", '"lz"'), "`cond` is false: nothing for lz")
  T.assert_true(did_line("load", '"eg"'), "eg loaded: " .. did())
  T.assert_true(did_line("set", '"eg"', '"resume.trust.eg"', '{"command"={1="/bin/sh"}}'), "its setting")
  T.assert_true(did_line("key", '"eg"', '"ctrl+cmd+4"', '"pane.close"', "nil"), "its key")
  T.assert_true(did_line("init", '"gone"'), "`init` runs for a plugin that isn't installed")
  T.assert_true(not did_line("key", '"gone"') and not did_line("load", '"gone"'), "which gets nothing else")
  local first = did()

  clutch.setup(spec(), T.options(base))
  T.assert_eq(did(), first, "the same load again records the same, once, in the same order")

  wanted = true
  clutch.setup(spec(), T.options(base))
  T.assert_true(did_line("init", '"lz"'), "`cond` is true: lz's init ran")
  T.assert_true(did_line("action", '"lz"', '"lz_act"'), "its action is registered")
  T.assert_true(did_line("key", '"lz"', '"ctrl+cmd+5"', '"lz_act"', '{"n"=1}'), "and its key, with the arguments")
  T.assert_true(not did_line("load", '"lz"'), "a lazy plugin isn't loaded")

  clutch.load("lz")
  T.assert_true(did_line("load", '"lz"'), "until something loads it")

  clutch.setup({ { dir = dir("md"), name = "md", modes = { ["source-spec-mode"] = {} } } }, T.options(base))
  T.assert_true(did_line("mode", '"md"', '"source-spec-mode"', "{}"), "a mode: " .. did())
  T.assert_true(not did_line("load", '"lz"'), "and nothing of the load before")

  -- Rex's hash is the only reader: outside a config load under Rex nothing is written.
  T.assert_eq(#Fs.list_files(Loader.did_dir()), 0, "no record file from a script or a standalone Lua")
  Source.reset()
end)

T.finish()
