-- Ref names can denote the same loose path even when lowercasing them gives different bytes.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Git = require("clutch.manage.git")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("ordinary_reftable")
local F = require("helpers.force").new(T)
local eq = T.assert_eq

local function fixture(name)
  local repo, dir = F.installed(name)
  return repo, dir, Config.plugins[name]
end

T.test("reftable retains distinct ASCII tags when core.ignorecase is true", function()
  local version = Git.version()
  if not version or version.major < 2 or (version.major == 2 and version.minor < 45) then
    io.stderr:write("  SKIP  a reftable clone requires Git 2.45 or newer\n")
    return
  end
  -- Git 2.45 can create a reftable clone but can't migrate one yet.
  local repo, dir, p
  F.patched(Git, "clone_argv", function(clone)
    return function(...)
      local argv = clone(...)
      for i, arg in ipairs(argv) do
        if arg == "clone" then
          table.insert(argv, i + 1, "--ref-format=reftable")
          break
        end
      end
      return argv
    end
  end, function()
    repo, dir, p = fixture("reftable_ascii")
  end)
  local first = repo.head()
  eq(TestGit.run(dir, { "rev-parse", "--show-ref-format" }), "reftable")
  TestGit.run(dir, { "config", "core.ignorecase", "true" })
  TestGit.run(dir, { "tag", "Foo" })
  local latest = repo.commit("build.sh", "echo changed\n")
  TestGit.run(repo.work, { "tag", "foo" })
  local result = clutch.update({ plugins = p.name })
  eq(#result.failed, 0, Util.inspect(result))
  eq(TestGit.run(dir, { "rev-parse", "refs/tags/Foo" }), first)
  eq(TestGit.run(dir, { "rev-parse", "refs/tags/foo" }), latest)
  eq(TestGit.run(dir, { "rev-parse", "HEAD" }), latest)
end)

T.finish()
