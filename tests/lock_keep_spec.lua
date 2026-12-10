-- A lockfile entry that `Lock.check_entry` rejects stays as written while its plugin, or
-- clutch.rex itself, is installed: clean, install, and an update of other plugins write it back
-- unchanged instead of pinning whatever is checked out. An update of that plugin repairs it.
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

T.test("a rejected entry of an installed plugin survives unrelated operations until it is updated", function()
  local good = T.make_repo("rg", "rg")
  local bad = T.make_repo("ri", "ri")
  local opts = T.options(Util.join(T.tmp, "ri"))
  local spec = { { url = good.url, name = "rg", opts = {} }, { url = bad.url, name = "ri", opts = {} } }
  T.load(spec, opts, { "rg", "ri" })
  T.assert_eq(#clutch.install().failed, 0)
  local head = Git.head_commit(Config.plugins.ri.dir)
  local cases = {
    "null",
    '{ "branch": "main" }',
    "[]",
    ('{ "branch": [], "commit": "%s", "n": 12345678901234567890123, "o": {} }'):format(head:sub(1, 7)),
    ('{\n    "branch": null,\n    "commit": "%s", "url": "file://caf\\u00e9"\n  }'):format(head),
  }
  for _, json in ipairs(cases) do
    Fs.write_file(opts.lockfile, '{ "rg": null, "ri": ' .. json .. " }\n")
    -- Each operation starts from a fresh config load, as a separate `rex do` would.
    local ops = {
      clean = function()
        return clutch.clean()
      end,
      install = function()
        return clutch.install()
      end,
      ["update of another plugin"] = function()
        return clutch.update({ plugins = { "rg" } })
      end,
    }
    for label, op in pairs(ops) do
      T.load(spec, opts, { "rg", "ri" })
      require("clutch.manage.lock").reset()
      local ok, res = pcall(op)
      T.assert_true(ok, label .. " raised: " .. tostring(res))
      T.assert_eq(entry_text(opts, "ri"), json, label .. " rewrote the entry")
    end
    -- rg was updated by name, so its rejected entry was repaired.
    local rg = Util.json_decode(entry_text(opts, "rg"))
    T.assert_eq(rg.commit, Git.head_commit(Config.plugins.rg.dir), "an update repairs its own plugin's entry")
    -- Restore still refuses it.
    local res = clutch.restore({ plugins = { "ri" } })
    T.assert_true(error_of(res, "ri"), json .. ": " .. Util.inspect(res))
    -- Updating the plugin itself writes a valid pin.
    T.load(spec, opts, { "rg", "ri" })
    require("clutch.manage.lock").reset()
    res = clutch.update({ plugins = { "ri" } })
    T.assert_eq(#res.failed, 0, Util.inspect(res))
    local fixed = Util.json_decode(entry_text(opts, "ri"))
    T.assert_eq(fixed.commit, Git.head_commit(Config.plugins.ri.dir), json .. ": not repaired")
    T.assert_true(require("clutch.manage.lock").check_entry("ri", fixed))
  end
end)

T.test("clutch.rex's own rejected entry survives unrelated operations", function()
  local fx = Fixture.new(Util.join(T.tmp, "mekeep"))
  local up = fx.upstream("clutch.rex")
  local opts = fx.options(Util.join(T.tmp, "mekeep"))
  local me_dir = fx.clone(up.url, Util.join(opts.root, "clutch.rex"))
  Config.me = me_dir
  local ok, err = pcall(function()
    local json = '{ "branch": "main", "commit": null }'
    Fs.mkdir_p(Util.dirname(opts.lockfile))
    Fs.write_file(opts.lockfile, '{ "clutch.rex": ' .. json .. " }\n")
    clutch.setup({ { up.url } }, opts)
    require("clutch.manage.lock").reset()
    clutch.clean()
    T.assert_eq(entry_text(opts, "clutch.rex"), json, "clean rewrote clutch.rex's entry")
    require("clutch.manage.lock").reset()
    local res = clutch.update()
    T.assert_eq(#res.failed, 0, Util.inspect(res))
    local fixed = Util.json_decode(entry_text(opts, "clutch.rex"))
    T.assert_eq(fixed.commit, fx.head(me_dir), "an update repairs it")
  end)
  Config.me = original_me
  T.assert_true(ok, tostring(err))
end)

T.finish()
