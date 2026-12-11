-- A lockfile entry is used only when it is an object with a full commit SHA. An entry that isn't
-- fails its plugin, before anything is cloned, in install, restore, and clutch.rex's own restore,
-- instead of installing the remote tip, being skipped, or raising halfway through. Restore fails an
-- installed plugin with such an entry without moving its checkout, and the lockfile's readers cope
-- with it.
--
--   tests/run.sh rex tests/lock_entry_spec.lua
--   luajit tests/lock_entry_spec.lua
--   lua5.4 tests/lock_entry_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("lock_entry")
local Fixture = require("helpers.me_fixture")

io.stderr:write("Running clutch.rex lockfile entry tests in " .. _VERSION .. "...\n")

local original_me = Config.me

--- Names of staging directories left in the plugin root.
local function staging_left(opts)
  local left = {}
  for _, e in ipairs(Fs.list_dir(opts.root)) do
    if e.name:sub(1, 9) == ".staging-" then
      left[#left + 1] = e.name
    end
  end
  return left
end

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

T.test("install and restore fail a plugin whose lockfile entry is unusable, before cloning", function()
  local repo = T.make_repo("le", "le")
  local opts = T.options(Util.join(T.tmp, "le"))
  local spec = { { url = repo.url, name = "le", opts = {} } }
  local cases = {
    { label = "branch but no commit", json = '{ "branch": "main" }' },
    { label = "short commit", json = ('{ "branch": "main", "commit": "%s" }'):format(repo.head():sub(1, 7)) },
    { label = "a number", json = "42" },
    { label = "a string", json = '"main"' },
    { label = "null", json = "null" },
    { label = "null commit", json = '{ "branch": "main", "commit": null }' },
    { label = "null branch", json = ('{ "branch": null, "commit": "%s" }'):format(repo.head()) },
    { label = "null url", json = ('{ "branch": "main", "commit": "%s", "url": null }'):format(repo.head()) },
    { label = "boolean branch", json = ('{ "branch": false, "commit": "%s" }'):format(repo.head()) },
  }
  for _, case in ipairs(cases) do
    for _, op in ipairs({ "install", "restore" }) do
      Fs.mkdir_p(Util.dirname(opts.lockfile))
      Fs.write_file(opts.lockfile, '{ "le": ' .. case.json .. " }\n")
      T.load(spec, opts, { "le" })
      local ok, res = pcall(clutch[op])
      T.assert_true(ok, op .. " with " .. case.label .. " raised: " .. tostring(res))
      local err = error_of(res, "le")
      T.assert_true(err and err:find("lockfile", 1, true), op .. " with " .. case.label .. ": " .. Util.inspect(res))
      T.assert_true(not Fs.exists(Config.plugins.le.dir), op .. " with " .. case.label .. " installed something")
      T.assert_eq(#staging_left(opts), 0, op .. " with " .. case.label .. " left staging")
    end
  end
end)

T.test("a rejected lockfile entry is written back unchanged and keeps failing", function()
  local good = T.make_repo("lg", "lg")
  local bad = T.make_repo("lb", "lb")
  local opts = T.options(Util.join(T.tmp, "lkeep"))
  local spec = { { url = good.url, name = "lg", opts = {} }, { url = bad.url, name = "lb", opts = {} } }
  local cases = {
    ('{ "branch": false, "commit": "%s" }'):format(bad.head()),
    ('{ "branch": null, "commit": "%s" }'):format(bad.head()),
    "null",
    "[]",
    ('{ "branch": [], "commit": "%s", "n": 12345678901234567890123, "o": {} }'):format(bad.head()),
    ('{\n    "branch": null, "commit": "%s",\n    "url": "file://caf\\u00e9\\ud83d\\ude00"\n  }'):format(bad.head()),
  }
  for _, json in ipairs(cases) do
    Fs.rm_rf(opts.root)
    Fs.mkdir_p(Util.dirname(opts.lockfile))
    Fs.write_file(opts.lockfile, '{ "lb": ' .. json .. " }\n")
    for run = 1, 2 do
      -- Each run starts from a fresh config load, as a separate `rex do` would.
      T.load(spec, opts, { "lg", "lb" })
      require("clutch.manage.lock").reset()
      local res = clutch.install()
      T.assert_true(error_of(res, "lb"), json .. " run " .. run .. ": " .. Util.inspect(res))
      T.assert_true(not Fs.exists(Config.plugins.lb.dir), json .. " run " .. run .. " installed it")
      T.assert_true(error_of(res, "lg") == nil, Util.inspect(res))
      -- The good plugin's pin was written, and the bad entry is as it was.
      local text = assert(Fs.read_file(opts.lockfile))
      T.assert_true(text:find('"lg"', 1, true), text)
      T.assert_eq(entry_text(opts, "lb"), json, "rewritten: " .. text)
    end
  end
end)

T.test("clutch.rex's own restore fails on an unusable lockfile entry", function()
  local fx = Fixture.new(T.tmp)
  local up = fx.upstream("clutch.rex")
  local opts = fx.options(Util.join(T.tmp, "me"))
  local me_dir = fx.clone(up.url, Util.join(opts.root, "clutch.rex"))
  local second = up.commit("return 2\n", "second")
  Config.me = me_dir
  local ok, err = pcall(function()
    clutch.setup({ { up.url } }, opts)
    T.assert_eq(#clutch.update().failed, 0)
    T.assert_eq(fx.head(me_dir), second)
    for _, json in ipairs({ ('{ "branch": "main", "commit": "%s" }'):format(up.first:sub(1, 12)), "42" }) do
      Fs.write_file(opts.lockfile, '{ "clutch.rex": ' .. json .. " }\n")
      local rok, res = pcall(clutch.restore)
      T.assert_true(rok, json .. " raised: " .. tostring(res))
      local msg = error_of(res, "clutch.rex")
      T.assert_true(msg and msg:find("lockfile", 1, true), json .. ": " .. Util.inspect(res))
      T.assert_eq(fx.head(me_dir), second, json .. " moved clutch.rex")
    end
  end)
  Config.me = original_me
  T.assert_true(ok, tostring(err))
end)

T.test("restore fails an installed plugin whose lockfile entry is unusable", function()
  local repo = T.make_repo("li", "li")
  local opts = T.options(Util.join(T.tmp, "li"))
  local spec = { { url = repo.url, name = "li", opts = {} } }
  T.load(spec, opts, { "li" })
  T.assert_eq(#clutch.install().failed, 0)
  local dir = Config.plugins.li.dir
  local first = assert(Git.head_commit(dir))
  repo.commit("lua/li/extra.lua", "return 1\n")
  T.assert_eq(#clutch.update().failed, 0)
  local second = Git.head_commit(dir)
  T.assert_true(first ~= second)

  for _, json in ipairs({ '{ "branch": "main" }', ('{ "commit": "%s" }'):format(first:sub(1, 10)), "true" }) do
    Fs.write_file(opts.lockfile, '{ "li": ' .. json .. " }\n")
    local ok, res = pcall(clutch.restore)
    T.assert_true(ok, json .. " raised: " .. tostring(res))
    local err = error_of(res, "li")
    T.assert_true(err and err:find("lockfile", 1, true), json .. ": " .. Util.inspect(res))
    T.assert_eq(Git.head_commit(dir), second, json .. " moved the checkout")
    -- Readers of the lockfile cope with it too.
    for _, fn in ipairs({ "status", "verify", "health" }) do
      local rok, rerr = pcall(clutch[fn])
      T.assert_true(rok, fn .. " with " .. json .. " raised: " .. tostring(rerr))
    end
  end
end)

T.finish()
