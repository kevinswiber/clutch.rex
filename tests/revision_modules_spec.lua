-- Read grants on every module but check the origin once in this config load.
-- clutch-test: config-load
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir
  .. "/lua/?.lua;"
  .. root_dir
  .. "/lua/?/init.lua;"
  .. root_dir
  .. "/tests/?.lua;"
  .. package.path

local Approval = require("clutch.manage.approval")
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Loader = require("clutch.core.loader")
local Oplock = require("clutch.manage.oplock")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local T = require("helpers.revision").new("rev_modules")
local eq, check = T.assert_eq, T.assert_true

T.test("loading more modules does not repeat Git work for a plugin or its dependencies", function()
  local opts = T.options(T.tmp, { security = { require_revision_approval = true } })
  local main = T.make_repo("many", "many")
  local dep = T.make_repo("other", "other")
  for i = 1, 4 do
    assert(Fs.write_file(Util.join(main.work, "lua/many/part" .. i .. ".lua"), "return " .. i))
  end
  local tip = main.commit("lua/many/last.lua", "return true")
  local spec = {
    { name = "many", url = main.url, opts = {}, dependencies = { "other" } },
    { name = "other", url = dep.url, opts = {} },
  }
  for _, plugin in ipairs(spec) do
    TestGit.run(T.tmp, { "clone", "-q", plugin.url, Util.join(opts.root, plugin.name) })
  end
  local function load()
    T.load(spec, opts, { "many", "other" })
  end
  load()
  Oplock.with_lock(function()
    for name, commit in pairs({ many = tip, other = dep.head() }) do
      local p = Config.plugins[name]
      local token = assert(Approval.review(p, "current", { current = commit, target = commit, host = "test" }))
      assert(Approval.approve(p, assert(Approval.pending(p, token)), commit, commit))
    end
    return true
  end, error)
  local exec, calls, origins = Git.exec, 0, 0
  Git.exec = function(args, options)
    if args[1] == "remote" and args[2] == "get-url" then
      origins = origins + 1
    end
    -- Reftable checkouts need Git to read HEAD each time.
    if args[1] ~= "rev-parse" and args[1] ~= "--git-dir=.git" then
      calls = calls + 1
    end
    return exec(args, options)
  end
  load()
  check(Loader.in_config_load())
  eq(rawget(_G, "__many"), true)
  local initial = calls
  for i = 1, 4 do
    eq(require("many.part" .. i), i)
  end
  Git.exec = exec
  eq(calls, initial, "additional module reads started Git")
  eq(origins, 2, "one origin check per plugin")
  TestGit.run(Config.plugins.other.dir, { "remote", "set-url", "origin", main.url })
  local ok = coroutine.resume(coroutine.create(function()
    require("many.last")
  end))
  check(not ok, "a dependency origin changed after setup")
  check(Config.plugins.other._.held_back:find("origin"))
end)

T.finish()
