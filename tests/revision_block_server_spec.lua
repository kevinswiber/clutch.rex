-- A block's approval in a real Rex server: a review and an approval in real workers, the reloads
-- they end in, and what the server then runs. tests/revision_block_grant_spec.lua has the rules.
--
--   tests/run.sh rex tests/revision_block_server_spec.lua
--   luajit tests/revision_block_server_spec.lua
--
-- It also runs inside Rex, since CI has the preview only there. A Rex without `rex.plugin`, such as
-- 1.0.1, runs no block, and its status still says when one needs an approval.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir
  .. "/lua/?.lua;"
  .. root_dir
  .. "/lua/?/init.lua;"
  .. root_dir
  .. "/tests/?.lua;"
  .. package.path

local Fs = require("clutch.core.fs")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Server = require("helpers.server")
local Util = require("clutch.core.util")

if Platform.windows then
  io.stderr:write("  SKIP  block plugins: clutch.rex declares none on Windows, so none needs an approval\n")
  return
end
local rex_bin, why = Server.find_rex({ inside = true })
if not rex_bin then
  io.stderr:write("  SKIP  scratch server: " .. tostring(why) .. "\n")
  return
end

local T = require("helpers.build").new("block_grant_server")
local eq, check = T.assert_eq, T.assert_true
root_dir = require("helpers.host").root(root_dir)

-- Rex makes a socket for each block under the server's home directory, and leaves a block out when
-- that path has more than 103 bytes on macOS. `T.tmp` is too long for that.
local base = ("%s/clutch_g_%d"):format(require("helpers.tmp").base(), math.random(10000, 99999))
assert(Fs.mkdir(base), "the scratch server's directory")

-- See tests/block_server_spec.lua.
local ANSWERS = [[#!/bin/sh
eval "exec 8<&${REX_PLUGIN_PIPES%,*} 9>&${REX_PLUGIN_PIPES#*,}"
while read -r line <&8; do
  case $line in
  *'"type":"hello"'*) printf '{"type":"welcome","version":"v1","creators":[]}\n' >&9 ;;
  *'"type":"shutdown"'*) exit 0 ;;
  esac
done
]]

local repo = T.make_repo("weather", "weather")
local program = Util.join(repo.work, "bin", "p")
assert(Fs.write_file(program, ANSWERS))
assert(Process.exec({ "/bin/chmod", "+x", program }, { timeout = 5 }).ok)
repo.commit("README.md", "one\n")

local opts = T.options(Util.join(T.tmp, "root"), {
  actions = { enabled = true },
  security = { require_revision_approval = true },
})
local config = Util.join(opts.config_dir, "init.lua")
local function configure(block)
  assert(Fs.write_file(
    config,
    table.concat({
      ("package.path = %q .. package.path"):format(root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;"),
      ("require('clutch').setup({ { name = 'weather', url = %q, block = %s } }, %s)"):format(
        repo.url,
        block,
        Util.inspect(opts)
      ),
      "rex.action({ name = 'api', title = 'api', run = function() return { plugin = type(rex.plugin) } end })",
      "",
    }, "\n")
  ))
end
configure("'bin/p'")

local ok, err = pcall(Server.with, {
  rex = rex_bin,
  base = base,
  config = config,
  env = { "REX_BIN_DIR=" .. Util.dirname(rex_bin), "GIT_ALLOW_PROTOCOL=file" },
}, function(server)
  --- Start a run and wait for its end. Returns its log.
  local function run(code, action, ...)
    local res = assert(server.exec({ "do", action, "--json", "plugin=weather", ... }, 20))
    check(res.ok, res.stderr .. res.stdout)
    local data = assert(Util.json_decode(res.stdout))
    local job = data.result or data
    check(job.started and job.id, res.stdout)
    local exit = Util.join(opts.state_dir, "jobs", "runs", job.id, "exit")
    for _ = 1, 300 do
      if Fs.fast_file_exists(exit) then
        break
      end
      Server.pause(0.05)
    end
    local log = assert(Fs.read_file(job.log))
    eq(tonumber(Fs.read_file(exit) or ""), code, log)
    return log
  end
  local function approve(target)
    local log = run(0, "clutch_revision", "action=review", "target=" .. target)
    run(0, "clutch_revision", "action=approve", "token=" .. assert(log:match("token%s+(%x+)"), log))
  end
  local function status()
    local result, text = server.action("clutch_status")
    check(type(result) == "table" and result.plugins, text)
    for _, p in ipairs(result.plugins) do
      if p.name == "weather" then
        return p
      end
    end
  end
  --- What Health says about the block, once it matches `want`: Rex starts a program a moment
  --- after the reload.
  local function health(want)
    local found
    for _ = 1, 50 do
      for _, c in ipairs(server.action("clutch_health").checks) do
        if c.label == "weather" and c.detail:find("^block ") then
          found = c.level .. " " .. c.detail
        end
      end
      if found and found:find(want) then
        return
      end
      Server.pause(0.1)
    end
    error("wanted " .. want .. ", got " .. tostring(found), 0)
  end
  local runs_blocks = server.action("api").plugin ~= "nil"

  T.test("a changed command stops the block and not the plugin, until its own review", function()
    approve("install")
    run(0, "clutch_install")
    local p = status()
    check(p.loaded and not p.block_approval, Util.inspect(p))
    if runs_blocks then
      health("^ok block running")
    end

    configure("{ program = 'bin/p', args = { 'private-argument' } }")
    local reload = assert(server.exec({ "config", "reload" }, 20))
    check(reload.ok, reload.stderr .. reload.stdout)
    p = status()
    check(p.loaded and not p.held_back, Util.inspect(p))
    check(p.needs_block_approval and p.block_approval:find("^Block approval required"), Util.inspect(p))
    if runs_blocks then
      health("^warn block not declared: Block approval required")
      local answer = assert(server.exec({ "server", "status", "--json" }, 10))
      check(not answer.stdout:find("clutch.weather", 1, true), answer.stdout)
    end

    local log = run(0, "clutch_revision", "action=review", "target=current")
    check(log:find("arguments  Hidden", 1, true) and not log:find("private-argument", 1, true), log)
    run(0, "clutch_revision", "action=approve", "token=" .. assert(log:match("token%s+(%x+)"), log))
    p = status()
    check(not p.block_approval, Util.inspect(p))
    if runs_blocks then
      health("^ok block running")
    end
  end)
end)
Fs.rm_rf(base)
if not ok then
  error(err, 0)
end

T.finish()
