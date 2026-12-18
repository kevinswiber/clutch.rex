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
local Git = require("clutch.manage.git")
local Loader = require("clutch.core.loader")
local Oplock = require("clutch.manage.oplock")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local T = require("helpers.revision").new("rev_modules")
local eq, check = T.assert_eq, T.assert_true

T.test("loading more modules does not repeat Git work for a plugin or its dependencies", function()
  local opts = T.options(T.tmp, { security = { require_revision_approval = true } })
  -- Creating fixtures counts towards Rex's config deadline. Import all
  -- modules in one commit per plugin before cloning the two checkouts.
  local commits = {}
  local function checkout(name, files)
    local dir = Util.join(T.tmp, name .. ".git")
    commits[name] = TestGit.import(dir, { { message = "initial", files = files } })[1]
    local url = "file://" .. dir
    TestGit.run(T.tmp, { "clone", "-q", url, Util.join(opts.root, name) })
    return url
  end
  local modules = {
    ["lua/many/init.lua"] = "return { setup = function() _G.__many = true end }",
    ["lua/many/last.lua"] = "return true",
  }
  for i = 1, 4 do
    modules["lua/many/part" .. i .. ".lua"] = "return " .. i
  end
  local main_url = checkout("many", modules)
  local other_url =
    checkout("other", { ["lua/other/init.lua"] = "return { setup = function() _G.__other = true end }" })
  local spec = {
    { name = "many", url = main_url, opts = {}, dependencies = { "other" } },
    { name = "other", url = other_url, opts = {} },
  }
  -- Prepare the grants before the one config load we measure.
  Config.setup(opts)
  Oplock.with_lock(function()
    for _, p in ipairs(spec) do
      local commit = commits[p.name]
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
  T.load(spec, opts, { "many", "other" })
  check(Loader.in_config_load())
  eq(rawget(_G, "__many"), true)
  eq(rawget(_G, "__other"), true)
  local initial = calls
  for i = 1, 4 do
    eq(require("many.part" .. i), i)
  end
  Git.exec = exec
  eq(calls, initial, "additional module reads started Git")
  eq(origins, 2, "one origin check per plugin")
  TestGit.run(Config.plugins.other.dir, { "remote", "set-url", "origin", main_url })
  local ok = coroutine.resume(coroutine.create(function()
    require("many.last")
  end))
  check(not ok, "a dependency origin changed after setup")
  check(Config.plugins.other._.held_back:find("origin"))
end)

T.finish()
