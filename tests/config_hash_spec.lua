-- Rex's hash of the config covers what clutch.rex loads and registers (docs/decisions.md 32).
--
-- A Rex client keeps its keymap after a reload when the reload's hash is the one it has, and
-- Rex's hash covers only the config file and what Rex's own module searcher read. So the hash
-- has to change whenever a file clutch.rex loaded at config load did (a plugin's modules and
-- `plugin/*.lua` files, its metadata file, the spec files), and whenever clutch.rex did
-- something else for a plugin than the load before: a plugin whose actions and keys are
-- declared in its spec gets them once it is installed, with no file of its own read. Otherwise
-- the Rex app keeps its old keys after a run installs or updates a plugin.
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
--- config directory, so `{ import = "plugins" }` reads `<base>/config/plugins/*.lua`. `around`
--- is Lua to run before and after `setup()`.
---@param base string
---@param specs_lua string
---@param around? {before?: string, after?: string}
local function make_config(base, specs_lua, around)
  local dir = Util.join(base, "config")
  local config = Util.join(dir, "init.lua")
  Fs.mkdir_p(dir)
  assert(Fs.write_file(
    config,
    table.concat({
      -- A server's config load finds clutch.rex only through package.path.
      ("package.path = %q .. package.path"):format(root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;"),
      around and around.before or "",
      ("require(%q).setup(%s, {"):format("clutch", specs_lua),
      ("  config_dir = %q, root = %q,"):format(dir, Util.join(base, "data")),
      ("  lockfile = %q, state_dir = %q,"):format(Util.join(dir, "clutch-lock.json"), Util.join(base, "state")),
      "  git = { filter = false },",
      "})",
      around and around.after or "",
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

--- Whether the server has an action of this name.
local function has_action(server, name)
  return actions_of(server):find(name, 1, true) ~= nil
end

--- Whether the keymap a client gets from the server binds something to the action `name`.
local function has_key_for(server, name)
  local res = assert(server.exec({ "api", "call", "client.keymap" }, 10))
  return res.stdout:find(name, 1, true) ~= nil
end

--- Run `bin/clutch.lua cmd=sync` against the server; returns what it printed.
local function sync(server, config)
  local res =
    assert(server.exec({ "do", Util.join(root_dir, "bin", "clutch.lua"), "cmd=sync", "config=" .. config }, 120))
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

      local text = sync(server, config)
      T.assert_true(text:find("installed  hk", 1, true), text)
      T.assert_true(text:find("Reloaded the Rex config.", 1, true), text)

      local after = config_of(server)
      T.assert_true(after.generation > before.generation + 1, "the run reloaded the config")
      T.assert_true(actions_of(server):find("hk_act", 1, true), "the plugin's action is there after the run's reload")
      T.assert_true(has_key_for(server, "hk_act"), "its key is in the keymap")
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
      -- The plugin `./rel`: a path the server looks up in its working directory, `base`.
      relative = Util.join(base, "rel", "lua", "rel", "init.lua"),
    }
    write(
      files.spec,
      ("return { { dir = %q, name = 'loc', opts = {} }, { './rel', name = 'rel', opts = {} } }\n"):format(plugin)
    )
    write(
      files.relative,
      "return { setup = function() rex.action({ name = 'rel_ready', title = 'Rel', run = function() end }) end }\n"
    )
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
      cwd = base,
      env = { "REX_CLUTCH_PATH=" .. root_dir },
    }, function(server)
      local actions = actions_of(server)
      T.assert_true(actions:find("loc_ready", 1, true), "the plugin's module loaded: " .. actions)
      T.assert_true(actions:find("loc_auto", 1, true), "its plugin/ file was sourced: " .. actions)
      T.assert_true(actions:find("rel_ready", 1, true), "the plugin at ./rel loaded: " .. actions)
      local hash = config_of(server).hash
      T.assert_eq(reload(server).hash, hash, "a reload that changes nothing keeps the hash")

      for _, case in ipairs({
        { "spec", "a spec file", true },
        { "main", "the plugin's main module", true },
        { "required", "a module the plugin requires", true },
        { "sourced", "a plugin/ file", true },
        { "metadata", "the plugin's metadata file", true },
        { "relative", "the module of a plugin given by a relative path", true },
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

  -- A plugin whose actions and keys are declared in its spec: installing it changes what
  -- clutch.rex registers, and no file is read that wasn't read before.
  T.test("a run that installs a plugin with declared actions and keys changes the hash", function()
    local base = Util.join(T.tmp, "decl")
    local config = make_config(base, "{ { import = 'plugins' } }")
    --- A repo with no Lua in it, and the spec file that declares the plugin's action and key.
    local function declare(name, lazy, key)
      local repo = T.make_repo(name, name)
      repo.commit("lua/" .. name .. "/init.lua", nil)
      repo.commit("README.md", "# " .. name .. "\n")
      write(
        Util.join(base, "config", "plugins", name .. ".lua"),
        table.concat({
          ("return { { url = %q, name = %q, lazy = %s,"):format(repo.url, name, tostring(lazy)),
          ("  actions = { { name = '%s_act', title = %q, run = function() end } },"):format(name, name),
          ("  keys = { { %q, '%s_act' } } } }"):format(key, name),
          "",
        }, "\n")
      )
    end
    declare("dlazy", true, "ctrl+cmd+7")
    Server.with({
      rex = rex_bin,
      base = base,
      config = config,
      env = { "REX_CLUTCH_PATH=" .. root_dir },
    }, function(server)
      for _, case in ipairs({ { "dlazy", "a lazy plugin" }, { "deager", "a plugin that loads at startup" } }) do
        local name, what = case[1], case[2]
        local act = name .. "_act"
        if name == "deager" then
          declare(name, false, "ctrl+cmd+6")
        end
        local before = reload(server).hash
        T.assert_true(not has_action(server, act), what .. " isn't installed yet")
        T.assert_eq(reload(server).hash, before, "a reload that changes nothing keeps the hash")

        local text = sync(server, config)
        T.assert_true(text:find("installed  " .. name, 1, true), text)
        T.assert_true(has_action(server, act), "the action of " .. what .. " is there after the run's reload")
        T.assert_true(has_key_for(server, act), "and its key is in the keymap")
        local after = config_of(server).hash
        T.assert_true(after ~= before, "installing " .. what .. " changes the hash: " .. after)
        T.assert_eq(reload(server).hash, after, "and it stays while nothing changes")
      end
    end)
  end)

  -- Whatever decides that a plugin gets its actions and keys: none of these changes a file
  -- that Rex or clutch.rex compiles.
  T.test("the hash follows what clutch.rex registers and runs for a plugin", function()
    local base = Util.join(T.tmp, "does")
    local flag = Util.join(base, "flag")
    local values = Util.join(base, "values")
    local lazy_dir, eager_dir = Util.join(base, "lz"), Util.join(base, "eg")
    write(Util.join(lazy_dir, "README.md"), "# lz\n")
    write(values, "one")
    local config = make_config(
      base,
      table.concat({
        "{",
        -- `cond` and the key's arguments come from files the config reads as data.
        ("  { dir = %q, name = 'lz', lazy = true,"):format(lazy_dir),
        ("    cond = function() local f = io.open(%q) if f then f:close() end return f ~= nil end,"):format(flag),
        "    actions = { { name = 'lz_act', title = 'Lz', run = function() end } },",
        "    keys = function()",
        ("      local f = assert(io.open(%q)) local v = f:read('*a') f:close()"):format(values),
        "      return { { 'ctrl+cmd+5', 'lz_act', args = { value = v } } }",
        "    end },",
        -- No declared action: its `config` function registers one when the plugin loads.
        ("  { dir = %q, name = 'eg',"):format(eager_dir),
        "    config = function() rex.action({ name = 'eg_act', title = 'Eg', run = function() end }) end },",
        "}",
      }, " ")
    )
    Server.with({
      rex = rex_bin,
      base = base,
      config = config,
      env = { "REX_CLUTCH_PATH=" .. root_dir },
    }, function(server)
      local hash = config_of(server).hash
      T.assert_true(not has_action(server, "lz_act"), "`cond` is false: nothing is registered")
      T.assert_true(not has_action(server, "eg_act"), "the plugin's directory isn't there: it doesn't load")
      T.assert_eq(reload(server).hash, hash, "a reload that changes nothing keeps the hash")

      --- Reload after `change()`; the hash has to differ from the one before.
      local function changed(what, change)
        change()
        local now = reload(server).hash
        T.assert_true(now ~= hash, what .. " changes the hash")
        hash = now
        T.assert_eq(reload(server).hash, hash, "and it stays while nothing changes (" .. what .. ")")
      end

      changed("a `cond` that turns true", function()
        write(flag, "")
      end)
      T.assert_true(has_action(server, "lz_act") and has_key_for(server, "lz_act"), "the action and key are registered")
      changed("a declared key whose arguments changed", function()
        write(values, "two")
      end)
      changed("a plugin directory that appears", function()
        write(Util.join(eager_dir, "README.md"), "# eg\n")
      end)
      T.assert_true(has_action(server, "eg_act"), "the plugin loaded and its `config` ran")
      changed("a `cond` that turns false", function()
        os.remove(flag)
      end)
      T.assert_true(not has_action(server, "lz_act"), "the action is gone again")
    end)
  end)

  -- Rex tries the bindings of a key in the order the keymap gives them, which follows the
  -- order they were registered in. A `priority` that the spec computes changes that order and
  -- nothing else: the same things are registered, and no Lua file changed.
  T.test("the hash follows the order things are registered in", function()
    local base = Util.join(T.tmp, "order")
    local priority = Util.join(base, "priority")
    local first_dir, second_dir = Util.join(base, "first"), Util.join(base, "second")
    write(Util.join(first_dir, "README.md"), "# first\n")
    write(Util.join(second_dir, "README.md"), "# second\n")
    write(priority, "10")
    local function plugin(name, dir, prio)
      return table.concat({
        ("{ dir = %q, name = %q, lazy = false, priority = %s,"):format(dir, name, prio),
        ("  actions = { { name = '%s_act', title = %q, run = function() end } },"):format(name, name),
        ("  keys = { { 'ctrl+cmd+5', '%s_act' } } },"):format(name),
      }, " ")
    end
    local read_priority = ("(function() local f = assert(io.open(%q)) local n = tonumber(f:read('*a')) f:close() return n end)()"):format(
      priority
    )
    -- Lazy plugins, and a loaded plugin's modes, are gone through in the order a table gives
    -- them: that has to be the same at every load, or the hash would never stay.
    local walked = {}
    for _, name in ipairs({ "zeta", "alpha", "mid", "omega", "beta" }) do
      write(Util.join(base, name, "README.md"), "# " .. name .. "\n")
      walked[#walked + 1] = ("{ dir = %q, name = %q, lazy = true, keys = { { 'ctrl+cmd+4', 'pane.close' } } },"):format(
        Util.join(base, name),
        name
      )
    end
    write(Util.join(base, "modal", "README.md"), "# modal\n")
    walked[#walked + 1] = ("{ dir = %q, name = 'modal', modes = { ['order-z'] = {}, ['order-a'] = {}, ['order-m'] = {} } },"):format(
      Util.join(base, "modal")
    )
    local config = make_config(
      base,
      "{ "
        .. plugin("first", first_dir, read_priority)
        .. " "
        .. plugin("second", second_dir, "50")
        .. " "
        .. table.concat(walked, " ")
        .. " }"
    )
    Server.with({
      rex = rex_bin,
      base = base,
      config = config,
      env = { "REX_CLUTCH_PATH=" .. root_dir },
    }, function(server)
      --- The actions bound to the key, in the keymap's order.
      local function bound()
        local res = assert(server.exec({ "api", "call", "client.keymap" }, 10))
        local keymap = Util.json_decode(res.stdout)
        T.assert_true(type(keymap) == "table" and type(keymap.bindings) == "table", res.stdout .. res.stderr)
        local actions = {}
        for _, binding in ipairs(keymap.bindings) do
          if type(binding.keys) == "table" and binding.keys[1] == "ctrl+cmd+5" then
            actions[#actions + 1] = tostring(binding.action)
          end
        end
        return table.concat(actions, " ")
      end
      local hash = config_of(server).hash
      local before = bound()
      T.assert_true(
        before:find("first_act", 1, true) and before:find("second_act", 1, true),
        "both bind it: " .. before
      )
      for _ = 1, 3 do
        T.assert_eq(reload(server).hash, hash, "a reload that changes nothing keeps the hash")
      end

      write(priority, "100")
      local now = reload(server).hash
      local after = bound()
      T.assert_true(after ~= before, "the keymap has them the other way round: " .. before .. " -> " .. after)
      T.assert_true(now ~= hash, "and the hash changed with the order")
      T.assert_eq(reload(server).hash, now, "and it stays while nothing changes")
    end)
  end)

  -- Loads share the state directory: two servers, or a server and `rex config check`. One that
  -- did something else for plugins must never have its record read in place of this load's.
  -- The worst one to get is the record of this server's last load: the hash then stays.
  T.test("the record of another load at the same moment never stands in for this load's", function()
    local base = Util.join(T.tmp, "race")
    local values = Util.join(base, "values")
    local previous = Util.join(base, "previous-record")
    local tidy = Util.join(base, "tidy-now")
    local state = Util.join(base, "state")
    local plugin = Util.join(base, "lz")
    write(Util.join(plugin, "README.md"), "# lz\n")
    write(values, "one")
    local config = make_config(
      base,
      table.concat({
        ("{ { dir = %q, name = 'lz', lazy = true,"):format(plugin),
        "  actions = { { name = 'lz_act', title = 'Lz', run = function() end } },",
        "  keys = function()",
        ("    local f = assert(io.open(%q)) local v = f:read('*a') f:close()"):format(values),
        "    return { { 'ctrl+cmd+5', 'lz_act', args = { value = v } } }",
        "  end } }",
      }, " "),
      {
        -- Stand in for the other load: just before Rex reads this load's record, a load that
        -- did what this server's last load did gives its record to its own Rex.
        before = table.concat({
          "local Source = require('clutch.core.source')",
          "local Loader = require('clutch.core.loader')",
          "local rex_searcher = package.loaders[2]",
          "local other = false",
          "package.loaders[2] = function(name)",
          "  if other then return function() end end", -- the other load's Rex, not this one's
          ("  local f = package.path:sub(1, %d) == %q and io.open(%q)"):format(#state, state, previous),
          "  if f then",
          "    local lines = {}",
          "    for line in f:lines() do lines[#lines + 1] = line end",
          "    f:close()",
          "    local did, published, path = Source._did, Source._published, package.path",
          "    Source._did, other = lines, true",
          "    pcall(Source.publish, Loader.did_dir())",
          "    Source._did, Source._published, other, package.path = did, published, false, path",
          -- And once, when asked to, a run tidies the directory at that moment.
          ("    if os.remove(%q) then Source.prune(Loader.did_dir()) end"):format(tidy),
          "  end",
          "  return rex_searcher(name)",
          "end",
        }, "\n"),
        -- What this load did, for the next one's stand-in.
        after = table.concat({
          ("local f = assert(io.open(%q, 'w'))"):format(previous),
          "f:write(table.concat(Source._did, '\\n'), '\\n')",
          "f:close()",
        }, "\n"),
      }
    )
    Server.with({
      rex = rex_bin,
      base = base,
      config = config,
      env = { "REX_CLUTCH_PATH=" .. root_dir },
    }, function(server)
      local function keymap()
        return assert(server.exec({ "api", "call", "client.keymap" }, 10)).stdout
      end
      local hash = config_of(server).hash
      T.assert_true(keymap():find('"one"', 1, true), "the key's argument: " .. keymap())
      T.assert_eq(reload(server).hash, hash, "the other load did the same: the hash stays")

      write(values, "two")
      local now = reload(server).hash
      T.assert_true(keymap():find('"two"', 1, true), "the key has its new argument")
      T.assert_true(now ~= hash, "the hash changed, though the other load gave the record of the load before")
      hash = now
      T.assert_eq(reload(server).hash, hash, "and it stays while nothing changes")

      -- A run tidies the directory between this load's write and Rex's read: the load puts
      -- its record back.
      write(tidy, "")
      write(values, "three")
      now = reload(server).hash
      T.assert_true(not Fs.fast_file_exists(tidy), "the directory was tidied during the load")
      T.assert_true(keymap():find('"three"', 1, true), "the key has its new argument")
      T.assert_true(now ~= hash, "the hash changed, though this load's record was removed once before Rex read it")
      T.assert_eq(reload(server).hash, now, "and it stays while nothing changes")
    end)
  end)
end

T.finish()
