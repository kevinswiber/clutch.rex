-- A rejected lockfile entry on a plugin that an update would skip anyway, and Sync's build step.
-- Update and Sync report the rejected entry before skipping a pinned plugin (or a clutch.rex with
-- local changes), since naming a pinned plugin can't repair it; Sync's build step leaves the
-- checkout of a plugin its update refused alone. See tests/lock_keep_spec.lua for the rest.
--
--   tests/run.sh rex tests/lock_keep_pin_spec.lua
--   luajit tests/lock_keep_pin_spec.lua
--   lua5.4 tests/lock_keep_pin_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("lock_keep_pin")
local Fixture = require("helpers.me_fixture")

io.stderr:write("Running clutch.rex rejected lockfile entry (pins, Sync builds) tests in " .. _VERSION .. "...\n")

local original_me = Config.me

local function error_of(res, name)
  for _, item in ipairs(res.failed or {}) do
    if item.name == name then
      return item.error
    end
  end
end

local function contains(list, value)
  for _, v in ipairs(list or {}) do
    if v == value then
      return true
    end
  end
  return false
end

local function entry_text(opts, name)
  local members = {}
  Util.json_decode(Fs.read_file(opts.lockfile) or "", { members = members, null = {} })
  return members[name]
end

--- Replace `name`'s entry in the lockfile with `json`, keeping the others.
local function set_entry(opts, name, json)
  local members = {}
  Util.json_decode(Fs.read_file(opts.lockfile) or "{}", { members = members, null = {} })
  members[name] = json
  local names = Util.tbl_keys(members)
  table.sort(names)
  local parts = {}
  for _, n in ipairs(names) do
    parts[#parts + 1] = "  " .. Util.json_encode(n) .. ": " .. members[n]
  end
  Fs.mkdir_p(Util.dirname(opts.lockfile))
  Fs.write_file(opts.lockfile, "{\n" .. table.concat(parts, ",\n") .. "\n}\n")
end

--- The failure reported for a pinned plugin whose rejected entry the operation leaves alone.
local function assert_refused_pinned(res, name, label)
  local err = error_of(res, name)
  T.assert_true(err and err:find("lockfile entry", 1, true), label .. ": " .. Util.inspect(res))
  T.assert_true(err:find("pinned", 1, true) and err:find("edit or remove", 1, true), label .. ": " .. err)
  T.assert_true(not contains(res.pinned, name), label .. ": also reported as pinned")
end

T.test("a pinned plugin's rejected entry is reported, even when an update names it (review 6)", function()
  local good = T.make_repo("pg", "pg")
  local bad = T.make_repo("pi", "pi")
  local opts = T.options(Util.join(T.tmp, "pin"))
  local spec = {
    { url = good.url, name = "pg", opts = {} },
    { url = bad.url, name = "pi", opts = {}, pin = true },
  }
  T.load(spec, opts, { "pg", "pi" })
  T.assert_eq(#clutch.install().failed, 0)
  local head = Git.head_commit(Config.plugins.pi.dir)
  local json = "null"
  set_entry(opts, "pi", json)
  local ops = {
    { "update everything", clutch.update },
    {
      "sync",
      function()
        return clutch.sync().update
      end,
    },
    {
      "update naming it",
      function()
        return clutch.update({ plugins = { "pi" } })
      end,
    },
    {
      "sync naming it",
      function()
        return clutch.sync({ plugins = { "pi" } }).update
      end,
    },
  }
  for i, op in ipairs(ops) do
    local label, fn = op[1], op[2]
    bad.commit("lua/pi/n" .. i .. ".lua", "return 1\n")
    good.commit("lua/pg/n" .. i .. ".lua", "return 1\n")
    T.load(spec, opts, { "pg", "pi" })
    require("clutch.manage.lock").reset()
    local ok, res = pcall(fn)
    T.assert_true(ok, label .. " raised: " .. tostring(res))
    assert_refused_pinned(res, "pi", label)
    T.assert_eq(entry_text(opts, "pi"), json, label .. " rewrote the entry")
    T.assert_eq(Git.head_commit(Config.plugins.pi.dir), head, label .. " moved the pinned checkout")
  end
  -- With a valid entry, a pinned plugin is just pinned.
  set_entry(opts, "pi", ('{ "branch": "main", "commit": "%s" }'):format(head))
  T.load(spec, opts, { "pg", "pi" })
  require("clutch.manage.lock").reset()
  local res = clutch.update()
  T.assert_eq(#res.failed, 0, Util.inspect(res))
  T.assert_true(contains(res.pinned, "pi"), Util.inspect(res))
end)

T.test("Sync doesn't build a plugin its update refused for a rejected entry (review 6)", function()
  local good = T.make_repo("bg", "bg")
  local bad = T.make_repo("bi", "bi")
  local opts = T.options(Util.join(T.tmp, "build"))
  local function spec_with(build)
    return {
      { url = good.url, name = "bg", opts = {}, build = build },
      { url = bad.url, name = "bi", opts = {}, build = build },
    }
  end
  T.load(spec_with("true"), opts, { "bg", "bi" })
  T.assert_eq(#clutch.install().failed, 0)
  local head = Git.head_commit(Config.plugins.bi.dir)
  local json = "null"
  set_entry(opts, "bi", json)
  -- A changed build spec leaves both plugins needing a build; the new one writes into the checkout.
  local spec = spec_with("echo built > built-by-sync")
  T.load(spec, opts, { "bg", "bi" })
  require("clutch.manage.lock").reset()
  local res = clutch.sync()
  T.assert_true(error_of(res.update, "bi"), "the update refuses it: " .. Util.inspect(res.update))
  T.assert_true(contains(res.build.skipped, "bi"), "the build skips it: " .. Util.inspect(res.build))
  T.assert_eq(error_of(res.build, "bi"), nil, "and doesn't report it again")
  T.assert_true(not Fs.fast_file_exists(Util.join(Config.plugins.bi.dir, "built-by-sync")), "built in its checkout")
  T.assert_eq(entry_text(opts, "bi"), json, "rewrote the entry")
  T.assert_eq(Git.head_commit(Config.plugins.bi.dir), head, "moved the checkout")
  -- The other plugin still builds.
  T.assert_true(contains(res.build.built, "bg"), Util.inspect(res.build))
  T.assert_true(Fs.fast_file_exists(Util.join(Config.plugins.bg.dir, "built-by-sync")), "bg wasn't built")
end)

T.test("clutch.rex's rejected entry is reported before the pinned and local-changes skips (review 6)", function()
  local fx = Fixture.new(Util.join(T.tmp, "mepin"))
  local up = fx.upstream("clutch.rex")
  local opts = fx.options(Util.join(T.tmp, "mepin"))
  local me_dir = fx.clone(up.url, Util.join(opts.root, "clutch.rex"))
  Config.me = me_dir
  local ok, err = pcall(function()
    local json = '{ "branch": "main", "commit": null }'
    local first = fx.head(me_dir)
    up.commit("return 2\n", "second")
    set_entry(opts, "clutch.rex", json)
    local function run(spec, fn)
      clutch.setup(spec, opts)
      require("clutch.manage.lock").reset()
      local rok, res = pcall(fn)
      T.assert_true(rok, "raised: " .. tostring(res))
      T.assert_eq(entry_text(opts, "clutch.rex"), json, "rewrote clutch.rex's entry")
      T.assert_eq(fx.head(me_dir), first, "moved clutch.rex")
      return res
    end
    local pinned = { { up.url, pin = true } }
    assert_refused_pinned(run(pinned, clutch.update), "clutch.rex", "update everything, pinned")
    assert_refused_pinned(
      run(pinned, function()
        return clutch.update({ plugins = { "clutch.rex" } })
      end),
      "clutch.rex",
      "self-update, pinned"
    )
    -- Local changes: an update of everything reports the entry; one that names clutch.rex skips
    -- it for the local changes, which must go before it can update (and repair the entry).
    Fs.write_file(Util.join(me_dir, "lua", "marker.lua"), "return 'edited'\n")
    local res = run({ { up.url } }, clutch.update)
    local e = error_of(res, "clutch.rex")
    T.assert_true(e and e:find("lockfile entry", 1, true) and e:find("self-update", 1, true), Util.inspect(res))
    res = run({ { up.url } }, function()
      return clutch.update({ plugins = { "clutch.rex" } })
    end)
    T.assert_true(res.self_skipped and res.self_skipped:find("local changes", 1, true), Util.inspect(res))
  end)
  Config.me = original_me
  T.assert_true(ok, tostring(err))
end)

T.finish()
