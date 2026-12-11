-- Ordinary checkout failures and preservation of the user's index.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Script = require("clutch.script")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("checkout_refusal")
local F = require("helpers.force").new(T)

local function publish(repo, path, bytes)
  Fs.write_file(Util.join(repo.work, path), bytes)
  TestGit.run(repo.work, { "add", "-f", "--", path })
  TestGit.run(repo.work, { "commit", "-qm", "track the generated file" })
end

T.test("an ignored file in the way of an ordinary update leaves the old plugin usable", function()
  local name = "generated"
  local repo, dir = F.installed(name, { [".gitignore"] = "build/\n" })
  local before = assert(Git.head_commit(dir))
  local path = "build/out.lua"
  publish(repo, path, "return 'upstream'\n")
  Fs.write_file(Util.join(dir, path), "return 'mine'\n")
  for _, command in ipairs({ "update", "restore" }) do
    if command == "restore" then
      local lock = Config.options.lockfile
      Fs.write_file(lock, (assert(Fs.read_file(lock)):gsub(before, repo.head())))
    end
    local result = clutch[command]()
    T.assert_eq(#result.failed, 1)
    T.assert_true(result.failed[1].error:find(path, 1, true), result.failed[1].error)
    T.assert_eq(#(result.updated or result.restored), 0, Script.format(command, result))
    T.assert_eq(#result.changes, 0, "no write was attempted")
    T.assert_eq(Git.head_commit(dir), before)
    T.assert_eq(TestGit.run(dir, { "status", "--porcelain" }), "")
    T.assert_eq(Fs.read_file(Util.join(dir, path)), "return 'mine'\n")
    T.assert_eq(Git.incomplete_reason(Config.plugins[name]), nil)
  end
  _G.__generated = nil
  T.load({ { name = name, url = repo.url, opts = {} } }, T.options(Util.join(T.tmp, name)), { name })
  T.assert_eq(_G.__generated, true, "the old plugin still loads")
end)

T.test("a filter that stops checkout mid-write explains recovery for Update and Restore", function()
  local name = "mid"
  local repo, dir = F.installed(name, { [".gitattributes"] = "zz.bin filter=late\n" })
  local old = assert(Git.head_commit(dir))
  local tracked = "lua/mid/init.lua"
  repo.commit(tracked, "return { setup = function() end }\n")
  repo.commit("plugin/new.lua", "return true\n")
  local target = repo.commit("zz.bin", "asset\n")
  TestGit.run(dir, { "config", "filter.late.required", "true" })
  TestGit.run(dir, { "config", "filter.late.clean", "cat" })
  TestGit.run(dir, { "config", "filter.late.smudge", "false" })
  for _, command in ipairs({ "update", "restore" }) do
    if command == "restore" then
      TestGit.run(dir, { "reset", "--hard", old })
      assert(os.remove(Util.join(dir, "plugin/new.lua")))
      local lock = Config.options.lockfile
      Fs.write_file(lock, (assert(Fs.read_file(lock)):gsub(old, target)))
    end
    local result = clutch[command]()
    local summary = Script.format(command, result)
    T.assert_eq(#result.failed, 1, summary)
    T.assert_true(Fs.present(Util.join(dir, "plugin/new.lua")), "git wrote the new module")
    T.assert_eq(Fs.read_file(Util.join(dir, tracked)), "return { setup = function() end }\n")
    T.assert_true(summary:find("force=true", 1, true), summary)
    T.assert_eq(Git.incomplete_reason(Config.plugins[name]), Git.CHECKOUT_INCOMPLETE)
  end
  TestGit.run(dir, { "config", "filter.late.smudge", "cat" })
  local retry = clutch.restore()
  T.assert_eq(#retry.failed, 1)
  T.assert_true(retry.failed[1].error:find("uncommitted", 1, true))
  assert(os.rename(Util.join(dir, "plugin/new.lua"), Util.join(T.tmp, "saved-new.lua")))
  T.assert_eq(#clutch.restore({ force = true }).failed, 0)
end)

T.test("sparse checkout preserves an ignored file outside the selected directories", function()
  local name = "narrow"
  local repo, dir = F.installed(name, { [".gitignore"] = "build/\nlua/generated/\n" })
  TestGit.run(dir, { "sparse-checkout", "set", "--cone", "lua" })
  publish(repo, "build/out.lua", "return 'upstream'\n")
  Fs.write_file(Util.join(dir, "build", "out.lua"), "return 'mine'\n")
  local result = clutch.update()
  T.assert_eq(#result.failed, 0, Script.format("update", result))
  T.assert_eq(Git.head_commit(dir), repo.head())
  T.assert_eq(Git.incomplete_reason(Config.plugins[name]), nil)
  T.assert_eq(Fs.read_file(Util.join(dir, "build", "out.lua")), "return 'mine'\n")

  local help = assert(Git.exec({ "sparse-checkout", "-h" }, { cwd = dir }))
  if (help.stdout .. help.stderr):find("check-rules", 1, true) then
    -- Start clean: in the first checkout the preserved out-of-cone file now
    -- differs from a tracked blob, which would trip the ordinary dirty check.
    name = "inside"
    repo, dir = F.installed(name, { [".gitignore"] = "lua/generated/\n" })
    TestGit.run(dir, { "sparse-checkout", "set", "--cone", "lua" })
    local inside = "lua/generated/out.lua"
    publish(repo, inside, "return 'upstream'\n")
    Fs.write_file(Util.join(dir, inside), "return 'mine'\n")
    result = clutch.update()
    T.assert_eq(#result.failed, 1)
    T.assert_true(result.failed[1].error:find(inside, 1, true), result.failed[1].error)
    T.assert_eq(#result.changes, 0)
    T.assert_eq(Git.incomplete_reason(Config.plugins[name]), nil)
    T.assert_eq(Fs.read_file(Util.join(dir, inside)), "return 'mine'\n")
  end
end)

T.finish()
