-- What Health says about blocks that a real Rex runs. Rex hasn't documented `rex.plugin` or what
-- `server.status` says about block plugins, so a new Rex can change either. A scratch server
-- loads clutch.rex with a block that answers, one that exits and one it can't start, and Health is
-- asked the way the report viewer, a `rex do` run and a session on another server ask it.
--
--   tests/run.sh rex tests/block_server_spec.lua
--   luajit tests/block_server_spec.lua
--
-- It also runs inside Rex, since CI has the preview only there. A Rex without `rex.plugin`, such as
-- 1.0.1, gets the note that it has no block plugins. CLUTCH_TEST_NO_SERVER=1 skips the file.

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local Server = require("helpers.server")

io.stderr:write("Running clutch.rex block server tests in " .. _VERSION .. "...\n")

if Platform.windows then
  io.stderr:write("  SKIP  block plugins: clutch.rex declares none on Windows, which tests/win_spec.lua checks\n")
  return
end
local rex_bin, why = Server.find_rex({ inside = true })
if not rex_bin then
  io.stderr:write("  SKIP  scratch server: " .. tostring(why) .. "\n")
  return
end

local T = require("helpers.build").new("block_server")
local eq, check = T.assert_eq, T.assert_true
root_dir = require("helpers.host").root(root_dir)

-- Rex makes a socket for each block under the server's home directory, and leaves a block out when
-- that path has more than 103 bytes on macOS. `T.tmp` is too long for that.
local base = ("%s/clutch_b_%d"):format(require("helpers.tmp").base(), math.random(10000, 99999))
assert(Fs.mkdir(base), "the scratch server's directory")

-- The least that Rex 1.1.0-preview.3 takes for an answer: it says hello on the first of the two
-- pipes it names, and waits for a welcome on the second. This isn't documented either.
local ANSWERS = [[#!/bin/sh
eval "exec 8<&${REX_PLUGIN_PIPES%,*} 9>&${REX_PLUGIN_PIPES#*,}"
while read -r line <&8; do
  case $line in
  *'"type":"hello"'*) printf '{"type":"welcome","version":"v1","creators":[]}\n' >&9 ;;
  *'"type":"shutdown"'*) exit 0 ;;
  esac
done
]]

--- A local plugin named `name` whose block is `content`, made executable unless `plain`.
local function plugin(name, content, plain)
  local dir = Util.join(T.tmp, "plugins", name)
  local program = Util.join(dir, "bin", "p")
  assert(Fs.write_file(program, content))
  if not plain then
    assert(Process.exec({ "/bin/chmod", "+x", program }, { timeout = 5 }).ok)
  end
  return ("{ name = %q, dir = %q, block = 'bin/p' }"):format(name, dir)
end

local config = Util.join(T.tmp, "init.lua")
assert(Fs.write_file(
  config,
  table.concat({
    ("package.path = %q .. package.path"):format(root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;"),
    -- An entry of the config's own, before setup(): Rex keeps it and ignores clutch.rex's.
    "if rex.plugin then",
    "  rex.plugin({ name = 'clutch.off', command = { '/bin/sh' }, enabled = false })",
    "end",
    "require('clutch').setup({",
    plugin("up", ANSWERS) .. ",",
    plugin("down", "#!/bin/sh\nexit 3\n") .. ",",
    plugin("plain", "#!/bin/sh\nexit 0\n", true) .. ",",
    plugin("off", ANSWERS) .. ",",
    ("}, { root = %q, state_dir = %q, lockfile = %q, install = { missing = false } })"):format(
      Util.join(T.tmp, "data"),
      Util.join(T.tmp, "state"),
      Util.join(T.tmp, "clutch-lock.json")
    ),
    "rex.action({ name = 'api', title = 'api', run = function() return { plugin = type(rex.plugin) } end })",
    "",
  }, "\n")
))

--- Health's rows about blocks, by plugin, as `level detail`.
local function rows(health)
  local found = {}
  for _, c in ipairs(health.checks) do
    if c.detail:find("^block ") or c.detail:find("whether Rex runs the block", 1, true) then
      check(not found[c.label], "two rows for " .. c.label)
      found[c.label] = c.level .. " " .. c.detail
    end
  end
  return found
end

local function health(server, fields)
  local result, text = server.action("clutch_health", { fields = fields })
  check(type(result) == "table" and result.checks, text)
  return rows(result)
end

local ok, err = pcall(Server.with, { rex = rex_bin, base = base, config = config }, function(server)
  local api, said = server.action("api")
  check(type(api) == "table", said)
  if api.plugin == "nil" then
    T.test("on a Rex without block plugins Health notes that it declares none, and claims nothing", function()
      local found = health(server)
      for _, name in ipairs({ "up", "down", "plain", "off" }) do
        eq(found[name], "info block not declared: needs Rex 1.1 or later, which has `rex.plugin`", name)
      end
    end)
    return
  end

  T.test("Health tells a block that runs from ones that crash, can't start or are another entry's", function()
    local found
    -- Rex starts a program a moment after the server answers.
    for _ = 1, 50 do
      found = health(server)
      if found.up:find("^ok ") and found.down:find("^warn ") and found.plain:find("^warn ") then
        break
      end
      Server.pause(0.1)
    end
    check(found.up:find("^ok block running when Rex was asked %(pid %d+%)$"), found.up)
    check(
      found.down:find("^warn block not running when Rex was asked: .*%(exit status 3%)%. Rex tries again by itself"),
      found.down
    )
    check(
      found.plain:find("^warn block not running when Rex was asked: .*could not be started%. Rex tries again"),
      found.plain
    )
    check(found.off:find("^warn block not running when Rex was asked: .*disabled%. Look for another"), found.off)
  end)

  T.test("an action whose session is on another server doesn't ask that server", function()
    -- `rex api call` relays nothing, so a call to the other server would leave the action waiting.
    local found = health(server, ',"server":"windows","servers":[{"name":"windows","id":"w1"}]')
    for _, name in ipairs({ "up", "down", "plain", "off" }) do
      check(found[name]:find("^info can't tell whether Rex runs the block: this session is on another"), found[name])
    end
  end)

  T.test("a `rex do` run says that it can't tell, also when the server it reaches runs the block", function()
    local res = assert(server.exec({ "do", root_dir .. "/bin/clutch.lua", "cmd=health", "config=" .. config }, 60))
    local text = res.stdout .. res.stderr
    check(text:find("INFO%s+up: can't tell whether Rex runs the block: only the server that loaded"), text)
    check(not text:find("block running", 1, true), text)
  end)
end)
Fs.rm_rf(base)
if not ok then
  error(err, 0)
end

T.finish()
