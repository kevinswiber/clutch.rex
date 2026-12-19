-- security.strict_lockfile: module reads during config load. See strict_read_active_spec.lua
-- for later reads and strict_read_lazy_spec.lua for lazy activations and plugin/*.lua.
-- tests/helpers/strict.lua explains how these suites tell the config load from later.
--
-- clutch-test: config-load (tests/run.sh runs this file with `rex config check`; see AGENTS.md)
--
--   rex config check tests/strict_read_spec.lua
--   luajit tests/strict_read_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

-- The coroutine library before anything here calls setup().
local coroutine_before = { resume = coroutine.resume, wrap = coroutine.wrap, create = coroutine.create }

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Loader = require("clutch.core.loader")
local Util = require("clutch.core.util")
local TestGit = require("helpers.git")
local T = require("helpers.strict").new("strict_read")
local marks = _G --[[@as table<string, any>]] -- markers set by plugin code that tests load

io.stderr:write("Running clutch.rex strict_lockfile module read tests in " .. _VERSION .. "...\n")

-- Module reads during the config load --------------------------------------------------------

T.test("during the config load, a module read compares HEAD and starts no git process", function()
  local dir, load, main = T.fixture("cfgload")
  load()
  T.assert_true(Config.plugins.cfgload._.loaded ~= nil)
  local calls = T.git_calls(function()
    T.assert_eq(require(main .. ".extra").v, 1)
  end)
  T.assert_eq(#calls, 0, "git calls for a read inside the config chunk: " .. Util.inspect(calls))

  -- setup() leaves the coroutine library alone.
  T.assert_true(coroutine.resume == coroutine_before.resume, "coroutine.resume replaced")
  T.assert_true(coroutine.wrap == coroutine_before.wrap, "coroutine.wrap replaced")
  T.assert_true(coroutine.create == coroutine_before.create, "coroutine.create replaced")

  -- A coroutine run during the config load has its own stack, so its reads get the per-file
  -- check: a clean module loads (with git), an edited one is refused.
  load()
  local extra = Util.join(dir, "lua", main, "extra.lua")
  -- Rex's searcher may see the file for hashing. Its chunk must never supply the result.
  local searcher, noted = package.loaders[2], false
  package.loaders[2] = function(name)
    if package.path == extra then
      noted = true
      return function()
        return { v = 99 }
      end
    end
    return searcher(name)
  end
  local inside, vok, v
  calls = T.git_calls(function()
    coroutine.wrap(function()
      inside = Loader.in_config_load()
      vok, v = pcall(function()
        return require(main .. ".extra").v
      end)
    end)()
  end)
  package.loaders[2] = searcher
  T.assert_eq(noted, type(rex) == "table", "only Rex needs the file for its config hash")
  T.assert_eq(inside, false, "a coroutine doesn't count as the config load")
  T.assert_true(vok, tostring(v))
  T.assert_eq(v, 1, "only the verified bytes ran")
  T.assert_eq(table.concat(calls, " "), "ls-tree cat-file", Util.inspect(calls))
  load()
  Fs.write_file(extra, "_G.__cfgload_ran = true\nreturn { v = 2 }\n")
  local cok, cerr
  coroutine.wrap(function()
    cok, cerr = pcall(require, main .. ".extra")
  end)()
  T.assert_true(not cok, "an edited module read from a coroutine must not load")
  T.assert_true(tostring(cerr):find("strict_lockfile", 1, true), tostring(cerr))
  T.assert_eq(marks.__cfgload_ran, nil)
  TestGit.run(dir, { "checkout", "-q", "--", "." })

  -- This time the coroutine calls setup() itself. Rex reports its entry function as a
  -- main chunk, but the first read on that same stack still needs the locked blob.
  coroutine.wrap(function()
    load()
    local checked = T.git_calls(function()
      T.assert_eq(require(main .. ".extra").v, 1)
    end)
    T.assert_eq(table.concat(checked, " "), "ls-tree cat-file", Util.inspect(checked))
    T.assert_eq(Loader._config_chunk, nil)
    T.assert_eq(Loader.in_config_load(), false)
  end)()

  -- HEAD moved after the plugin loaded: refused without a git process.
  load()
  T.assert_true(Loader.in_config_load(), "setup on the main thread records the config again")
  Fs.write_file(Util.join(dir, "lua", main, "extra.lua"), "_G.__cfgload_ran = true\nreturn { v = 3 }\n")
  TestGit.run(dir, { "commit", "-q", "-am", "drift" })
  local ok, err = pcall(require, main .. ".extra")
  T.assert_true(not ok, "a module from a moved HEAD must not load")
  T.assert_true(tostring(err):find("strict_lockfile", 1, true), tostring(err))
  T.assert_eq(marks.__cfgload_ran, nil)
end)

T.finish()
