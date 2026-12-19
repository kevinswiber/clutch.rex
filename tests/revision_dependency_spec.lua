-- A plugin's module reads check its dependency's grant without Git during the config load, and
-- ask Git for the dependency's origin again once the load is over.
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

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Loader = require("clutch.core.loader")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local T = require("helpers.revision").new("rev_dependency")
local eq, check = T.assert_eq, T.assert_true

--- The modules of a plugin named `name`: its `setup` sets `_G.__<name>`.
local function modules(name)
  return {
    ["lua/" .. name .. "/init.lua"] = "return { setup = function() _G.__" .. name .. " = true end }",
    ["lua/" .. name .. "/more.lua"] = "return 1",
    ["lua/" .. name .. "/last.lua"] = "return true",
  }
end

--- `app` depends on `dep`, an approved checkout. `approved` makes `app` one too. Otherwise it is
--- a local directory, which needs no approval and no Git.
local function case(app, dep, approved)
  local base = Util.join(T.tmp, app)
  local opts = T.options(base, { security = { require_revision_approval = true } })
  local dep_url, dep_commit = T.checkout(opts, dep, modules(dep))
  local spec = {
    { name = app, opts = {}, dependencies = { dep } },
    { name = dep, url = dep_url, opts = {} },
  }
  local app_commit
  if approved then
    spec[1].url, app_commit = T.checkout(opts, app, modules(app))
  else
    spec[1].dir = Util.join(base, "local", app)
    Fs.mkdir_p(Util.join(spec[1].dir, "lua", app))
    for rel, text in pairs(modules(app)) do
      assert(Fs.write_file(Util.join(spec[1].dir, rel), text))
    end
  end
  -- Prepare the grants before the one config load we measure.
  Config.setup(opts)
  T.approve_at(spec[2], dep_commit)
  if approved then
    T.approve_at(spec[1], app_commit)
  end
  T.count_git(function(git)
    T.load(spec, opts, { app, dep })
    check(Loader.in_config_load())
    eq(rawget(_G, "__" .. app), true)
    eq(rawget(_G, "__" .. dep), true)
    local initial = git.calls
    eq(require(app .. ".more"), 1)
    eq(git.calls, initial, "another module read started Git")
    eq(git.origins, approved and 2 or 1, "one origin check per approved plugin")
  end)
  -- A coroutine is not the config load: there a read asks Git again.
  TestGit.run(Config.plugins[dep].dir, { "remote", "set-url", "origin", "file://" .. Util.join(base, "elsewhere.git") })
  local ok = coroutine.resume(coroutine.create(function()
    require(app .. ".last")
  end))
  check(not ok, "a dependency origin changed after setup")
  check(Config.plugins[dep]._.held_back:find("origin"))
end

T.test("a local plugin's module reads check its approved dependency once", function()
  case("app", "dep", false)
end)

-- Two checkouts take too much of Rex's 5 seconds on Windows, so this one runs outside Rex.
if type(rex) ~= "table" then
  T.test("an approved plugin's module reads check its approved dependency once", function()
    case("gitapp", "gitdep", true)
  end)
end

T.finish()
