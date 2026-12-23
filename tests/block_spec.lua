-- Block plugins (`clutch.core.block`): which plugins get a `rex.plugin` entry at a config load,
-- what the entry holds, what the record says, and what is kept for Status and Health.
-- `Block._declare` stands in for `rex.plugin`, and a stand-in loader says that this is the
-- config load: in a `rex do` file nothing is. tests/block_load_spec.lua runs a real config load.
--
--   tests/run.sh rex tests/block_spec.lua
--   luajit tests/block_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Block = require("clutch.core.block")
local Builds = require("clutch.manage.builds")
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Loader = require("clutch.core.loader")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Source = require("clutch.core.source")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")

io.stderr:write("Running clutch.rex block plugin tests in " .. _VERSION .. "...\n")

-- On Windows every block is refused before anything else is looked at.
if Platform.windows then
  io.stderr:write("  SKIP  block plugins: clutch.rex declares none on Windows, which tests/win_spec.lua checks\n")
  return
end

local T = require("helpers.revision").new("block")
local eq, check = T.assert_eq, T.assert_true

--- Every entry handed to `rex.plugin`, in order.
local calls = {}
--- Entries with these names raise, as a broken `rex.plugin` would.
local raises = {}
local recorder = setmetatable({
  restart = function()
    error("nothing calls rex.plugin.restart", 0)
  end,
}, {
  __call = function(_, entry)
    if raises[entry.name] then
      error("refused " .. entry.name, 0)
    end
    calls[#calls + 1] = entry
  end,
})
Block._declare = recorder

--- The loader, except that this is the config load.
local loader = setmetatable({
  in_config_load = function()
    return true
  end,
}, { __index = Loader })

--- Declare as a config load would, from a fresh start. Returns the entries.
---@param with? table a loader
---@return table[]
local function declare(with)
  calls = {}
  Block.reset()
  Source.reset()
  Block.declare_all(with or loader)
  return calls
end

--- `Block.plan` from a fresh start: under a standalone Lua, `setup()` from this file's main chunk
--- is the config load, and declares already.
---@param p table
---@return RexPluginSpec? entry
---@return ClutchBlockState? state
local function plan(p)
  Block.reset()
  local entry, state = Block.plan(p, loader)
  return entry, state
end

--- What `fn` logs, as { level, message } pairs.
local function logged(fn)
  local logs = {}
  local log = Util.log
  Util.log = function(level, msg)
    logs[#logs + 1] = { level, msg }
  end
  local ok, err = pcall(fn)
  Util.log = log
  if not ok then
    error(err, 0)
  end
  return logs
end

local SHA1, SHA2 = string.rep("a", 40), string.rep("b", 40)
local PROGRAM = "#!/bin/sh\nexit 0\n"

--- A plugin directory under `opts.root` as a clone leaves it, made without git: `.git/HEAD`
--- holds `head`, and `files` (path -> content) are in it.
local function checkout(opts, name, head, files)
  local dir = Util.join(opts.root, name)
  assert(Fs.write_file(Util.join(dir, ".git", "HEAD"), head .. "\n"))
  for rel, content in pairs(files or {}) do
    assert(Fs.write_file(Util.join(dir, rel), content))
  end
  return dir
end

--- Write builds.json for `opts`.
local function records(opts, recs)
  assert(Fs.write_file(Util.join(opts.state_dir, "builds.json"), assert(Util.json_encode(recs))))
end

--- A spec for a plugin under the root that nothing ever fetches.
local function managed(name, fields)
  local s = { url = "file:///nowhere/" .. name, name = name }
  for k, v in pairs(fields or {}) do
    s[k] = v
  end
  return s
end

T.test("a block becomes one entry: the program's absolute path, its arguments and the stamp", function()
  local opts = T.options(Util.join(T.tmp, "forms"))
  local dir = checkout(opts, "weather.rex", SHA1, { ["bin/weather-block"] = PROGRAM })
  clutch.setup({ managed("weather.rex", { block = "bin/weather-block" }) }, opts)
  local got = declare()
  eq(#got, 1)
  eq(got[1].name, "clutch.weather.rex")
  eq(#got[1].command, 1)
  eq(got[1].command[1], Util.join(dir, "bin", "weather-block"))
  check(Platform.is_abs(got[1].command[1]))
  eq(Util.inspect(got[1].env), Util.inspect({ CLUTCH_BLOCK_STAMP = SHA1 }))
  eq(got[1].settings, nil, "no settings are sent when there are none")
  local state = Config.plugins["weather.rex"]._.block
  eq(Util.inspect(state), Util.inspect({ name = "clutch.weather.rex", program = "bin/weather-block", declared = true }))

  clutch.setup({
    managed("weather.rex", {
      block = {
        program = "bin/weather-block",
        args = { "--units", "metric" },
        env = { WEATHER_KEY = "k", CLUTCH_BLOCK_STAMP = "mine" },
        settings = { refresh = 60, nested = { "a" } },
      },
    }),
  }, opts)
  got = declare()
  eq(#got, 1)
  eq(table.concat(got[1].command, " ", 2), "--units metric")
  eq(got[1].env.WEATHER_KEY, "k")
  eq(got[1].env.CLUTCH_BLOCK_STAMP, SHA1, "the user's own value doesn't stand in for the stamp")
  eq(got[1].settings.refresh, 60)
  eq(got[1].settings.nested[1], "a")

  -- A later fragment switches it off.
  clutch.setup({
    managed("weather.rex", { block = "bin/weather-block" }),
    managed("weather.rex", { block = false }),
  }, opts)
  eq(#declare(), 0)
  eq(Config.plugins["weather.rex"]._.block, nil, "no block, nothing to report")
end)

T.test("a program that isn't plainly inside the plugin is refused before anything is read", function()
  local opts = T.options(Util.join(T.tmp, "paths"))
  checkout(opts, "weather.rex", SHA1, { ["bin/weather-block"] = PROGRAM })
  clutch.setup({ managed("weather.rex", { block = "bin/weather-block" }) }, opts)
  local p = Config.plugins["weather.rex"]
  local bad = {
    "/abs",
    "../x",
    "a/../b",
    "~/x",
    "a\\b",
    "a\nb",
    "./x",
    "a/./b",
    "a//b",
    "x/",
    ".git/x",
    "a/.GIT/b",
    "",
    string.rep("x", 256),
  }
  for _, program in ipairs(bad) do
    for _, form in ipairs({ program, { program = program } }) do
      p.block = form
      local entry, state = plan(p)
      eq(entry, nil, Util.inspect(program))
      check(state and state.problem and state.invalid, Util.inspect(program))
      ---@cast state ClutchBlockState
      check(not state.reason:find("%c"), "no control character in the reason: " .. Util.inspect(state.reason))
    end
  end
  -- Windows reads `C:x` and `a:b` as something else than a path inside the plugin.
  local was = Platform.windows
  Platform.windows = true
  local ok, err = pcall(function()
    for _, program in ipairs({ "C:x", "a:b" }) do
      p.block = program
      local entry, state = plan(p)
      eq(entry, nil)
      check(state and state.invalid, program)
    end
  end)
  Platform.windows = was
  assert(ok, err)
  p.block = "bin/weather-block"
  check(plan(p), "a plain path is declared")
end)

T.test("arguments, environment and settings are checked, and `block = true` declares nothing", function()
  local opts = T.options(Util.join(T.tmp, "shape"))
  checkout(opts, "weather.rex", SHA1, { ["bin/weather-block"] = PROGRAM })
  clutch.setup({ managed("weather.rex", { block = "bin/weather-block" }) }, opts)
  local p = Config.plugins["weather.rex"]
  local prog = "bin/weather-block"
  local many = {}
  for i = 1, 65 do
    many[i] = "x"
  end
  local cases = {
    { true, "reserved" },
    { 42, "a string or a table" },
    { { program = prog, bogus = 1 }, "unknown block field `bogus`" },
    { { prog }, "unknown block field `1`" },
    { { program = prog, args = "--x" }, "list of strings" },
    -- A lookup that changes could show one program in a review and declare another.
    { setmetatable({}, { __index = { program = prog } }), "without a metatable" },
    { setmetatable({ program = prog }, { __metatable = false }), "without a metatable" },
    { { program = prog, args = setmetatable({ "a" }, {}) }, "without a metatable" },
    { { program = prog, args = { [1] = "a", [3] = "c" } }, "list of strings" },
    -- Four keys: `#` may say 4, and `Util.is_list` passes the table then.
    { { program = prog, args = { [1] = "a", [3] = "c", [4] = "d", [100] = "z" } }, "list of strings" },
    { { program = prog, args = { "a", 2 } }, "argument 2 of" },
    { { program = prog, args = { "a\0b" } }, "argument 1 of" },
    { { program = prog, args = { string.rep("x", 4097) } }, "argument 1 of" },
    { { program = prog, args = many }, "more than 64" },
    { { program = prog, env = "X=1" }, "names and strings" },
    { { program = prog, env = { ["1X"] = "v" } }, "can't pass on: `1X`" },
    { { program = prog, env = { ["A-B"] = "v" } }, "can't pass on: `A-B`" },
    { { program = prog, env = { "v" } }, "can't pass on: `1`" },
    { { program = prog, env = { X = 1 } }, "`block.env.X`" },
    { { program = prog, env = { X = "a\0" } }, "`block.env.X`" },
    { { program = prog, settings = "x" }, "plain data" },
    { { program = prog, settings = { f = function() end } }, "plain data" },
    { { program = prog, settings = { deep = { co = coroutine.create(function() end) } } }, "plain data" },
    -- Rex ignores an entry whose settings hold a number JSON can't hold.
    { { program = prog, settings = { ratio = 0 / 0 } }, "finite numbers" },
    { { program = prog, settings = { deep = { math.huge } } }, "finite numbers" },
    { { program = prog, settings = { low = -math.huge } }, "finite numbers" },
    { { program = prog, settings = { [math.huge] = "x" } }, "finite numbers" },
  }
  for i, c in ipairs(cases) do
    p.block = c[1]
    local entry, state = plan(p)
    eq(entry, nil, "case " .. i)
    check(state and state.problem and state.invalid, "case " .. i)
    ---@cast state ClutchBlockState
    check(state.reason:find(c[2], 1, true), "case " .. i .. ": " .. state.reason)
  end

  -- A hole that `Util.is_list` passes: `#` is 4 and so is the number of keys on all five runtimes
  -- (a key from 2^26 up stays out of GopherLua's array). Only the look at every index finds it.
  local holed = { "a", nil, "c", "d" }
  holed[2 ^ 40] = "z"
  check(Util.is_list(holed), "the hole gets past `Util.is_list`, #=" .. #holed)
  p.block = { program = prog, args = holed }
  local holed_entry, holed_state = plan(p)
  eq(holed_entry, nil)
  check(holed_state and holed_state.problem and holed_state.invalid, "the hole is refused")
  ---@cast holed_state ClutchBlockState
  eq(holed_state.reason, "`block.args` should be a list of strings")

  -- At the limits it is declared, and empty settings are left out.
  local longest = {}
  for i = 1, 64 do
    longest[i] = string.rep("y", 4096)
  end
  p.block = { program = prog, args = longest, env = { _X1 = "" }, settings = {} }
  local entry = plan(p)
  check(entry, "declared")
  ---@cast entry RexPluginSpec
  eq(#entry.command, 65)
  eq(entry.settings, nil)
  eq(entry.env._X1, "")
  -- The largest finite numbers are plain data.
  p.block = { program = prog, settings = { big = 1.7976931348623157e308, small = -1.7976931348623157e308 } }
  local big = plan(p)
  check(big and big.settings, "declared with its settings")
end)

T.test("the block's name is `clutch.` and the plugin's in lower case, and one Rex refuses is reported", function()
  local opts = T.options(Util.join(T.tmp, "names"))
  checkout(opts, "Weather.Rex", SHA1, { ["bin/p"] = PROGRAM })
  checkout(opts, "tail-", SHA1, { ["bin/p"] = PROGRAM })
  clutch.setup({ managed("Weather.Rex", { block = "bin/p" }), managed("tail-", { block = "bin/p" }) }, opts)
  local logs = logged(function()
    eq(#declare(), 1)
  end)
  eq(calls[1].name, "clutch.weather.rex")
  local state = Config.plugins["tail-"]._.block
  eq(state.name, "clutch.tail-")
  eq(state.declared, nil)
  check(state.problem and state.invalid)
  check(state.reason:find("`name = ...`", 1, true), state.reason)
  eq(#logs, 1)
  eq(logs[1][1], "error")
  check(logs[1][2]:find("`tail-`", 1, true), logs[1][2])

  -- A second `setup()` in the same load declares no name again, since Rex keeps the first entry,
  -- and the plugin still says what that declaration did, without a problem or a log line.
  local first = Config.plugins["Weather.Rex"]._.block
  clutch.setup({ managed("Weather.Rex", { block = "bin/p" }), managed("tail-", { block = "bin/p" }) }, opts)
  logs = logged(function()
    Block.declare_all(loader)
  end)
  eq(#calls, 1)
  state = Config.plugins["Weather.Rex"]._.block
  eq(Util.inspect(state), Util.inspect(first))
  eq(Util.inspect(state), Util.inspect({ name = "clutch.weather.rex", program = "bin/p", declared = true }))
  eq(state.problem, nil)
  eq(#logs, 1, Util.inspect(logs))
  check(logs[1][2]:find("`tail-`", 1, true), "only the name Rex refuses is logged again: " .. logs[1][2])
end)

T.test("a block name of 64 bytes is declared, and one of 65 is refused before `rex.plugin`", function()
  local opts = T.options(Util.join(T.tmp, "long_names"))
  -- 57 and 58 bytes of plugin name, after `clutch.`.
  local fits, over, both = string.rep("l", 57), string.rep("m", 58), string.rep("n", 60) .. "-"
  for _, name in ipairs({ fits, over, both }) do
    checkout(opts, name, SHA1, { ["bin/p"] = PROGRAM })
  end
  clutch.setup({
    managed(fits, { block = "bin/p" }),
    managed(over, { block = "bin/p" }),
    managed(both, { block = "bin/p" }),
  }, opts)
  local logs = logged(declare)
  eq(#calls, 1, Util.inspect(calls))
  eq(calls[1].name, "clutch." .. fits)
  eq(#calls[1].name, 64)
  eq(#Source._did, 1, "only the declared block is in the record")

  local state = Config.plugins[over]._.block
  eq(state.name, "clutch." .. over)
  eq(state.declared, nil)
  check(state.problem and state.invalid, Util.inspect(state))
  eq(
    state.reason,
    "Rex takes a block name of at most 64 bytes, and `clutch."
      .. over
      .. "` has 65. Give the plugin a shorter name with `name = ...`"
  )
  -- A name with a character Rex refuses keeps that reason, whatever its length.
  state = Config.plugins[both]._.block
  check(state.problem and state.invalid, Util.inspect(state))
  check(state.reason:find("ends in a letter or a digit", 1, true), state.reason)

  eq(#logs, 2, Util.inspect(logs))
  for _, line in ipairs(logs) do
    eq(line[1], "error")
    check(line[2]:find("Not declaring the block of `", 1, true) == 1, line[2])
  end
end)

T.test("only a plugin that may load, with a build clutch.rex ran and its program there, is declared", function()
  local opts = T.options(Util.join(T.tmp, "gates"))
  local files = { ["bin/p"] = PROGRAM }
  for _, name in ipairs({ "off", "failed", "pending", "moved", "adopted", "unrecorded", "rejected", "lazy" }) do
    checkout(opts, name, SHA1, files)
  end
  for _, name in ipairs({ "built", "child" }) do
    checkout(opts, name, SHA1, files)
  end
  checkout(opts, "nofile", SHA1, {})
  checkout(opts, "isdir", SHA1, { ["bin/p/inside"] = "x" })
  local here = Util.join(T.tmp, "gates", "here")
  assert(Fs.write_file(Util.join(here, "bin", "p"), PROGRAM))
  records(opts, {
    failed = { commit = SHA1, build = "make", ok = false, error = "boom", time = 1 },
    pending = { commit = SHA1, build = "make", ok = false, pending = true, time = 1 },
    moved = { commit = SHA2, build = "make", ok = true, time = 1 },
    adopted = { commit = SHA1, build = "make", ok = true, adopted = true, time = 1 },
    built = { commit = SHA1, build = "make", ok = true, time = 100 },
  })
  local b = "bin/p"
  clutch.setup({
    managed("absent", { block = b }),
    managed("off", { block = b, cond = false }),
    managed("failed", { block = b, build = "make" }),
    managed("pending", { block = b, build = "make" }),
    managed("moved", { block = b, build = "make" }),
    managed("adopted", { block = b, build = "make" }),
    managed("unrecorded", { block = b, build = "make" }),
    managed("rejected", { block = b }),
    managed("nofile", { block = b }),
    managed("isdir", { block = b }),
    managed("lazy", { block = b, lazy = true }),
    managed("built", { block = b, build = "make" }),
    -- Without revision approval a held dependency doesn't hold its dependent back.
    managed("child", { block = b, dependencies = { "failed" } }),
    { name = "virt", virtual = true, block = b },
    { name = "here", dir = here, block = b, build = "make" },
  }, opts)
  Config.plugins.rejected._.lock_rejected = "strict_lockfile: test rejection"
  local logs = logged(declare)

  local names = {}
  for _, entry in ipairs(calls) do
    names[#names + 1] = entry.name
  end
  eq(table.concat(names, " "), "clutch.built clutch.child clutch.here clutch.lazy")
  eq(calls[1].env.CLUTCH_BLOCK_STAMP, SHA1 .. ".100", "a tracked build's commit and time")
  eq(calls[3].env, nil, "a local directory without git has no stamp")

  -- Why each of the others wasn't declared, and whether that is the block's fault.
  local expect = {
    absent = { "isn't installed", false },
    off = { "`cond` is false", false },
    failed = { "held back: the last build failed", false },
    pending = { "held back: the build has not run yet", false },
    moved = { "held back: the checkout moved", false },
    adopted = { "hasn't run its build", true },
    unrecorded = { "hasn't run its build", true },
    rejected = { "test rejection", false },
    nofile = { "program `bin/p` is missing. Does it need a build?", true },
    isdir = { "program `bin/p` is a directory", true },
    virt = { "virtual plugin", true },
  }
  local problems = 0
  for name, want in pairs(expect) do
    local state = Config.plugins[name]._.block
    check(state and not state.declared, name)
    check(state.reason:find(want[1], 1, true), name .. ": " .. tostring(state.reason))
    eq(state.problem == true, want[2], name)
    eq(state.name, "clutch." .. name)
    if want[2] then
      problems = problems + 1
    end
  end
  -- Each problem says so in the log, once.
  local warned = 0
  for _, line in ipairs(logs) do
    if line[1] == "warn" and line[2]:find("^Not declaring the block of") then
      warned = warned + 1
    end
  end
  eq(warned, problems, Util.inspect(logs))
end)

T.test("the stamp stays while nothing changes, and changes with the checkout or a new build", function()
  local opts = T.options(Util.join(T.tmp, "stamp"))
  checkout(opts, "built", SHA1, { ["bin/p"] = PROGRAM })
  checkout(opts, "plain", SHA1, { ["bin/p"] = PROGRAM })
  local spec = { managed("built", { block = "bin/p", build = "make" }), managed("plain", { block = "bin/p" }) }
  local function stamps(recs)
    records(opts, recs)
    clutch.setup(spec, opts)
    local out = {}
    for _, entry in ipairs(declare()) do
      out[entry.name] = entry.env and entry.env.CLUTCH_BLOCK_STAMP or "(none)"
    end
    return out
  end
  local s = stamps({ built = { commit = SHA1, build = "make", ok = true, time = 100 } })
  eq(s["clutch.built"], SHA1 .. ".100")
  eq(s["clutch.plain"], SHA1)
  s = stamps({ built = { commit = SHA1, build = "make", ok = true, time = 100 } })
  eq(s["clutch.built"], SHA1 .. ".100", "the same state gives the same stamp")
  s = stamps({ built = { commit = SHA1, build = "make", ok = true, time = 101 } })
  eq(s["clutch.built"], SHA1 .. ".101", "a new build of the same commit")
  eq(s["clutch.plain"], SHA1)
  checkout(opts, "built", SHA2)
  checkout(opts, "plain", SHA2)
  s = stamps({ built = { commit = SHA2, build = "make", ok = true, time = 102 } })
  eq(s["clutch.built"], SHA2 .. ".102")
  eq(s["clutch.plain"], SHA2, "the checkout moved")
  -- A commit that can't be read from files: no stamp, and no environment at all.
  checkout(opts, "plain", "ref: refs/heads/nowhere")
  s = stamps({ built = { commit = SHA2, build = "make", ok = true, time = 102 } })
  eq(s["clutch.plain"], "(none)")
end)

T.test("each recorded build counts, so two builds of one commit in the same second get different stamps", function()
  local opts = T.options(Util.join(T.tmp, "seq"))
  checkout(opts, "built", SHA1, { ["bin/p"] = PROGRAM })
  local spec = { managed("built", { block = "bin/p", build = "make" }) }
  local function stamp()
    clutch.setup(spec, opts)
    local got = declare()
    eq(#got, 1, Util.inspect(Config.plugins.built._.block))
    return got[1].env.CLUTCH_BLOCK_STAMP
  end
  local function saved()
    local recs = assert(Builds.read_disk())
    return recs.built
  end

  -- A record from before builds were counted keeps the stamp it had.
  records(opts, { built = { commit = SHA1, build = "make", ok = true, time = 500 } })
  eq(stamp(), SHA1 .. ".500")

  local time = os.time
  local ok, err = pcall(function()
    rawset(os, "time", function()
      return 500
    end)
    local plugin = Config.plugins.built
    Builds.reset()
    assert(Builds.pending(plugin, SHA1))
    eq(saved().seq, nil, "a pending record keeps the count it had, none here")
    assert(Builds.record(plugin, SHA1, true))
    eq(saved().seq, 1)
    local first = stamp()
    eq(first, SHA1 .. ".500.1")
    eq(stamp(), first, "two passes over one saved record give the same stamp")

    plugin = Config.plugins.built
    Builds.reset()
    assert(Builds.pending(plugin, SHA1))
    eq(saved().seq, 1, "the pending record between two builds keeps the count")
    eq(saved().pending, true)
    assert(Builds.record(plugin, SHA1, true))
    eq(saved().seq, 2)
    local second = stamp()
    eq(second, SHA1 .. ".500.2")
    check(second ~= first, "the same commit, built again in the same second")

    -- A failed build counts too, and the next success goes on from it.
    plugin = Config.plugins.built
    Builds.reset()
    assert(Builds.record(plugin, SHA1, false, "boom"))
    eq(saved().seq, 3)
    assert(Builds.record(plugin, SHA1, true))
    eq(stamp(), SHA1 .. ".500.4")
  end)
  rawset(os, "time", time)
  assert(ok, err)
end)

T.test("a Rex without `rex.plugin` gets nothing declared and one warning for every block", function()
  local opts = T.options(Util.join(T.tmp, "old_rex"))
  for _, name in ipairs({ "one", "two" }) do
    checkout(opts, name, SHA1, { ["bin/p"] = PROGRAM })
  end
  clutch.setup({
    managed("one", { block = "bin/p" }),
    managed("two", { block = "bin/p" }),
    managed("bad", { block = { program = "bin/p", nope = true } }),
  }, opts)
  Block._declare = false
  local ok, logs = pcall(logged, declare)
  Block._declare = recorder
  assert(ok, logs)
  eq(#calls, 0)
  eq(#Source._did, 0, "nothing in the record")
  local warns, errors = {}, {}
  for _, line in ipairs(logs) do
    if line[1] == "warn" then
      warns[#warns + 1] = line[2]
    elseif line[1] == "error" then
      errors[#errors + 1] = line[2]
    end
  end
  eq(#warns, 1, Util.inspect(logs))
  check(warns[1]:find("blocks of one, two:", 1, true), warns[1])
  check(warns[1]:find("Rex 1.1", 1, true), warns[1])
  eq(#errors, 1, "a block that is wrong still says so")
  check(errors[1]:find("unknown block field `nope`", 1, true), errors[1])
  local state = Config.plugins.one._.block
  check(state.problem and state.unsupported, Util.inspect(state))
  check(state.reason:find("Rex 1.1", 1, true), state.reason)
end)

T.test("a `rex.plugin` that raises keeps the reason, and later plugins are still declared", function()
  local opts = T.options(Util.join(T.tmp, "raises"))
  for _, name in ipairs({ "a", "b" }) do
    checkout(opts, name, SHA1, { ["bin/p"] = PROGRAM })
  end
  clutch.setup({ managed("a", { block = "bin/p" }), managed("b", { block = "bin/p" }) }, opts)
  raises["clutch.a"] = true
  local ok, err = pcall(logged, declare)
  raises["clutch.a"] = nil
  assert(ok, err)
  eq(#calls, 1)
  eq(calls[1].name, "clutch.b")
  local state = Config.plugins.a._.block
  eq(state.declared, nil)
  eq(state.problem, true)
  eq(state.reason, "Rex refused it: refused clutch.a")
  eq(#Source._did, 1)
  check(Source._did[1]:find('"clutch.b"', 1, true), Source._did[1])
end)

T.test("the record has a line for each declared block, in order, without a path, stamp or environment", function()
  local opts = T.options(Util.join(T.tmp, "record"))
  checkout(opts, "a", SHA1, { ["bin/a"] = PROGRAM })
  checkout(opts, "b", SHA1, { ["bin/b"] = PROGRAM })
  checkout(opts, "c", SHA1, {})
  clutch.setup({
    managed("c", { block = "bin/missing" }),
    managed("b", { block = { program = "bin/b", args = { "--x", "two words" } } }),
    managed("a", { block = { program = "bin/a", env = { SECRET = "s3cret" }, settings = { token = "t0ken" } } }),
  }, opts)
  logged(declare)
  local record = table.concat(Source._did, "\n")
  eq(
    record,
    table.concat({
      'block\t"a"\t"clutch.a"\t"bin/a"',
      'block\t"b"\t"clutch.b"\t"bin/b"',
    }, "\n")
  )
  for _, secret in ipairs({ T.tmp, SHA1, "s3cret", "t0ken", "two words" }) do
    check(not record:find(secret, 1, true), "the record leaves out " .. secret)
  end
end)

T.test("the record's line for a block with the largest arguments it takes stays small", function()
  local opts = T.options(Util.join(T.tmp, "record_args"))
  checkout(opts, "a", SHA1, { ["bin/a"] = PROGRAM })
  local longest = {}
  for i = 1, 64 do
    -- Quotes and backslashes are what `Source.describe` makes longest.
    longest[i] = string.rep('"\\', 2048)
  end
  clutch.setup({ managed("a", { block = { program = "bin/a", args = longest } }) }, opts)
  logged(declare)
  eq(#calls, 1)
  eq(#calls[1].command, 65, "Rex still gets every argument")
  eq(#Source._did, 1)
  eq(Source._did[1], 'block\t"a"\t"clutch.a"\t"bin/a"')
  check(#Source._did[1] < 64, "a line of " .. #Source._did[1] .. " bytes")
end)

T.test("outside the config load nothing is declared or changed", function()
  local opts = T.options(Util.join(T.tmp, "outside"))
  checkout(opts, "a", SHA1, { ["bin/p"] = PROGRAM })
  clutch.setup({ managed("a", { block = "bin/p" }) }, opts)
  Config.plugins.a._.block = nil
  local after = setmetatable({
    in_config_load = function()
      return false
    end,
  }, { __index = Loader })
  eq(#declare(after), 0)
  eq(Config.plugins.a._.block, nil)
  eq(#Source._did, 0)
end)

--- How many processes clutch.rex starts while `fn` runs.
local function processes(fn)
  local n = 0
  local exec = Process.exec
  Process.exec = function(...)
    n = n + 1
    return exec(...)
  end
  local ok, err = pcall(fn)
  Process.exec = exec
  if not ok then
    error(err, 0)
  end
  return n
end

T.test("strict_lockfile: a lazy block plugin is checked at the load, a loaded one isn't checked again", function()
  local repo = T.make_repo("strictblk", "strictblk")
  repo.commit("bin/p", PROGRAM)
  local base = Util.join(T.tmp, "strict")
  local opts = T.options(base, { security = { strict_lockfile = true } })
  Fs.mkdir_p(base)
  TestGit.run(base, { "clone", "-q", repo.url, Util.join(opts.root, "strictblk") })
  local function pin(sha)
    assert(
      Fs.write_file(
        opts.lockfile,
        assert(Util.json_encode({ strictblk = { url = repo.url, commit = sha, branch = "main" } }))
      )
    )
  end
  pin(repo.head())
  local spec = { { url = repo.url, name = "strictblk", lazy = true, block = "bin/p" } }
  T.load(spec, opts, { "strictblk" })
  eq(Config.plugins.strictblk._.loaded, nil, "lazy")
  -- Under a standalone Lua `setup()` from this file declares already, which checked it. A plugin
  -- the load hasn't loaded is checked again all the same.
  local got
  local started = processes(function()
    got = declare()
  end)
  eq(#got, 1)
  check(started > 0, "the lazy plugin was checked")

  spec[1].lazy = false
  T.load(spec, opts, { "strictblk" })
  check(Config.plugins.strictblk._.loaded and Config.plugins.strictblk._.lock_verified, "loaded and checked")
  started = processes(function()
    got = declare()
  end)
  eq(#got, 1)
  eq(started, 0, "no second check")

  -- HEAD isn't the pinned commit, for a lazy plugin and for one the load refused.
  pin(repo.commit("other", "x\n"))
  for _, lazy in ipairs({ true, false }) do
    spec[1].lazy = lazy
    T.load(spec, opts, { "strictblk" })
    eq(#logged(declare), 0, "lazy = " .. tostring(lazy))
    local state = Config.plugins.strictblk._.block
    check(state.reason:find("does not match lockfile", 1, true), Util.inspect(state))
    eq(state.problem, nil)
  end
end)

T.test("strict_lockfile: a lazy plugin that a metadata read verified is checked again at the declaration", function()
  local repo = T.make_repo("metablk", "metablk")
  repo.commit("bin/p", PROGRAM)
  repo.commit("clutch.lua", "return {}\n")
  local base = Util.join(T.tmp, "strict_meta")
  local opts = T.options(base, { security = { strict_lockfile = true } })
  Fs.mkdir_p(base)
  local dir = Util.join(opts.root, "metablk")
  TestGit.run(base, { "clone", "-q", repo.url, dir })
  assert(
    Fs.write_file(
      opts.lockfile,
      assert(Util.json_encode({ metablk = { url = repo.url, commit = repo.head(), branch = "main" } }))
    )
  )
  local spec = { { url = repo.url, name = "metablk", lazy = true, block = "bin/p" } }
  T.load(spec, opts, { "metablk" })
  local p = Config.plugins.metablk
  eq(p._.loaded, nil, "lazy")
  eq(p._.lock_verified, repo.head(), "the metadata read verified the checkout")
  eq(#declare(), 1, "an unchanged checkout declares")

  -- Something the load runs later (another plugin's `init`) changes a tracked file.
  assert(Fs.write_file(Util.join(dir, "bin", "p"), PROGRAM .. "# changed\n"))
  check(p._.lock_verified, "still verified from before")
  local logs = logged(function()
    eq(#declare(), 0)
  end)
  check(p._.block.reason:find("uncommitted modifications", 1, true), Util.inspect(p._.block))
  eq(p._.block.declared, nil)
  check(#logs > 0, "the rejection is logged")
end)

T.test("the build is judged by the records on disk at the declaration, not the ones read at the start", function()
  local opts = T.options(Util.join(T.tmp, "fresh_records"))
  checkout(opts, "built", SHA1, { ["bin/p"] = PROGRAM })
  checkout(opts, "plain", SHA1, { ["bin/p"] = PROGRAM })
  local ok_rec = { commit = SHA1, build = "make", ok = true, time = 100 }
  local spec = { managed("built", { block = "bin/p", build = "make" }), managed("plain", { block = "bin/p" }) }
  local cases = {
    { { commit = SHA1, build = "make", ok = false, pending = true, time = 101 }, "the build has not run yet", false },
    { { commit = SHA1, build = "make", ok = false, error = "boom", time = 101 }, "the last build failed", false },
    { { commit = SHA1, build = "make other", ok = true, time = 101 }, Builds.STEP_CHANGED, false },
    { { commit = SHA2, build = "make", ok = true, time = 101 }, "the checkout moved", false },
  }
  for i, c in ipairs(cases) do
    -- The start of the load reads a successful record and holds nothing back.
    records(opts, { built = ok_rec })
    clutch.setup(spec, opts)
    local p = Config.plugins.built
    eq(p._.held_back, nil, "case " .. i)
    eq(Builds.get("built").ok, true, "case " .. i .. ": the cached record")
    -- A run writes another record before the declaration pass.
    records(opts, { built = c[1] })
    local got = declare()
    eq(#got, 1, "case " .. i .. ": only the plugin without a build")
    eq(got[1].name, "clutch.plain")
    check(p._.block.reason:find(c[2], 1, true), "case " .. i .. ": " .. Util.inspect(p._.block))
    eq(p._.block.problem == true, c[3], "case " .. i)
  end

  -- Records that can't be read refuse every block that needs one, with the reason.
  records(opts, { built = ok_rec })
  clutch.setup(spec, opts)
  assert(Fs.write_file(Util.join(opts.state_dir, "builds.json"), "{ not json"))
  -- Start the setup timer for this simulated declaration pass. Only the failed
  -- read takes time. Its caller must count it even though needs_build never runs.
  local read, now, elapsed = Builds.read_disk, Util.now_ms, 0
  Config.stats.checking_ms = 0
  Util.now_ms = function()
    return elapsed
  end
  Builds.read_disk = function()
    elapsed = elapsed + 7
    return read()
  end
  local ran, got = pcall(declare)
  Builds.read_disk, Util.now_ms = read, now
  local measured = Config.stats.checking_ms
  Config.stats.checking_ms = nil
  check(ran, tostring(got))
  eq(elapsed, 7)
  eq(measured, elapsed)
  eq(#got, 1)
  eq(got[1].name, "clutch.plain")
  local state = Config.plugins.built._.block
  check(state.problem and state.reason:find("Could not read build records", 1, true), Util.inspect(state))

  -- So does a file that decodes but has an entry that isn't a record, written after the start.
  records(opts, { built = ok_rec })
  clutch.setup(spec, opts)
  records(opts, { built = true })
  local ok, res = pcall(declare)
  check(ok, tostring(res))
  got = res
  eq(#got, 1)
  eq(got[1].name, "clutch.plain", "the plugin without a build is still declared")
  state = Config.plugins.built._.block
  check(state.problem and state.reason:find("invalid build records", 1, true), Util.inspect(state))

  -- The stamp comes from the record on disk.
  records(opts, { built = ok_rec })
  clutch.setup(spec, opts)
  records(opts, { built = { commit = SHA1, build = "make", ok = true, time = 200 } })
  got = declare()
  eq(#got, 2)
  eq(got[1].env.CLUTCH_BLOCK_STAMP, SHA1 .. ".200")
end)

T.test(
  "revision approval: the granted commit and build declare; another build, commit or held dependency doesn't",
  function()
    local repo, _, reload, opts, spec = T.fixture("granted", "true")
    repo.commit("bin/p", PROGRAM)
    spec[1].block = "bin/p"
    local p = reload()
    T.install(p)
    p = reload()
    check(not p._.held_back, tostring(p._.held_back))
    local got = declare()
    eq(#got, 1)
    local rec = T.records(opts).granted
    check(rec and rec.approval and rec.ok and rec.seq, Util.inspect(rec))
    eq(got[1].env.CLUTCH_BLOCK_STAMP, rec.commit .. "." .. ("%d.%d"):format(rec.time, rec.seq))

    -- A dependency that waits for its own review holds the plugin back.
    spec[1].dependencies = { "ungranted" }
    spec[2] = { name = "ungranted", url = T.make_repo("ungranted", "ungranted").url }
    p = reload()
    eq(#logged(declare), 0)
    check(p._.block.reason:find("held back", 1, true), p._.block.reason)
    spec[1].dependencies, spec[2] = nil, nil

    -- A build step with no grant.
    spec[1].build = "echo other"
    p = reload()
    eq(#logged(declare), 0)
    check(p._.block.reason:find("held back", 1, true), p._.block.reason)
    spec[1].build = "true"
    p = reload()
    eq(#declare(), 1, "the granted build again")

    -- A commit with no grant.
    TestGit.run(p.dir, { "checkout", "-q", "HEAD~1" })
    p = reload()
    eq(#logged(declare), 0)
    eq(p._.block.declared, nil)
    eq(p._.block.problem, nil)
  end
)

T.finish()
