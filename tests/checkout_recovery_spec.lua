-- Ordinary checkout failures and preservation of the user's index.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Oplock = require("clutch.manage.oplock")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("checkout_recovery")
local F = require("helpers.force").new(T)

T.test("a late filter failure holds back even a startup file ignored at HEAD", function()
  local name = "ignored"
  local repo, dir =
    F.installed(name, { [".gitignore"] = "plugin/*.lua\n", [".gitattributes"] = "zz.bin filter=late\n" })
  local before = Git.head_commit(dir)
  local startup = "plugin/early.lua"
  Fs.write_file(Util.join(repo.work, startup), "_G.early_checkout_module = true\n")
  Fs.write_file(Util.join(repo.work, "zz.bin"), "asset\n")
  TestGit.run(repo.work, { "add", "-f", startup, "zz.bin" })
  TestGit.run(repo.work, { "commit", "-qm", "add startup and filtered asset" })
  TestGit.run(dir, { "config", "filter.late.clean", "cat" })
  TestGit.run(dir, { "config", "filter.late.smudge", "false" })
  TestGit.run(dir, { "config", "filter.late.required", "true" })
  local result = clutch.update()
  T.assert_eq(#result.failed, 1)
  T.assert_eq(Git.head_commit(dir), before)
  T.assert_true(Fs.present(Util.join(dir, startup)), "Git wrote the startup file")
  T.assert_eq(TestGit.run(dir, { "status", "--porcelain", "--untracked-files=all" }), "")
  _G.early_checkout_module = nil
  T.load({ { url = repo.url, name = name, opts = {} } }, T.options(Util.join(T.tmp, name)), { name })
  T.assert_eq(Git.incomplete_reason(Config.plugins[name]), Git.CHECKOUT_INCOMPLETE)
  T.assert_eq(_G.early_checkout_module, nil, "the interrupted startup file never ran")
  local restored = clutch.restore()
  T.assert_eq(#restored.failed, 1)
  T.assert_true(restored.failed[1].error:find(startup, 1, true), restored.failed[1].error)
  T.assert_eq(Git.incomplete_reason(Config.plugins[name]), Git.CHECKOUT_INCOMPLETE)
  assert(os.rename(Util.join(dir, startup), Util.join(T.tmp, "saved-early.lua")))
  T.assert_eq(#clutch.restore().failed, 0)
  T.assert_eq(Git.incomplete_reason(Config.plugins[name]), nil)
end)

T.test("the target must be recorded before checkout can write files", function()
  local repo, _, file = F.installed("record")
  local before = Fs.read_file(file)
  repo.commit("lua/record/init.lua", "return {}\n")
  local result
  F.patched(Fs, "write_in_dir", function(write)
    return function(path, content)
      if content:find("checkout stopped partway", 1, true) then
        return false, "injected marker write failure"
      end
      return write(path, content)
    end
  end, function()
    result = clutch.update()
  end)
  T.assert_eq(#result.failed, 1)
  T.assert_true(result.failed[1].error:find("injected marker", 1, true))
  T.assert_eq(Fs.read_file(file), before)
  T.assert_eq(Git.incomplete_reason(Config.plugins.record), nil)
end)

T.test("unwinding a failed checkout cannot put back a successor's cleared mark", function()
  local repo, dir = F.installed("stale")
  local target = repo.commit("asset", "new\n")
  local mark = Util.join(dir, ".git", Git.SUBMODULE_MARK)
  Fs.write_file(Util.join(dir, ".git/refs/heads/main.lock"), "")
  local lost = false
  F.patched(Git, "exec", function(exec)
    return function(args, opts)
      local res, err = exec(args, opts)
      if args[1] == "checkout" and opts.cwd == dir then
        T.assert_true(not res.ok)
        T.assert_true(assert(Fs.read_file(mark)):find(target, 1, true), "target already recorded")
        -- The next owner finishes and removes the marker before the first one returns.
        assert(os.remove(mark))
        lost = true
      end
      return res, err
    end
  end, function()
    F.patched(Oplock, "ensure", function(ensure)
      return function()
        if lost then
          error(Oplock.LOST, 0)
        end
        return ensure()
      end
    end, function()
      pcall(clutch.update)
    end)
  end)
  T.assert_true(lost)
  T.assert_true(not Fs.present(mark), "the successor's checkout stays usable")
end)

T.test("a staged gitlink survives an ordinary update, including a marked retry", function()
  local repo = T.make_repo("links", "links")
  local first = repo.head()
  local second = repo.commit("readme", "second\n")
  TestGit.run(repo.work, { "update-index", "--add", "--cacheinfo", "160000," .. first .. ",part" })
  TestGit.run(repo.work, { "commit", "-qm", "record submodule" })
  T.load({ { url = repo.url, name = "links", opts = {}, submodules = false } }, T.options(T.tmp), { "links" })
  T.assert_eq(#clutch.install().failed, 0)
  local dir = Config.plugins.links.dir
  local head = Git.head_commit(dir)
  TestGit.run(dir, { "update-index", "--cacheinfo", "160000," .. second .. ",part" })
  local staged = TestGit.run(dir, { "ls-files", "--stage", "part" })
  TestGit.run(repo.work, { "commit", "-qm", "advance without changing the tree", "--allow-empty" })
  for _, marked in ipairs({ false, true }) do
    if marked then
      Fs.write_file(Util.join(dir, ".git", Git.SUBMODULE_MARK), "checkout stopped partway\n" .. repo.head() .. "\n")
    end
    local result = clutch.update()
    T.assert_eq(#result.failed, 1)
    T.assert_true(result.failed[1].error:find("uncommitted", 1, true), result.failed[1].error)
    T.assert_eq(Git.head_commit(dir), head)
    T.assert_eq(TestGit.run(dir, { "ls-files", "--stage", "part" }), staged)
  end
end)

T.test("legacy checkout markers allow build products and protect ignored Lua files", function()
  local _, dir = F.installed("legacy", { [".gitignore"] = "build/\nplugin/*.lua\n" })
  Fs.write_file(Util.join(dir, ".git", Git.SUBMODULE_MARK), "checkout stopped partway\n")
  Fs.write_file(Util.join(dir, "build", "module.o"), "object")
  local startup = Util.join(dir, "plugin", "entry.lua")
  Fs.write_file(startup, "return 1\n")
  local result = clutch.update()
  T.assert_eq(#result.failed, 1)
  T.assert_true(result.failed[1].error:find("plugin/entry.lua", 1, true), result.failed[1].error)
  assert(os.rename(startup, Util.join(T.tmp, "saved-entry.lua")))
  T.assert_eq(#clutch.update().failed, 0)
  T.assert_eq(Git.incomplete_reason(Config.plugins.legacy), nil)
  T.assert_eq(Fs.read_file(Util.join(dir, "build", "module.o")), "object")
end)

T.test("fresh install and ordinary update accept a successful checkout with a dirty diff", function()
  local repo, dir = F.installed("eol")
  repo.commit(".gitattributes", "asset text eol=lf\n")
  -- Store a historical CRLF blob directly in a tree whose attributes now require LF.
  Fs.write_file(Util.join(repo.work, "asset"), "text\r\n")
  local blob = TestGit.run(repo.work, { "hash-object", "-w", "--no-filters", "asset" })
  TestGit.run(repo.work, { "update-index", "--add", "--cacheinfo", "100644," .. blob .. ",asset" })
  TestGit.run(repo.work, { "commit", "-qm", "add the historical blob" })
  local target = repo.head()
  local count = 0
  F.patched(Git, "exec", function(exec)
    return function(args, opts)
      local res, err = exec(args, opts)
      if args[1] == "checkout" and res and res.ok then
        -- Expire Git's stat cache so comparison really invokes the clean conversion.
        local path = Util.join(opts.cwd, "asset")
        assert(require("clutch.core.process").exec({
          assert(require("helpers.host").tool("touch")),
          "-t",
          "200101010000",
          path,
        }).ok)
        T.assert_eq(TestGit.run(opts.cwd, { "diff", "--name-only" }), "asset")
        count = count + 1
      end
      return res, err
    end
  end, function()
    local updated = clutch.update()
    T.assert_eq(#updated.failed, 0, Util.inspect(updated.failed))
    T.assert_eq(Git.head_commit(dir), target)
    local spec = { { name = "fresh", url = repo.url, opts = {}, commit = target } }
    T.load(spec, T.options(Util.join(T.tmp, "fresh")), { "fresh" })
    local installed = clutch.install()
    T.assert_eq(#installed.failed, 0, Util.inspect(installed.failed))
    T.assert_eq(Git.incomplete_reason(Config.plugins.fresh), nil)
  end)
  T.assert_eq(count, 2)
end)

T.finish()
