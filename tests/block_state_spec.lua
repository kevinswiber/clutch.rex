-- What Health says about a declared block, from Rex's own state for it in `server.status`
-- (`Block.ask` and `Block.live`), and when it says that it can't tell. The answers here are the ones
-- Rex 1.1.0-preview.3 gave on a scratch server. tests/block_server_spec.lua asks a real one.
--
--   tests/run.sh rex tests/block_state_spec.lua
--   luajit tests/block_state_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Block = require("clutch.core.block")
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Host = require("clutch.host")
local Manage = require("clutch.manage")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("block_state")

io.stderr:write("Running clutch.rex block state tests in " .. _VERSION .. "...\n")

local eq, check = T.assert_eq, T.assert_true

--- Run `fn(asked)` with a `rex.call` that answers as `answer` does. `asked` collects the methods.
local function with_call(answer, fn)
  local had, asked = type(rex) == "table", {}
  if not had then
    ---@diagnostic disable-next-line: missing-fields -- a bare stand-in; only `call` is used
    _G.rex = {}
  end
  local saved = rex.call
  rex.call = function(method)
    asked[#asked + 1] = method
    return answer(method)
  end
  local ok, err = pcall(fn, asked)
  rex.call = saved
  if not had then
    _G.rex = nil
  end
  if not ok then
    error(err, 0)
  end
end

--- A context as an action gets it from a session on this server.
local HERE = { origin = "api", session_id = "s", block_id = "b", client_id = "c" }

local function live(entry)
  entry.name = "clutch.p"
  local level, text = Block.live("clutch.p", { plugins = { { name = "clutch.other", pid = 1 }, entry } })
  return level .. " " .. text
end

local function crashed(message, more)
  local entry = {
    availability = {
      state = "unavailable",
      reason = "plugin_crashed",
      message = "the plugin crashed",
      retry_at = "2026-12-22T16:23:22.510322-08:00",
    },
    last_error = { message = message, at = "2026-12-22T16:23:18.510328-08:00" },
  }
  for k, v in pairs(more or {}) do
    entry[k] = v
  end
  return entry
end

T.test("a block with a process and nothing in its way is running, at the moment Rex was asked", function()
  eq(live({ pid = 38448, version = "v1" }), "ok block running when Rex was asked (pid 38448)")
  -- Reloads and new versions count as restarts too, so a count alone says nothing.
  eq(live({ pid = 9, version = "v1", restarts = 2 }), "ok block running when Rex was asked (pid 9)")
end)

T.test("a block that runs again after a problem isn't called fine: a crash loop is up in between", function()
  eq(
    live({
      pid = 61077,
      version = "v1",
      restarts = 1,
      last_error = { message = "the plugin crashed (exit status 5)", at = "2026-12-22T16:24:52.470798-08:00" },
    }),
    "info block running when Rex was asked (pid 61077). Rex has started it again once. "
      .. "The last problem was at 2026-12-22T16:24:52-08:00: the plugin crashed (exit status 5)"
  )
end)

T.test("a block on its way up is reported as passing", function()
  for reason, word in pairs({ plugin_starting = "starting", plugin_restarting = "restarting" }) do
    local entry = { pid = 1, availability = { state = "unavailable", reason = reason, message = "m" } }
    eq(live(entry), "info block " .. word .. " when Rex was asked. Check again in a moment")
  end
  -- Rex may add reasons. Its `state` says that calls wait for the program, and its words say why.
  eq(
    live({ availability = { state = "starting", reason = "plugin_new" } }),
    "info block starting when Rex was asked: plugin_new. Check again in a moment"
  )
  eq(
    live({ availability = { state = "starting", reason = "plugin_new", message = "waiting for\na key" } }),
    "info block starting when Rex was asked: waiting for?a key. Check again in a moment"
  )
end)

T.test("a program that crashes or can't start is a warning that says Rex is still trying", function()
  eq(
    live(crashed("the plugin's program could not be started")),
    "warn block not running when Rex was asked: the plugin's program could not be started. "
      .. "Rex tries again by itself, so this can change"
  )
  -- While Rex tries, the entry has a process and still says that it crashed.
  eq(
    live(crashed("the plugin crashed (exit status 1)", { restarts = 3, pid = 50525 })),
    "warn block not running when Rex was asked: the plugin crashed (exit status 1). "
      .. "Rex tries again by itself, and has 3 times so far, so this can change"
  )
end)

T.test("a block Rex gave up on says so, and what makes Rex try again", function()
  local entry = crashed("the plugin crashed (exit status 1), and the server stopped trying after too many failures", {
    availability = { state = "unavailable", reason = "plugin_failed", message = "the plugin failed to start" },
    restarts = 5,
  })
  eq(
    live(entry),
    "warn block not running when Rex was asked, and Rex gave up on it: the plugin crashed (exit status 1), and the server stopped "
      .. "trying after too many failures. Rex tries again when the config reloads or the program's file changes"
  )
end)

T.test(
  "a disabled block points at the entry that isn't clutch.rex's, and a new reason is shown as Rex says it",
  function()
    eq(
      live({ availability = { state = "unavailable", reason = "plugin_disabled", message = "the plugin is disabled" } }),
      "warn block not running when Rex was asked: the plugin is disabled. "
        .. "Look for another `rex.plugin` entry named `clutch.p` in your config"
    )
    eq(
      live({ availability = { state = "unavailable", reason = "plugin_new" } }),
      "warn block not running when Rex was asked: plugin_new"
    )
    eq(live({ availability = {} }), "warn block not running when Rex was asked: Rex gives no reason")
  end
)

T.test("what the program says about itself has no control characters", function()
  local entry = crashed("the plugin rejected its settings")
  entry.last_error.plugin_message = "no\27[2J key\n"
  local text = live(entry)
  check(text:find("(the program said: no?[2J key?)", 1, true), text)
end)

T.test("an entry Rex doesn't list, or lists without a process or a reason, is never called fine", function()
  local level, text = Block.live("clutch.p", { plugins = { { name = "clutch.other", pid = 1 }, "odd" } })
  eq(level, "warn")
  check(text:find("Rex didn't list the block `clutch.p` when it was asked", 1, true), text)
  eq(
    live({ version = "v1" }),
    "warn can't tell whether Rex runs the block: Rex listed it without a process or a reason"
  )
end)

T.test("Rex isn't asked without an action's context, or when its session is on another server", function()
  with_call(function()
    error("asked", 0)
  end, function(asked)
    local none = Block.ask()
    eq(none.plugins, nil)
    eq(none.level, "info")
    check(none.reason:find("rex do clutch_health", 1, true), none.reason)
    local elsewhere = Block.ask({ origin = "palette", server = "windows" })
    eq(elsewhere.plugins, nil)
    eq(elsewhere.level, "info")
    check(elsewhere.reason:find("another Rex server", 1, true), elsewhere.reason)
    eq(#asked, 0)
  end)
end)

T.test("a call that fails, raises or has no block plugins to list is a warning that Health can't tell", function()
  local function ask(answer)
    local got
    with_call(answer, function()
      got = Block.ask(HERE)
    end)
    eq(got.plugins, nil)
    eq(got.level, "warn")
    local level, text = Block.live("clutch.p", got)
    eq(level, "warn")
    check(text:find("^can't tell whether Rex runs the block: "), text)
    return text
  end
  check(ask(function()
    return nil, "no reply"
  end):find("`server.status` failed: no reply", 1, true))
  check(ask(function()
    error("broken\n", 0)
  end):find("`server.status` failed: broken?", 1, true))
  check(ask(function()
    return nil
  end):find("`server.status` failed: no answer", 1, true))
  -- What Rex 1.0.1 answers, and Rex 1.1 when it left out the only block.
  check(ask(function()
    return { api_revision = 31, listeners = {} }
  end):find("listed no block plugins", 1, true))
end)

--- The rows of `health` about blocks, sorted.
local function rows(health)
  local found = {}
  for _, c in ipairs(health.checks) do
    if c.detail:find("^block ") or c.detail:find("^can't tell whether Rex runs the block") then
      found[#found + 1] = c.level .. " " .. c.label .. ": " .. c.detail
    end
  end
  table.sort(found)
  return table.concat(found, "\n")
end

T.test("Health asks once for all blocks, passes the context on, and stays ok", function()
  local base = Util.join(T.tmp, "health")
  local spec = {}
  for _, name in ipairs({ "down", "undecided", "up", "without" }) do
    local dir = Util.join(base, "local", name)
    assert(Fs.write_file(Util.join(dir, "bin", "p"), "#!/bin/sh\n"))
    spec[#spec + 1] = { name = name, dir = dir, block = name ~= "without" and "bin/p" or nil }
  end
  clutch.setup(spec, T.options(base))
  for _, name in ipairs({ "down", "up" }) do
    Config.plugins[name]._.block = { name = "clutch." .. name, program = "bin/p", declared = true }
  end
  -- As in a `rex do` run, which loads the spec and declares nothing.
  Config.plugins.undecided._.block = nil

  local down = crashed("the plugin crashed (exit status 1)")
  down.name = "clutch.down"
  local plugins = { { name = "clutch.up", pid = 7 }, down }
  local undecided = "info undecided: can't tell whether Rex runs the block: only the server that loaded the config "
    .. "knows. Run `rex do clutch_health --json` on it"
  local function answer(method)
    eq(method, "server.status")
    return { plugins = plugins }
  end
  with_call(answer, function(asked)
    local health = Manage.health({ ctx = HERE })
    eq(#asked, 1)
    eq(health.ok, true, "a block that is down doesn't fail the check")
    eq(
      rows(health),
      table.concat({
        undecided,
        "ok up: block running when Rex was asked (pid 7)",
        "warn down: block not running when Rex was asked: the plugin crashed (exit status 1). "
          .. "Rex tries again by itself, so this can change",
      }, "\n")
    )
    -- The way of the pickers and of a session host.
    check(rows(Host.call(HERE, "health")):find("ok up: ", 1, true))
    eq(#asked, 2)
    local elsewhere = rows(Host.call({ origin = "palette", server = "windows" }, "health"))
    eq(#asked, 2, "another server's blocks aren't these")
    check(not elsewhere:find("ok ", 1, true) and elsewhere:find("info up: can't tell", 1, true), elsewhere)
  end)

  -- Nothing to ask about.
  for _, name in ipairs({ "down", "up", "undecided" }) do
    Config.plugins[name]._.block = nil
    Config.plugins[name].block = nil
  end
  with_call(answer, function(asked)
    eq(rows(Manage.health({ ctx = HERE })), "")
    eq(#asked, 0)
  end)
end)

T.finish()
