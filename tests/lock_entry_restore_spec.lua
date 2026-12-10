-- Restore fails an installed plugin whose lockfile entry isn't an object with a full commit SHA,
-- without moving its checkout, and the lockfile's readers cope with such an entry. Split from
-- tests/lock_entry_spec.lua to keep each file well under Rex's config-load limit.
--
--   tests/run.sh rex tests/lock_entry_restore_spec.lua
--   luajit tests/lock_entry_restore_spec.lua
--   lua5.4 tests/lock_entry_restore_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("lock_entry_restore")

io.stderr:write("Running clutch.rex lockfile entry tests in " .. _VERSION .. "...\n")

local function error_of(res, name)
  for _, item in ipairs(res.failed or {}) do
    if item.name == name then
      return item.error
    end
  end
end

T.test("restore fails an installed plugin whose lockfile entry is unusable", function()
  local repo = T.make_repo("li", "li")
  local opts = T.options(Util.join(T.tmp, "li"))
  local spec = { { url = repo.url, name = "li", opts = {} } }
  T.load(spec, opts, { "li" })
  T.assert_eq(#clutch.install().failed, 0)
  local dir = Config.plugins.li.dir
  local first = Git.head_commit(dir)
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
