-- `clutch.core.source`: compiling a Lua file through the host's own module searcher (the second
-- `package.loaders` entry, with `package.path` set to the file for the call), which is how Rex
-- comes to count the file as part of the config; and falling back to `loadfile` wherever the
-- searcher gives no chunk. What Rex's hash then covers is tests/config_hash_spec.lua's.
--
--   tests/run.sh rex tests/source_spec.lua
--   luajit tests/source_spec.lua
--   lua5.4 tests/source_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Platform = require("clutch.core.platform")
local Source = require("clutch.core.source")
local Util = require("clutch.core.util")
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
    Source.load("relative/mod.lua")
    T.assert_eq(#calls, 0, "a relative path")
    -- `?` stands for the module's name. Windows has no such file names.
    if not Platform.windows then
      local mark = file("what?/mod.lua", "return 'mark'\n")
      T.assert_eq(assert(Source.load(mark))(), "mark")
      T.assert_eq(#calls, 0, "a path with a `?`")
    end
  end)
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

T.finish()
