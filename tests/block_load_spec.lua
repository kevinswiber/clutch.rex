-- Block plugins at a real config load: `setup()` as the config chunk declares a plugin's block
-- with one entry, deciding with file reads only; a `setup()` in a coroutine declares nothing. A
-- second `setup()` in the same load declares no name again and keeps what the first declared,
-- and a Rex without block plugins is noted once. `Block._declare` stands in for `rex.plugin`, so
-- no program is declared to Rex.
--
-- clutch-test: config-load (tests/run.sh runs this file with `rex config check`; see AGENTS.md)
--
--   rex config check tests/block_load_spec.lua
--   luajit tests/block_load_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Block = require("clutch.core.block")
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local clutch = require("clutch")

io.stderr:write("Running clutch.rex block plugin (load) tests in " .. _VERSION .. "...\n")

-- On Windows every block is refused before anything else is looked at.
if Platform.windows then
  io.stderr:write("  SKIP  block plugins: clutch.rex declares none on Windows, which tests/win_spec.lua checks\n")
  return
end

local T = require("helpers.build").new("block_load")

local calls = {}
--- Every name declared in this file, which is one config load.
local declared = {}
Block._declare = function(entry)
  calls[#calls + 1] = entry
  declared[entry.name] = (declared[entry.name] or 0) + 1
end

local SHA = string.rep("c", 40)

--- Two installed plugins, made without git: `built` declares a build that clutch.rex ran for
--- its commit, `plain` has none. Returns the spec, the options and the plugin root.
local function fixture(label)
  local opts = T.options(Util.join(T.tmp, label))
  for _, name in ipairs({ "built", "plain" }) do
    local dir = Util.join(opts.root, name)
    assert(Fs.write_file(Util.join(dir, ".git", "HEAD"), SHA .. "\n"))
    assert(Fs.write_file(Util.join(dir, "bin", "block"), "#!/bin/sh\nexit 0\n"))
  end
  assert(
    Fs.write_file(
      Util.join(opts.state_dir, "builds.json"),
      assert(Util.json_encode({ built = { commit = SHA, build = "make block", ok = true, time = 1700000000 } }))
    )
  )
  local spec = {
    { url = "file:///nowhere/built", name = "built", build = "make block", block = "bin/block" },
    { url = "file:///nowhere/plain", name = "plain", block = { program = "bin/block", args = { "--x" } } },
  }
  return spec, opts
end

T.test("setup() as the config declares each block once, deciding without a process", function()
  local spec, opts = fixture("load")
  -- Count the processes started while the blocks are decided and declared.
  local inside, started = false, 0
  local exec, start, declare_all = Process.exec, Process.start, Block.declare_all
  Process.exec = function(...)
    if inside then
      started = started + 1
    end
    return exec(...)
  end
  Process.start = function(...)
    if inside then
      started = started + 1
    end
    return start(...)
  end
  Block.declare_all = function(loader)
    inside = true
    local ok, err = pcall(declare_all, loader)
    inside = false
    if not ok then
      error(err, 0)
    end
  end
  calls = {}
  local ok, err = pcall(clutch.setup, spec, opts)
  Process.exec, Process.start, Block.declare_all = exec, start, declare_all
  assert(ok, err)

  T.assert_eq(#calls, 2, Util.inspect(calls))
  T.assert_eq(calls[1].name, "clutch.built")
  T.assert_eq(calls[1].command[1], Util.join(opts.root, "built", "bin", "block"))
  T.assert_true(Platform.is_abs(calls[1].command[1]), calls[1].command[1])
  T.assert_eq(calls[1].env.CLUTCH_BLOCK_STAMP, SHA .. ".1700000000")
  T.assert_eq(calls[2].name, "clutch.plain")
  T.assert_eq(table.concat(calls[2].command, " ", 2), "--x")
  T.assert_eq(calls[2].env.CLUTCH_BLOCK_STAMP, SHA)
  T.assert_true(Config.plugins.built._.block.declared, "Status can say it was declared")
  T.assert_eq(started, 0, "no process started")
end)

T.test("a setup() in a coroutine declares nothing", function()
  -- The loader records no config chunk in a coroutine (decision 24), and `Block.declare_all`
  -- asks `coroutine.running()` itself as well. The first test shows that the config chunk
  -- declares.
  local spec, opts = fixture("late")
  calls = {}
  -- Rex runs an action or an event from its own loop. A coroutine has a stack of its own.
  local ok, err = coroutine.resume(coroutine.create(function()
    clutch.setup(spec, opts)
  end))
  T.assert_true(ok, tostring(err))
  T.assert_eq(#calls, 0)
  T.assert_eq(Config.plugins.built._.block, nil)
end)

T.test("a second setup() in the same config load declares no name again and keeps what it declared", function()
  -- Rex keeps the first entry with a name, so a fallback setup() can't replace it. The first test
  -- in this file declared both names in this load already.
  local spec, opts = fixture("again")
  local logs = {}
  local log = Util.log
  Util.log = function(level, msg)
    logs[#logs + 1] = level .. " " .. msg
  end
  local ok, err = pcall(function()
    clutch.setup(spec, opts)
    clutch.setup(spec, opts)
  end)
  Util.log = log
  assert(ok, err)
  T.assert_eq(declared["clutch.built"], 1, Util.inspect(declared))
  T.assert_eq(declared["clutch.plain"], 1, Util.inspect(declared))
  for _, name in ipairs({ "built", "plain" }) do
    local state = Config.plugins[name]._.block
    T.assert_eq(
      Util.inspect(state),
      Util.inspect({ name = "clutch." .. name, program = "bin/block", declared = true }),
      "Status says what Rex has"
    )
  end
  for _, line in ipairs(logs) do
    T.assert_true(not line:find("block", 1, true), "nothing about blocks is logged: " .. line)
  end

  -- A later setup() that changes one block and leaves the other out: Rex still has both.
  clutch.setup({
    {
      url = "file:///nowhere/built",
      name = "built",
      build = "make block",
      block = { program = "bin/block", args = { "--other" } },
    },
    { url = "file:///nowhere/plain", name = "plain", block = false },
  }, opts)
  T.assert_eq(declared["clutch.built"], 1, Util.inspect(declared))
  T.assert_eq(declared["clutch.plain"], 1, Util.inspect(declared))
  for _, name in ipairs({ "built", "plain" }) do
    T.assert_eq(
      Util.inspect(Config.plugins[name]._.block),
      Util.inspect({ name = "clutch." .. name, program = "bin/block", declared = true }),
      "Status still says what Rex has for " .. name
    )
  end
end)

T.test("a Rex without block plugins is noted once in a config load with two setup() calls", function()
  local spec, opts = fixture("unsupported")
  -- Names no earlier test declared in this load.
  spec[1].name, spec[2].name = "built2", "plain2"
  spec[1].url, spec[2].url = "file:///nowhere/built2", "file:///nowhere/plain2"
  for _, name in ipairs({ "built2", "plain2" }) do
    local dir = Util.join(opts.root, name)
    assert(Fs.write_file(Util.join(dir, ".git", "HEAD"), SHA .. "\n"))
    assert(Fs.write_file(Util.join(dir, "bin", "block"), "#!/bin/sh\nexit 0\n"))
  end
  local logs = {}
  local log, declare = Util.log, Block._declare
  Util.log = function(level, msg)
    logs[#logs + 1] = level .. " " .. msg
  end
  Block._declare = false
  local ok, err = pcall(function()
    clutch.setup(spec, opts)
    clutch.setup(spec, opts)
  end)
  Util.log, Block._declare = log, declare
  assert(ok, err)
  local warned = 0
  for _, line in ipairs(logs) do
    if line:find("^warn Not starting the blocks of") then
      warned = warned + 1
    end
  end
  T.assert_eq(warned, 1, Util.inspect(logs))
  T.assert_true(Config.plugins.plain2._.block.unsupported, Util.inspect(Config.plugins.plain2._.block))
end)

T.test("Block.declare_all in a coroutine declares nothing, also when its loader says the config loads", function()
  -- The coroutine test above goes through the real loader, which already stops a coroutine
  -- before `declare_all`. This loader says yes everywhere, so only `declare_all`'s own check on
  -- `coroutine.running()` can keep a coroutine from declaring. The plugins are the last test's.
  local loader = {
    in_config_load = function()
      return true
    end,
    held_back_now = function()
      return false
    end,
    -- Another config load than this file's, so that no name counts as declared already.
    _config_chunk = {},
  }
  local saved = { Block._declared, Block._warned, Block._chunk }
  -- `built2` has no build record in its fixture, so it is refused with a warning either way.
  local log = Util.log
  Util.log = function() end
  calls = {}
  local ok, err = coroutine.resume(coroutine.create(function()
    Block.declare_all(loader)
  end))
  local in_coroutine = #calls
  -- The same call on the main thread declares `plain2`, so the loader is enough to declare.
  local main_ok, main_err = pcall(Block.declare_all, loader)
  Util.log = log
  Block._declared, Block._warned, Block._chunk = saved[1], saved[2], saved[3]
  T.assert_true(ok, tostring(err))
  T.assert_true(main_ok, tostring(main_err))
  T.assert_eq(in_coroutine, 0, Util.inspect(calls))
  T.assert_eq(#calls, 1, Util.inspect(calls))
  T.assert_eq(calls[1].name, "clutch.plain2")
end)

T.finish()
