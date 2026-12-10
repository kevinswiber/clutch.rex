-- A lockfile entry that `Lock.check_entry` rejects stays as written while its plugin, or
-- clutch.rex itself, is installed. Clean, Install, Build, an update of other plugins, an update
-- of everything, and a Sync of everything leave it byte for byte and don't move the checkout;
-- those updates and Syncs report the plugin as failed. Only an update or a Sync that names the
-- plugin repairs it.
--
--   tests/run.sh rex tests/lock_keep_spec.lua
--   luajit tests/lock_keep_spec.lua
--   lua5.4 tests/lock_keep_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("lock_keep")
local Fixture = require("helpers.me_fixture")

io.stderr:write("Running clutch.rex rejected lockfile entry tests in " .. _VERSION .. "...\n")

local original_me = Config.me

local function error_of(res, name)
  for _, item in ipairs(res.failed or {}) do
    if item.name == name then
      return item.error
    end
  end
end

--- The text of `name`'s entry in the lockfile, as written.
local function entry_text(opts, name)
  local members = {}
  Util.json_decode(Fs.read_file(opts.lockfile) or "", { members = members, null = {} })
  return members[name]
end

--- A lockfile holding only `name`'s entry, as `json`.
local function write_lock(opts, name, json)
  Fs.mkdir_p(Util.dirname(opts.lockfile))
  Fs.write_file(opts.lockfile, "{ " .. Util.json_encode(name) .. ": " .. json .. " }\n")
end

--- The failure an update reports for a plugin whose rejected entry it leaves alone.
local function assert_refused(res, name, label)
  local err = error_of(res, name)
  T.assert_true(err and err:find("lockfile entry", 1, true), label .. ": " .. Util.inspect(res))
  T.assert_true(err:find("by name", 1, true) and err:find("edit or remove", 1, true), label .. ": " .. err)
end

T.test("only an update or a sync that names a plugin repairs its rejected entry (review 5)", function()
  local good = T.make_repo("rg", "rg")
  local bad = T.make_repo("ri", "ri")
  local opts = T.options(Util.join(T.tmp, "ri"))
  local spec = { { url = good.url, name = "rg", opts = {} }, { url = bad.url, name = "ri", opts = {} } }
  T.load(spec, opts, { "rg", "ri" })
  T.assert_eq(#clutch.install().failed, 0)
  local function fresh()
    -- Each operation starts from a fresh config load, as a separate `rex do` would.
    T.load(spec, opts, { "rg", "ri" })
    require("clutch.manage.lock").reset()
  end
  -- Other shapes of rejected entry are covered by tests/lock_entry_spec.lua; two keep this quick.
  local cases = {
    "null",
    '{\n    "branch": [], "n": 12345678901234567890123,\n    "commit": "HEAD", "url": "file://caf\\u00e9"\n  }',
  }
  local ops = {
    { "clean", clutch.clean },
    { "install", clutch.install },
    { "build", clutch.build },
    {
      "update of another plugin",
      function()
        return clutch.update({ plugins = { "rg" } })
      end,
      "rg only",
    },
    { "update everything", clutch.update, true },
    {
      "sync",
      function()
        return clutch.sync().update
      end,
      true,
    },
    {
      "sync naming another plugin",
      function()
        return clutch.sync({ plugins = { "rg" } }).update
      end,
      "rg only",
    },
  }
  -- What repairs it: naming the plugin, in an update or in a Sync.
  local repairs = {
    function()
      return clutch.update({ plugins = { "ri" } })
    end,
    function()
      return clutch.sync({ plugins = { "ri" } }).update
    end,
  }
  local n = 0
  for i, case in ipairs(cases) do
    local head = Git.head_commit(Config.plugins.ri.dir)
    local json = case:gsub('"HEAD"', '"' .. head .. '"')
    write_lock(opts, "ri", json)
    for _, op in ipairs(ops) do
      local label, fn, updates = op[1], op[2], op[3]
      -- Both remotes move on, so an update has something to do.
      n = n + 1
      bad.commit("lua/ri/n" .. n .. ".lua", "return 1\n")
      local rg_target = good.commit("lua/rg/n" .. n .. ".lua", "return 1\n")
      fresh()
      local ok, res = pcall(fn)
      T.assert_true(ok, label .. " raised: " .. tostring(res))
      T.assert_eq(entry_text(opts, "ri"), json, label .. " rewrote the entry")
      T.assert_eq(Git.head_commit(Config.plugins.ri.dir), head, label .. " moved the checkout")
      if updates then
        if updates ~= "rg only" then
          assert_refused(res, "ri", label)
        end
        T.assert_eq(Git.head_commit(Config.plugins.rg.dir), rg_target, label .. ": the other plugin still updates")
        T.assert_eq(Util.json_decode(entry_text(opts, "rg")).commit, rg_target, label .. ": and gets its pin")
      end
    end
    -- Restore still refuses it.
    local res = clutch.restore({ plugins = { "ri" } })
    T.assert_true(error_of(res, "ri"), json .. ": " .. Util.inspect(res))
    -- An update or a Sync that names the plugin moves it and pins the commit it lands on.
    fresh()
    res = repairs[i]()
    T.assert_eq(#res.failed, 0, Util.inspect(res))
    T.assert_eq(Git.head_commit(Config.plugins.ri.dir), bad.head(), "naming it didn't move it")
    local fixed = Util.json_decode(entry_text(opts, "ri"))
    T.assert_eq(fixed.commit, bad.head(), json .. ": not repaired")
    T.assert_true(require("clutch.manage.lock").check_entry("ri", fixed))
  end
end)

T.test("clutch.rex's own rejected entry is repaired only by an update that names it (review 5)", function()
  local fx = Fixture.new(Util.join(T.tmp, "mekeep"))
  local up = fx.upstream("clutch.rex")
  local opts = fx.options(Util.join(T.tmp, "mekeep"))
  local me_dir = fx.clone(up.url, Util.join(opts.root, "clutch.rex"))
  Config.me = me_dir
  local ok, err = pcall(function()
    local json = '{ "branch": "main", "commit": null }'
    local first = fx.head(me_dir)
    local second = up.commit("return 2\n", "second")
    write_lock(opts, "clutch.rex", json)
    local ops = {
      { "clean", clutch.clean },
      { "update everything", clutch.update, true },
      {
        "sync",
        function()
          return clutch.sync().update
        end,
        true,
      },
    }
    for _, op in ipairs(ops) do
      local label, fn, updates = op[1], op[2], op[3]
      clutch.setup({ { up.url } }, opts)
      require("clutch.manage.lock").reset()
      local rok, res = pcall(fn)
      T.assert_true(rok, label .. " raised: " .. tostring(res))
      T.assert_eq(entry_text(opts, "clutch.rex"), json, label .. " rewrote clutch.rex's entry")
      T.assert_eq(fx.head(me_dir), first, label .. " moved clutch.rex")
      if updates then
        assert_refused(res, "clutch.rex", label)
        T.assert_true(error_of(res, "clutch.rex"):find("self-update", 1, true), error_of(res, "clutch.rex"))
      end
    end
    -- What `cmd=self-update` (and Update clutch.rex in the picker) runs: an update naming it.
    clutch.setup({ { up.url } }, opts)
    require("clutch.manage.lock").reset()
    local res = clutch.update({ plugins = { "clutch.rex" } })
    T.assert_eq(#res.failed, 0, Util.inspect(res))
    T.assert_eq(fx.head(me_dir), second, "the named update moved it")
    local fixed = Util.json_decode(entry_text(opts, "clutch.rex"))
    T.assert_eq(fixed.commit, second, "and repaired the entry")
  end)
  Config.me = original_me
  T.assert_true(ok, tostring(err))
end)

T.finish()
