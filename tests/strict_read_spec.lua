-- security.strict_lockfile: the recheck of each module a plugin reads after it loaded, during the
-- config load and after it. Lazy activations and plugin/*.lua files are in
-- tests/strict_read_lazy_spec.lua. (tests/helpers/strict.lua explains how these suites tell the
-- config load from later.)
--
-- clutch-test: config-load (tests/run.sh runs this file with `rex config check`; see AGENTS.md)
--
--   rex config check tests/strict_read_spec.lua
--   luajit tests/strict_read_spec.lua
--   lua5.4 tests/strict_read_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Util = require("clutch.core.util")
local TestGit = require("helpers.git")
local clutch = require("clutch")
local T = require("helpers.strict").new("strict_read")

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

  -- HEAD moved after the plugin loaded: refused without a git process.
  load()
  Fs.write_file(Util.join(dir, "lua", main, "extra.lua"), "_G.__cfgload_ran = true\nreturn { v = 3 }\n")
  TestGit.run(dir, { "commit", "-q", "-am", "drift" })
  local ok, err = pcall(require, main .. ".extra")
  T.assert_true(not ok, "a module from a moved HEAD must not load")
  T.assert_true(tostring(err):find("strict_lockfile", 1, true), tostring(err))
  T.assert_eq(_G.__cfgload_ran, nil)
end)

T.test("a coroutine counts as the config load only while the config load resumes it", function()
  local Loader = require("clutch.core.loader")
  Loader.record_config_chunk()
  T.assert_true(Loader._config_chunk ~= nil, "this file's main chunk is the config")
  T.assert_eq(Loader.in_config_load(), true)
  local seen = {}
  coroutine.wrap(function()
    seen[#seen + 1] = Loader.in_config_load()
    -- One coroutine resumed from another that the config load resumed.
    local inner = coroutine.create(function()
      seen[#seen + 1] = Loader.in_config_load()
    end)
    coroutine.resume(inner)
  end)()
  T.assert_eq(table.concat({ tostring(seen[1]), tostring(seen[2]) }, " "), "true true")

  -- Created during the config load, resumed during it and again after it.
  local co = coroutine.create(function()
    coroutine.yield(Loader.in_config_load())
    return Loader.in_config_load()
  end)
  local _, during = coroutine.resume(co)
  T.assert_eq(during, true)
  local ok, rok, after = T.at_runtime(coroutine.resume, co)
  T.assert_true(ok and rok, tostring(rok))
  T.assert_eq(after, false, "a coroutine resumed after the config load is not part of it")

  -- coroutine.wrap still reports errors with their position.
  local wok, werr = pcall(coroutine.wrap(function()
    error("boom")
  end))
  T.assert_true(not wok and tostring(werr):find("boom", 1, true), tostring(werr))
end)

-- Module reads after the config load ---------------------------------------------------------

T.test("after the config load, each new module read from an active plugin is checked", function()
  local dir, load, main = T.fixture("active", { files = { ["lua/active_main/more.lua"] = "return { v = 5 }\n" } })
  local extra = Util.join(dir, "lua", main, "extra.lua")

  load()
  local vok, v
  local calls = T.git_calls(function()
    vok, v = T.at_runtime(function()
      return require(main .. ".extra").v
    end)
  end)
  T.assert_true(vok, tostring(v))
  T.assert_eq(v, 1)
  -- The locked commit's tree once per plugin, then one git call per new module read.
  T.assert_eq(table.concat(calls, " "), "ls-tree cat-file", Util.inspect(calls))
  calls = T.git_calls(function()
    vok, v = T.at_runtime(function()
      return require(main .. ".more").v
    end)
  end)
  T.assert_true(vok, tostring(v))
  T.assert_eq(v, 5)
  T.assert_eq(table.concat(calls, " "), "cat-file", Util.inspect(calls))

  -- A tracked module edited after the plugin loaded.
  load()
  Fs.write_file(extra, "_G.__active_extra_ran = true\nreturn { v = 2 }\n")
  local ok, err = T.at_runtime(require, main .. ".extra")
  T.assert_true(not ok, "an edited module must not load")
  T.assert_true(tostring(err):find("strict_lockfile", 1, true), tostring(err))
  T.assert_eq(_G.__active_extra_ran, nil, "the edited module must not run")
  T.assert_true(Config.plugins.active._.error ~= nil, "the plugin records the error")
  TestGit.run(dir, { "checkout", "-q", "--", "." })

  -- An edited module whose index entry says to assume it unchanged.
  load()
  TestGit.run(dir, { "update-index", "--assume-unchanged", "lua/" .. main .. "/extra.lua" })
  Fs.write_file(extra, "_G.__active_extra_ran = true\nreturn { v = 4 }\n")
  ok = T.at_runtime(require, main .. ".extra")
  T.assert_true(not ok, "an assume-unchanged module that was edited must not load")
  T.assert_eq(_G.__active_extra_ran, nil)
  TestGit.run(dir, { "update-index", "--no-assume-unchanged", "lua/" .. main .. "/extra.lua" })
  TestGit.run(dir, { "checkout", "-q", "--", "." })

  -- A module that isn't in the locked commit.
  load()
  Fs.write_file(Util.join(dir, "lua", main, "planted.lua"), "_G.__planted_ran = true\nreturn {}\n")
  ok = T.at_runtime(require, main .. ".planted")
  T.assert_true(not ok, "an untracked module must not load")
  T.assert_eq(_G.__planted_ran, nil)
  os.remove(Util.join(dir, "lua", main, "planted.lua"))
end)

T.finish()
