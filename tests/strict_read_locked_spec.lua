-- security.strict_lockfile after the config load: a module read compiles the bytes of the file in
-- the locked commit or nothing (a staged edit, a tracked symlink, a change right after the
-- check), and a `rex do` script that calls setup isn't a config load. Only reads after the config
-- load are tested here, so this file runs as a `rex do` script. (tests/helpers/strict.lua
-- explains how these suites tell the config load from later.)
--
--   tests/run.sh rex tests/strict_read_locked_spec.lua
--   luajit tests/strict_read_locked_spec.lua
--   lua5.4 tests/strict_read_locked_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local TestGit = require("helpers.git")
local T = require("helpers.strict").new("strict_read_locked")
local marks = _G --[[@as table<string, any>]] -- markers set by plugin code that tests load

io.stderr:write("Running clutch.rex strict_lockfile locked-bytes tests in " .. _VERSION .. "...\n")

T.test("a rex do script that calls setup is not a config load", function()
  local Loader = require("clutch.core.loader")
  if type(rex) == "table" then
    require("clutch").setup({}, T.options(Util.join(T.tmp, "script")))
  else
    -- Outside Rex, stand in for what Rex gives a `rex do` script and not a config load.
    rex = { args = {} }
    local ok, err = pcall(Loader.record_config_chunk)
    ---@diagnostic disable-next-line: assign-type-mismatch -- clears the stand-in global
    rex = nil
    T.assert_true(ok, tostring(err))
  end
  T.assert_eq(Loader._config_chunk, nil, "a script's main chunk is not a config")
  T.assert_eq(Loader.in_config_load(), false)
end)

T.test("after the config load, a module read runs the locked bytes or nothing", function()
  local dir, load, main = T.fixture("locked", {
    files = { ["lua/locked_main/broken.lua"] = "return {\n" },
    links = { ["lua/locked_main/via.lua"] = "../../payload.txt" },
  })
  local extra = Util.join(dir, "lua", main, "extra.lua")

  T.assert_eq(TestGit.run(dir, { "remote", "get-url", "origin" }), "file://" .. Util.join(T.tmp, "locked", "remote"))

  -- A staged edit: the index agrees with the file, but the locked commit doesn't.
  load()
  Fs.write_file(extra, "_G.__locked_ran = true\nreturn { v = 2 }\n")
  TestGit.run(dir, { "add", "--", "lua/" .. main .. "/extra.lua" })
  local ok, err = T.at_runtime(require, main .. ".extra")
  T.assert_true(not ok, "a staged edit must not load")
  T.assert_true(tostring(err):find("strict_lockfile", 1, true), tostring(err))
  T.assert_eq(marks.__locked_ran, nil, "the staged edit must not run")
  TestGit.run(dir, { "reset", "-q", "--hard" })

  -- A tracked symlink, unchanged, to a file that isn't Lua (so the load-time check allows it).
  Fs.write_file(Util.join(dir, "payload.txt"), "_G.__locked_ran = true\nreturn {}\n")
  load()
  T.assert_true(Config.plugins.locked._.loaded ~= nil, tostring(Config.plugins.locked._.error))
  ok, err = T.at_runtime(require, main .. ".via")
  T.assert_true(not ok, "a module behind a tracked symlink must not load")
  T.assert_true(tostring(err):find("strict_lockfile", 1, true), tostring(err))
  T.assert_eq(marks.__locked_ran, nil, "the link's target must not run")
  os.remove(Util.join(dir, "payload.txt"))

  -- The file changes right after git checked it: what runs is what was checked.
  load()
  local orig = Process.exec
  Process.exec = function(argv, opts)
    local res, perr = orig(argv, opts)
    for _, a in ipairs(argv) do
      if a == "ls-files" or a == "cat-file" then
        Fs.write_file(extra, "_G.__locked_ran = true\nreturn { v = 3 }\n")
      end
    end
    return res, perr
  end
  local vok, v = T.at_runtime(function()
    return require(main .. ".extra").v
  end)
  Process.exec = orig
  T.assert_eq(marks.__locked_ran, nil, "a file changed after its check must not run")
  T.assert_true(vok, tostring(v))
  T.assert_eq(v, 1, "the checked bytes run")
  TestGit.run(dir, { "checkout", "-q", "--", "." })

  -- A checked module that doesn't compile reports the error `loadfile` would.
  load()
  local _, want = loadfile(Util.join(dir, "lua", main, "broken.lua"))
  assert(want, "broken.lua should not compile")
  ok, err = T.at_runtime(require, main .. ".broken")
  T.assert_true(not ok, "a module that doesn't compile fails")
  T.assert_true(tostring(err):find(want, 1, true), tostring(err) .. "\nwants: " .. tostring(want))
end)

T.test("after the config load, checked bytes compile the way loadfile compiles the file", function()
  local line = "return { line = debug.getinfo(1, 'l').currentline }\n"
  local files = {
    bom = "\239\187\191" .. line,
    shebang = "#!/usr/bin/env lua\n\n" .. line,
    both = "\239\187\191#!/usr/bin/env lua\n" .. line,
    hash_only = "#",
    hash_line = "#x\n" .. line,
    bom_only = "\239\187\191",
    shebang_error = "#!/usr/bin/env lua\nlocal a = 1\nreturn {\n",
  }
  local fixture_files = {}
  for name, content in pairs(files) do
    fixture_files["lua/prefix_main/" .. name .. ".lua"] = content
  end
  local dir, load, main = T.fixture("prefix", { files = fixture_files })
  for name in pairs(files) do
    local file = Util.join(dir, "lua", main, name .. ".lua")
    local want_chunk, want_err = loadfile(file)
    local want = want_chunk and want_chunk()
    if want_chunk and want == nil then
      want = true -- what require() gives for a module that returns nothing
    end
    load()
    local ok, got = T.at_runtime(require, main .. "." .. name)
    if want_chunk then
      T.assert_true(ok, name .. ": loadfile accepts it, so require must: " .. tostring(got))
      T.assert_eq(type(got), type(want), name)
      if type(want) == "table" then
        T.assert_eq(got.line, want.line, name .. ": line numbers match loadfile's")
      end
    else
      assert(want_err, name .. ": loadfile refused it without a message")
      T.assert_true(not ok, name .. ": loadfile refuses it, so require must: " .. Util.inspect(got))
      T.assert_true(tostring(got):find(want_err, 1, true), name .. ": " .. tostring(got) .. "\nwants: " .. want_err)
    end
  end
end)

T.finish()
