-- Rex's hash of the config covers the files clutch.rex loads (docs/decisions.md 31).
--
-- A Rex client keeps its keymap after a reload when the reload's hash is the one it has, and
-- Rex's hash covers only the config file and what Rex's own module searcher read. So the hash
-- has to change whenever a file clutch.rex loaded at config load did: a plugin's modules and
-- `plugin/*.lua` files, its metadata file, and the spec files. Otherwise the Rex app keeps its
-- old keys after a run installs or updates a plugin.
--
-- This needs a server to ask for the hash, so it runs only under a standalone interpreter,
-- when a `rex` binary is found, against a scratch Rex server of its own (the code under test
-- runs in that server's GopherLua). Set CLUTCH_TEST_NO_SERVER=1 to skip it, or CLUTCH_TEST_REX
-- to pick the binary.
--
--   luajit tests/config_hash_spec.lua
--   lua5.4 tests/config_hash_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local Server = require("helpers.server")
local T = require("helpers.build").new("config_hash")

io.stderr:write("Running clutch.rex config hash tests in " .. _VERSION .. "...\n")

-- Child processes run elsewhere, so make root_dir absolute.
if root_dir:sub(1, 1) ~= "/" then
  local res = assert(Process.exec({ "pwd" }, { timeout = 5 }))
  root_dir = Util.trim(res.stdout) .. "/" .. root_dir:gsub("^%./?", "")
  root_dir = root_dir:gsub("/$", "")
end

--- A Rex config under `base` that sets clutch.rex up with `specs_lua`. Its directory is the
--- config directory, so `{ import = "plugins" }` reads `<base>/config/plugins/*.lua`.
local function make_config(base, specs_lua)
  local dir = Util.join(base, "config")
  local config = Util.join(dir, "init.lua")
  Fs.mkdir_p(dir)
  assert(Fs.write_file(
    config,
    table.concat({
      -- A server's config load finds clutch.rex only through package.path.
      ("package.path = %q .. package.path"):format(root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;"),
      ("require(%q).setup(%s, {"):format("clutch", specs_lua),
      ("  config_dir = %q, root = %q,"):format(dir, Util.join(base, "data")),
      ("  lockfile = %q, state_dir = %q,"):format(Util.join(dir, "clutch-lock.json"), Util.join(base, "state")),
      "  git = { filter = false },",
      "})",
      "",
    }, "\n")
  ))
  return config
end

local function write(path, content)
  Fs.mkdir_p(Util.dirname(path))
  assert(Fs.write_file(path, content))
end

local function append(path, text)
  local f = assert(io.open(path, "a"))
  f:write(text)
  f:close()
end

--- What the server says about its last load of the config: `{ generation, hash }`.
local function config_of(server)
  local res = assert(server.exec({ "api", "call", "server.status" }, 10))
  local status = Util.json_decode(res.stdout)
  T.assert_true(type(status) == "table" and type(status.config) == "table", res.stdout .. res.stderr)
  T.assert_true(type(status.config.hash) == "string" and status.config.hash ~= "", "a hash: " .. res.stdout)
  return status.config
end

--- Reload the server's config, fail on an error in it, and return `config_of(server)`.
local function reload(server)
  local res = assert(server.exec({ "config", "reload" }, 20))
  T.assert_true(res.ok, "config reload: " .. res.stdout .. res.stderr)
  return config_of(server)
end

--- The names of the server's actions, as one text.
local function actions_of(server)
  local res = assert(server.exec({ "actions" }, 10))
  return res.stdout .. res.stderr
end

local rex_bin, why_not = Server.find_rex()
if not rex_bin then
  io.stderr:write("  SKIP  scratch server: " .. why_not .. "\n")
else
  T.test("a run that installs a plugin changes the hash its reload reports", function()
    local base = Util.join(T.tmp, "run")
    local repo = T.make_repo("hk", "hk")
    repo.commit(
      "lua/hk/init.lua",
      table.concat({
        "local M = {}",
        "function M.setup()",
        "  rex.action({ name = 'hk_act', title = 'Hk', run = function() end })",
        "  rex.bind('ctrl+cmd+9', 'hk_act')",
        "end",
        "return M",
        "",
      }, "\n")
    )
    local config = make_config(base, ("{ { url = %q, name = 'hk', opts = {} } }"):format(repo.url))
    Server.with({
      rex = rex_bin,
      base = base,
      config = config,
      env = { "REX_CLUTCH_PATH=" .. root_dir },
    }, function(server)
      local before = config_of(server)
      T.assert_true(not actions_of(server):find("hk_act", 1, true), "the plugin isn't installed yet")
      T.assert_eq(reload(server).hash, before.hash, "a reload that changes nothing keeps the hash")

      local res =
        assert(server.exec({ "do", Util.join(root_dir, "bin", "clutch.lua"), "cmd=sync", "config=" .. config }, 120))
      local text = res.stdout .. res.stderr
      T.assert_true(text:find("installed  hk", 1, true), text)
      T.assert_true(text:find("Reloaded the Rex config.", 1, true), text)

      local after = config_of(server)
      T.assert_true(after.generation > before.generation + 1, "the run reloaded the config")
      T.assert_true(actions_of(server):find("hk_act", 1, true), "the plugin's action is there after the run's reload")
      local keymap = assert(server.exec({ "api", "call", "client.keymap" }, 10))
      T.assert_true(keymap.stdout:find("hk_act", 1, true), "its key is in the keymap")
      -- The Rex app fetches its keymap again only when this differs.
      T.assert_true(after.hash ~= before.hash, "the hash changed with the plugin: " .. after.hash)
      T.assert_eq(reload(server).hash, after.hash, "and stays while nothing changes")
    end)
  end)

  T.test("the hash follows each file clutch.rex loads at config load, and only those", function()
    local base = Util.join(T.tmp, "files")
    local plugin = Util.join(base, "loc")
    local files = {
      spec = Util.join(base, "config", "plugins", "loc.lua"),
      main = Util.join(plugin, "lua", "loc", "init.lua"),
      required = Util.join(plugin, "lua", "loc", "extra.lua"),
      sourced = Util.join(plugin, "plugin", "auto.lua"),
      metadata = Util.join(plugin, "clutch.lua"),
      unused = Util.join(plugin, "lua", "loc", "unused.lua"),
      readme = Util.join(plugin, "README.md"),
    }
    write(files.spec, ("return { { dir = %q, name = 'loc', opts = {} } }\n"):format(plugin))
    write(
      files.main,
      table.concat({
        "local Extra = require('loc.extra')",
        "local M = {}",
        "function M.setup()",
        "  rex.action({ name = Extra.name, title = 'Loc', run = function() end })",
        "end",
        "return M",
        "",
      }, "\n")
    )
    write(files.required, "return { name = 'loc_ready' }\n")
    write(files.sourced, "rex.action({ name = 'loc_auto', title = 'Loc auto', run = function() end })\n")
    write(files.metadata, "return { opts = { from_metadata = true } }\n")
    write(files.unused, "return {}\n")
    write(files.readme, "# loc\n")

    local config = make_config(base, "{ { import = 'plugins' } }")
    Server.with({
      rex = rex_bin,
      base = base,
      config = config,
      env = { "REX_CLUTCH_PATH=" .. root_dir },
    }, function(server)
      local actions = actions_of(server)
      T.assert_true(actions:find("loc_ready", 1, true), "the plugin's module loaded: " .. actions)
      T.assert_true(actions:find("loc_auto", 1, true), "its plugin/ file was sourced: " .. actions)
      local hash = config_of(server).hash
      T.assert_eq(reload(server).hash, hash, "a reload that changes nothing keeps the hash")

      for _, case in ipairs({
        { "spec", "a spec file", true },
        { "main", "the plugin's main module", true },
        { "required", "a module the plugin requires", true },
        { "sourced", "a plugin/ file", true },
        { "metadata", "the plugin's metadata file", true },
        { "unused", "a module nothing loads", false },
        { "readme", "a file that isn't Lua", false },
      }) do
        local name, what, changes = case[1], case[2], case[3]
        append(files[name], "\n-- changed\n")
        local now = reload(server).hash
        if changes then
          T.assert_true(now ~= hash, "a change to " .. what .. " changes the hash")
        else
          T.assert_eq(now, hash, "a change to " .. what .. " leaves the hash alone")
        end
        hash = now
      end
      T.assert_true(actions_of(server):find("loc_ready", 1, true), "the plugin still loads after the edits")
    end)
  end)
end

T.finish()
