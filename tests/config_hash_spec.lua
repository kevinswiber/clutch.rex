-- A Rex client can keep its keymap after a reload with the same hash (docs/decisions.md 32).
--
-- Older servers hash the config file and the files their module searcher reads. Newer ones
-- hash the keymap itself. On both, changing a binding must change the hash, even when the
-- only thing that changed on disk was the presence of a plugin with keys in its spec.
--
-- This needs a server to ask for the hash, so it runs only under a standalone interpreter,
-- when a `rex` binary is found, against a scratch Rex server of its own (the code under test
-- runs in that server's GopherLua). Set CLUTCH_TEST_NO_SERVER=1 to skip it, or CLUTCH_TEST_REX
-- to pick the binary.
--
--   luajit tests/config_hash_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Util = require("clutch.core.util")
local Server = require("helpers.server")
local TestGit = require("helpers.git")
local T = require("helpers.build").new("config_hash")

io.stderr:write("Running clutch.rex config hash tests in " .. _VERSION .. "...\n")

--- A Rex config under `base` that sets clutch.rex up with `specs_lua`. Its directory is the
--- config directory, so `{ import = "plugins" }` reads `<base>/config/plugins/*.lua`. `around`
--- is Lua to run before and after `setup()`.
---@param base string
---@param specs_lua string
---@param around? {before?: string, after?: string, pkg_format?: string, strict?: boolean}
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
      around and around.strict and "  security = { strict_lockfile = true }," or "",
      around and around.pkg_format and ("  pkg = { format = %q },"):format(around.pkg_format) or "",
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

--- Read the bindings themselves. An action can appear in the action list without a key.
local function bindings_of(server, expected_hash)
  local res = assert(server.exec({ "api", "call", "client.keymap" }, 10))
  local keymap = Util.json_decode(res.stdout)
  T.assert_true(res.ok and type(keymap) == "table" and type(keymap.bindings) == "table", res.stdout .. res.stderr)
  if expected_hash then
    T.assert_eq(keymap.config.hash, expected_hash, "client.keymap and server.status agree")
  end
  return keymap.bindings
end

local function binding_for(server, name, expected_hash)
  for _, binding in ipairs(bindings_of(server, expected_hash)) do
    if binding.action == name then
      return binding
    end
  end
  error("no binding for " .. name)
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
  -- The scratch server starts child processes outside the repository.
  root_dir = require("helpers.host").root(root_dir)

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
      T.assert_eq(binding_for(server, "hk_act").keys[1], "ctrl+cmd+9")
      -- The Rex app fetches its keymap again only when this differs.
      T.assert_true(after.hash ~= before.hash, "the hash changed with the plugin: " .. after.hash)
      T.assert_eq(reload(server).hash, after.hash, "and stays while nothing changes")
    end)
  end)

  T.test("a binding supplied by a JSON manifest changes the server and client hash together", function()
    local base = Util.join(T.tmp, "manifest")
    local plugin = Util.join(base, "jsonkeys")
    local path = Util.join(plugin, "clutch.json")
    write(
      Util.join(plugin, "lua", "jsonkeys.lua"),
      [[
      return { setup = function(opts) rex.bind(opts.key, "pane.split") end }
    ]]
    )
    write(path, '{"opts":{"key":"ctrl+cmd+7"}}')
    local config = make_config(base, ('{ { dir = %q, name = "jsonkeys" } }'):format(plugin), { pkg_format = "json" })
    Server.with({
      rex = rex_bin,
      base = base,
      config = config,
      env = { "REX_CLUTCH_PATH=" .. root_dir },
    }, function(server)
      local function has_key(hash, key)
        for _, binding in ipairs(bindings_of(server, hash)) do
          if binding.action == "pane.split" and binding.keys[1] == key then
            return true
          end
        end
        return false
      end
      local before = config_of(server).hash
      T.assert_true(has_key(before, "ctrl+cmd+7"))
      T.assert_eq(reload(server).hash, before)
      write(path, '{"opts":{"key":"ctrl+cmd+8"}}')
      local after = reload(server).hash
      T.assert_true(after ~= before, "the JSON file alone changed the key")
      T.assert_true(has_key(after, "ctrl+cmd+8") and not has_key(after, "ctrl+cmd+7"))
      T.assert_eq(reload(server).hash, after)
    end)
  end)

  T.test("the hash follows key changes in each kind of file clutch.rex loads", function()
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
      ("return { { dir = %q, name = 'loc', opts = { spec_key = 'ctrl+cmd+1' } }, "):format(plugin)
        .. "{ './rel', name = 'rel', opts = {} } }\n"
    )
    write(files.relative, "return { setup = function() rex.bind('ctrl+cmd+6', 'pane.split') end }\n")
    write(
      files.main,
      table.concat({
        "local Extra = require('loc.extra')",
        "local M = {}",
        "function M.setup(opts)",
        "  rex.bind(opts.spec_key, 'pane.split')",
        "  rex.bind('ctrl+cmd+2', 'pane.split')",
        "  rex.bind(Extra.key, 'pane.split')",
        "  rex.bind(opts.metadata_key, 'pane.split')",
        "end",
        "return M",
        "",
      }, "\n")
    )
    write(files.required, "return { key = 'ctrl+cmd+3' }\n")
    write(files.sourced, "rex.bind('ctrl+cmd+4', 'pane.split')\n")
    write(files.metadata, "return { opts = { metadata_key = 'ctrl+cmd+5' } }\n")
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
      local function split_keys(expected_hash)
        local keys = {}
        for _, binding in ipairs(bindings_of(server, expected_hash)) do
          if binding.action == "pane.split" then
            keys[binding.keys[1]] = true
          end
        end
        return keys
      end
      local hash = config_of(server).hash
      T.assert_eq(reload(server).hash, hash, "a reload that changes nothing keeps the hash")

      -- A trailing comment in init.lua tells us whether this server hashes files.
      -- Only the comment checks depend on the answer. Key changes always count.
      append(config, "\n-- changed\n")
      local now = reload(server).hash
      local hashes_files = now ~= hash
      hash = now
      for _, name in ipairs({ "unused", "readme" }) do
        append(files[name], "\n-- changed\n")
        T.assert_eq(reload(server).hash, hash, name .. " isn't loaded")
      end

      local keys = split_keys(hash)
      for i, name in ipairs({ "spec", "main", "required", "sourced", "metadata", "relative" }) do
        local path = files[name]
        append(path, "\n-- changed\n")
        now = reload(server).hash
        T.assert_eq(now ~= hash, hashes_files, name .. " treats a trailing comment like init.lua")
        hash = now

        local old = "ctrl+cmd+" .. i
        local new = "ctrl+" .. i
        T.assert_true(keys[old] and not keys[new], name .. " supplies " .. old)
        local text = assert(Fs.read_file(path))
        write(path, (text:gsub("ctrl%+cmd%+" .. i, new)))
        now = reload(server).hash
        keys = split_keys(now)
        T.assert_true(keys[new] and not keys[old], name .. " changed " .. old .. " to " .. new)
        T.assert_true(now ~= hash, name .. " changed the binding but kept the hash")
        hash = now
      end
      T.assert_eq(reload(server).hash, hash, "the edited keymap keeps its hash on another reload")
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
      for _, case in ipairs({
        { "dlazy", "a lazy plugin", "ctrl+cmd+7" },
        { "deager", "a plugin that loads at startup", "ctrl+cmd+6" },
      }) do
        local name, what, key = case[1], case[2], case[3]
        local act = name .. "_act"
        if name == "deager" then
          declare(name, false, key)
        end
        local before = reload(server).hash
        T.assert_true(not has_action(server, act), what .. " isn't installed yet")
        T.assert_eq(reload(server).hash, before, "a reload that changes nothing keeps the hash")

        local text = sync(server, config)
        T.assert_true(text:find("installed  " .. name, 1, true), text)
        T.assert_true(has_action(server, act), "the action of " .. what .. " is there after the run's reload")
        T.assert_eq(binding_for(server, act).keys[1], key, "the key of " .. what)
        local after = config_of(server).hash
        T.assert_true(after ~= before, "installing " .. what .. " changes the hash: " .. after)
        T.assert_eq(reload(server).hash, after, "and it stays while nothing changes")
      end
    end)
  end)

  local function check_thread_hash(name, lazy, around)
    local base = Util.join(T.tmp, name)
    local declared = Util.join(base, "declared")
    local repo = T.make_repo(name, "cokeys")
    local function revision(key)
      return repo.commit(
        "lua/cokeys/init.lua",
        ([[
        return { setup = function()
          rex.action({ name = "co_act", title = "Co", run = function() end })
          rex.bind(%q, "co_act")
        end }
      ]]):format(key)
      )
    end
    local first = revision("ctrl+cmd+6")
    local second = revision("ctrl+cmd+7")
    local config = make_config(
      base,
      ([[
      {
        { url = %q, name = "cokeys", lazy = %s, opts = {} },
        { dir = %q, name = "declared", lazy = true,
          actions = { { name = "declared_act", title = "Declared", run = function() end } },
          keys = { { "ctrl+cmd+8", "declared_act" } } },
      }
    ]]):format(repo.url, tostring(lazy), declared),
      around
    )
    local checkout = Util.join(base, "data", "cokeys")
    TestGit.run(base, { "clone", "-q", repo.url, checkout })
    local function select_revision(sha)
      TestGit.run(checkout, { "checkout", "-q", "--detach", sha })
      local pin = { cokeys = { url = repo.url, commit = sha, branch = "main" } }
      write(Util.join(base, "config", "clutch-lock.json"), assert(Util.json_encode(pin)))
    end
    select_revision(first)
    Server.with({ rex = rex_bin, base = base, config = config }, function(server)
      local initial = config_of(server).hash
      T.assert_eq(binding_for(server, "co_act", initial).keys[1], "ctrl+cmd+6")
      T.assert_true(not has_action(server, "declared_act"))
      write(Util.join(declared, "README.md"), "# declared\n")
      local installed = reload(server).hash
      T.assert_eq(binding_for(server, "declared_act", installed).keys[1], "ctrl+cmd+8")
      T.assert_eq(binding_for(server, "co_act", installed).keys[1], "ctrl+cmd+6")
      select_revision(second)
      local changed = reload(server).hash
      T.assert_eq(binding_for(server, "co_act", changed).keys[1], "ctrl+cmd+7")
      T.assert_true(installed ~= initial, "the spec's key changes the hash")
      T.assert_true(changed ~= installed, "the checked module's key changes the hash")
      T.assert_eq(reload(server).hash, changed, "an unchanged reload keeps the hash")
      T.assert_eq(binding_for(server, "co_act", changed).keys[1], "ctrl+cmd+7")
    end)
  end

  T.test("setup in a coroutine keeps declared keys and checked modules in the config hash", function()
    check_thread_hash("thread", false, { before = "coroutine.wrap(function()", after = "end)()", strict = true })
  end)

  T.test("a coroutine first requiring a lazy module after setup changes the hash with its key", function()
    check_thread_hash(
      "lazy_thread",
      true,
      { after = "coroutine.wrap(function() require('cokeys') end)()", strict = true }
    )
  end)

  T.test("the config first requiring a lazy module after coroutine setup changes the hash with its key", function()
    check_thread_hash("lazy_main", true, {
      before = "coroutine.wrap(function()",
      after = "end)()\nrequire('cokeys')",
      strict = true,
    })
  end)

  -- A lazy plugin without a Lua file, whose `config` in the spec binds a key. A marker that the
  -- config reads as data decides whether the config loads it, so nothing Rex reads changes.
  local function check_fileless_load(name, before, load)
    local base = Util.join(T.tmp, name)
    local dir, marker = Util.join(base, "probe"), Util.join(base, "marker")
    write(Util.join(dir, "README.md"), "# probe\n")
    local config = make_config(
      base,
      ([[
      { { dir = %q, name = "probe", lazy = true, config = function()
        rex.action({ name = "probe_act", title = "Probe", run = function() end })
        rex.bind("ctrl+cmd+9", "probe_act")
      end } }
    ]]):format(dir),
      { before = before, after = load:format(("local f = io.open(%q) if f then f:close()"):format(marker)) }
    )
    Server.with({ rex = rex_bin, base = base, config = config }, function(server)
      local without = config_of(server).hash
      T.assert_true(not has_action(server, "probe_act"), "the plugin isn't loaded yet")
      T.assert_eq(reload(server).hash, without, "a reload that changes nothing keeps the hash")
      write(marker, "")
      local with = reload(server).hash
      T.assert_eq(binding_for(server, "probe_act", with).keys[1], "ctrl+cmd+9")
      T.assert_true(with ~= without, "the hash changed with the key: " .. with)
      T.assert_eq(reload(server).hash, with, "and it stays while nothing changes")
    end)
  end

  T.test("a coroutine loading a plugin without Lua files after setup changes the hash with its key", function()
    check_fileless_load("bare_thread", "", "coroutine.wrap(function() %s require('clutch').load('probe') end end)()")
  end)

  T.test("the config loading a plugin without Lua files after coroutine setup changes the hash", function()
    check_fileless_load("bare_main", "coroutine.wrap(function()", "end)()\n%s require('clutch').load('probe') end")
  end)

  -- The outermost function of that coroutine isn't named after a file, as the config's own is.
  T.test("a coroutine of a chunk from a string running setup changes the hash like any other", function()
    check_fileless_load(
      "bare_chunk",
      "coroutine.wrap(assert(loadstring('local setup = ... setup()', 'bootstrap')))(function()",
      "end)\n%s require('clutch').load('probe') end"
    )
  end)

  -- The hash is settled once the config has loaded. A load after that must not leave a record,
  -- whatever started it and whatever stack it runs on.
  T.test("a load after the config load writes no record", function()
    local base = Util.join(T.tmp, "later")
    local ran = Util.join(base, "ran")
    local specs = {}
    for _, name in ipairs({ "act", "key", "timer", "event" }) do
      for _, plugin in ipairs({ name, name .. "_co" }) do
        local dir = Util.join(base, plugin)
        write(Util.join(dir, "README.md"), "# " .. plugin .. "\n")
        specs[#specs + 1] = ("{ dir = %q, name = %q, lazy = true, config = function() Ran(%q) end },"):format(
          dir,
          plugin,
          plugin
        )
      end
    end
    write(Util.join(base, "declared", "README.md"), "# declared\n")
    specs[#specs + 1] = ([[
      { dir = %q, name = "declared", lazy = true, config = function() Ran("declared") end,
        actions = { { name = "declared_act", title = "D", run = function() return "ok" end } } }
    ]]):format(Util.join(base, "declared"))
    local config = make_config(base, "{ " .. table.concat(specs, "\n") .. " }", {
      before = ([[
        function Ran(name) local f = assert(io.open(%q, "a")) f:write(name, " ") f:close() end
        function Both(name)
          require("clutch").load(name)
          coroutine.wrap(function() require("clutch").load(name .. "_co") end)()
          return "ok"
        end
      ]]):format(ran),
      after = ([[
        rex.action({ name = "load_act", title = "Load", run = function() return Both("act") end })
        rex.bind("ctrl+cmd+9", function() Both("key") end)
        -- Rex 1.1 runs a config's timers. 1.0.1 gives it none.
        if rex.after then Ran("has_timers") rex.after(0, function() Both("timer") end) end
        -- A coroutine of an action has the stack of one the config started, also for `setup()`.
        rex.action({ name = "setup_act", title = "Setup", run = function()
          coroutine.wrap(function()
            require("clutch").setup({ { name = "v", virtual = true, init = function() Ran("setup") end } }, {
              config_dir = %q, root = %q, state_dir = %q,
              actions = { enabled = false }, install = { missing = false },
            })
          end)()
          return "ok"
        end })
      ]]):format(Util.join(base, "config"), Util.join(base, "data"), Util.join(base, "state")),
    })
    local function records()
      local names = {}
      for _, file in ipairs(Fs.list_files(Util.join(base, "state", "config-load"), "*.lua")) do
        names[#names + 1] = Util.basename(file)
      end
      table.sort(names)
      return table.concat(names, " ")
    end
    Server.with({ rex = rex_bin, base = base, config = config }, function(server)
      local loaded = records()
      T.assert_true(loaded:match("^%x+%.lua$") ~= nil, "the config load left one record: " .. loaded)

      --- Wait until each of `names` ran, then look for a new record.
      local function check(what, names)
        local text, missing
        for _ = 1, 100 do
          text, missing = " " .. (Fs.read_file(ran) or ""), false
          for _, name in ipairs(names) do
            missing = missing or not text:find(" " .. name .. " ", 1, true)
          end
          if not missing then
            break
          end
          Server.pause(0.05)
        end
        T.assert_true(not missing, what .. " ran only:" .. text)
        T.assert_eq(records(), loaded, what)
      end
      local function call(args)
        local res = assert(server.exec(args, 20))
        T.assert_true(res.ok, res.stdout .. res.stderr)
        return Util.trim(res.stdout)
      end

      T.assert_eq((server.action("load_act")), "ok")
      check("a load in an action", { "act", "act_co" })
      T.assert_eq((server.action("declared_act")), "ok")
      check("a lazy action's first use", { "declared" })

      local session = call({ "new", "--shell", "none", "--", "/bin/cat" })
      local key = '{"key":"digit_9","mods":"ctrl+super","consumed_mods":"","text":"",'
        .. '"unshifted_codepoint":57,"composing":false,"action":"press"}'
      call({ "api", "call", "client.key", ('{"session_id":%q,"key":%s}'):format(session, key) })
      check("a load in a key press", { "key", "key_co" })

      if (Fs.read_file(ran) or ""):find("has_timers", 1, true) then
        check("a load in a timer", { "timer", "timer_co" })
      end

      -- Rex sends a config file no events. A script hears them once its chunk has returned.
      local script = Util.join(base, "event.lua")
      write(
        script,
        ([[
          dofile(%q)
          rex.on("session_created", function() Both("event") rex.stop(0) end)
          rex.after(0.1, function() assert(rex.call("session.create", {})) end)
        ]]):format(config)
      )
      call({ "do", script, "--all", "--for", "10s" })
      check("a load in a script's event handler", { "event", "event_co" })

      T.assert_eq((server.action("setup_act")), "ok")
      check("setup() in a coroutine of an action", { "setup" })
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
      T.assert_true(has_action(server, "lz_act"), "the action is registered")
      T.assert_eq(binding_for(server, "lz_act").args.value, "one")
      changed("a declared key whose arguments changed", function()
        write(values, "two")
      end)
      T.assert_eq(binding_for(server, "lz_act").args.value, "two")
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
        local actions = {}
        for _, binding in ipairs(bindings_of(server)) do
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
      local hash = config_of(server).hash
      T.assert_eq(binding_for(server, "lz_act").args.value, "one")
      T.assert_eq(reload(server).hash, hash, "the other load did the same: the hash stays")

      write(values, "two")
      local now = reload(server).hash
      T.assert_eq(binding_for(server, "lz_act").args.value, "two")
      T.assert_true(now ~= hash, "the hash changed, though the other load gave the record of the load before")
      hash = now
      T.assert_eq(reload(server).hash, hash, "and it stays while nothing changes")

      -- A run tidies the directory between this load's write and Rex's read: the load puts
      -- its record back.
      write(tidy, "")
      write(values, "three")
      now = reload(server).hash
      T.assert_true(not Fs.fast_file_exists(tidy), "the directory was tidied during the load")
      T.assert_eq(binding_for(server, "lz_act").args.value, "three")
      T.assert_true(now ~= hash, "the hash changed, though this load's record was removed once before Rex read it")
      T.assert_eq(reload(server).hash, now, "and it stays while nothing changes")
    end)
  end)
end

T.finish()
