-- Worker checkout and build records with each supported Git ref backend.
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
local Git = require("clutch.manage.git")
local Process = require("clutch.core.process")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("reftable")
local F = require("helpers.force").new(T)

T.test("worker fallback never adopts an enclosing repository", function()
  local repo = T.make_repo("parent", "parent")
  local opts = T.options(repo.work)
  local spec = {}
  for _, name in ipairs({ "plain", "invalid" }) do
    local dir = Util.join(opts.root, name)
    Fs.mkdir_p(name == "plain" and dir or Util.join(dir, ".git"))
    spec[#spec + 1] = { name = name, url = repo.url .. "/" .. name }
  end
  T.load(spec, opts, {})
  local Builds = require("clutch.manage.builds")
  Builds.reset()
  Builds.adopt()
  for _, item in ipairs(spec) do
    local plugin = Config.plugins[item.name]
    T.assert_true(plugin._.installed)
    T.assert_eq(Git.current_commit(plugin.dir), nil, item.name)
    T.assert_eq(T.records(opts)[item.name], nil, item.name)
  end
end)

for _, format in ipairs({ "files", "reftable" }) do
  local probe = Process.exec(
    TestGit.argv({ "init", "-q", "--ref-format=" .. format, Util.join(T.tmp, "probe-" .. format) }),
    { env = TestGit.env() }
  )
  if format == "files" or (probe and probe.ok) then
    -- Install starts clone through Runner. Ask that clone explicitly for each
    -- supported backend, independent of the upstream or the caller's default.
    local clone = Git.clone_argv
    local function verify_format(dir)
      if probe and probe.ok then
        T.assert_eq(TestGit.run(dir, { "rev-parse", "--show-ref-format" }), format)
      end
    end
    if probe and probe.ok then
      Git.clone_argv = function(plugin)
        local argv = clone(plugin)
        for i, value in ipairs(argv) do
          if value == "clone" then
            table.insert(argv, i + 1, "--ref-format=" .. format)
            break
          end
        end
        return argv
      end
    end
    T.test(format .. " private preparation preserves the original checkout and recovery saves both edits", function()
      local repo, dir, file = F.installed("force_" .. format)
      verify_format(dir)
      local old = TestGit.run(dir, { "rev-parse", "HEAD" })
      local branch = TestGit.run(dir, { "symbolic-ref", "HEAD" })
      local reflog = TestGit.run(dir, { "reflog", "show", "--format=%H %gs", "HEAD" })
      local target = repo.commit("incoming.txt", "incoming\n")
      Fs.write_file(file, "return 'staged'\n")
      TestGit.run(dir, { "add", "-A" })
      Fs.write_file(file, "return 'unstaged'\n")
      local index = Fs.read_file(Util.join(dir, ".git", "index"))
      local inspected = false
      F.patched(Git, "exec", function(exec)
        return function(args, opts)
          if args[1] == "checkout" and opts and opts.env and opts.env.GIT_DIR then
            inspected = true
            T.assert_eq(TestGit.run(dir, { "rev-parse", "HEAD" }), old)
            T.assert_eq(TestGit.run(dir, { "symbolic-ref", "HEAD" }), branch)
            T.assert_eq(TestGit.run(dir, { "reflog", "show", "--format=%H %gs", "HEAD" }), reflog)
            T.assert_eq(Fs.read_file(Util.join(dir, ".git", "index")), index)
            T.assert_eq(Fs.read_file(file), "return 'unstaged'\n")
          end
          return exec(args, opts)
        end
      end, function()
        local result = clutch.update({ force = true })
        T.assert_eq(#result.failed, 0, Util.inspect(result))
      end)
      T.assert_true(inspected)
      T.assert_eq(TestGit.run(dir, { "rev-parse", "HEAD" }), target)
      T.assert_eq(TestGit.run(dir, { "rev-parse", branch }), target)
      local rel = "lua/force_" .. format .. "/init.lua"
      T.assert_eq(TestGit.run(dir, { "show", Git.DISCARDED_REF .. ":" .. rel }), "return 'unstaged'")
      T.assert_eq(TestGit.run(dir, { "show", Git.DISCARDED_REF .. "^2:" .. rel }), "return 'staged'")
      F.assert_cleaned_up(dir)
    end)

    T.test(format .. " refuses failed private storage and HEAD writes before changing the checkout", function()
      local repo, dir, file = F.installed("fail_" .. format)
      verify_format(dir)
      local old = TestGit.run(dir, { "rev-parse", "HEAD" })
      local branch = TestGit.run(dir, { "symbolic-ref", "HEAD" })
      local reflog = TestGit.run(dir, { "reflog", "show", "--format=%H %gs", "HEAD" })
      repo.commit("incoming.txt", "incoming\n")
      Fs.write_file(file, "return 'edit'\n")
      local index = Fs.read_file(Util.join(dir, ".git", "index"))
      for _, failure in ipairs({ "storage", "initial", "saved" }) do
        local writes = 0
        F.patched(Fs, "mkdir", function(mkdir)
          return function(path, ...)
            if failure == "storage" and path:sub(-9) == "/reftable" then
              return false, "injected private storage failure"
            end
            return mkdir(path, ...)
          end
        end, function()
          F.patched(Git, "exec", function(exec)
            return function(args, opts)
              if args[1] == "update-ref" and opts and opts.env and opts.env.GIT_DIR then
                writes = writes + 1
                if (failure == "initial" and writes == 1) or (failure == "saved" and writes == 2) then
                  return { ok = false, code = 128, stdout = "", stderr = "injected private HEAD failure" }
                end
              end
              return exec(args, opts)
            end
          end, function()
            local result = clutch.update({ force = true })
            T.assert_eq(#result.failed, 1, Util.inspect(result))
            T.assert_true(result.failed[1].error:find("injected", 1, true), result.failed[1].error)
          end)
        end)
        if failure == "storage" then
          T.assert_eq(writes, 0)
        end
        T.assert_eq(TestGit.run(dir, { "rev-parse", "HEAD" }), old)
        T.assert_eq(TestGit.run(dir, { "symbolic-ref", "HEAD" }), branch)
        T.assert_eq(TestGit.run(dir, { "reflog", "show", "--format=%H %gs", "HEAD" }), reflog)
        T.assert_eq(Fs.read_file(Util.join(dir, ".git", "index")), index)
        T.assert_eq(Fs.read_file(file), "return 'edit'\n")
        F.assert_cleaned_up(dir)
      end
    end)

    T.test(format .. " adopts a baseline and records an explicit build commit", function()
      local repo = T.make_repo("build_" .. format, "build_" .. format)
      local opts = T.options(Util.join(T.tmp, "build_" .. format))
      local spec = { { url = repo.url, name = "build_" .. format } }
      T.load(spec, opts, {})
      T.assert_eq(#clutch.install().failed, 0)
      local name = spec[1].name
      local plugin = Config.plugins[name]
      verify_format(plugin.dir)
      T.assert_eq(T.records(opts)[name].commit, repo.head())
      local built = 0
      plugin.build = function()
        built = built + 1
      end
      local result = clutch.check({ plugins = name, preview = true })
      T.assert_eq(#result.failed, 0, Util.inspect(result))
      T.assert_true(require("clutch.script").format("check", result):find("build step changed", 1, true))
      T.assert_eq(built, 0)
      T.assert_eq(#clutch.build({ plugins = name }).failed, 0)
      T.assert_eq(built, 1)
      T.assert_eq(T.records(opts)[name].commit, repo.head())
      local State = require("clutch.manage.state")
      local before = State.snapshot()
      local next_commit = repo.commit("new.txt", "new\n")
      TestGit.run(plugin.dir, { "fetch", "-q", "origin" })
      TestGit.run(plugin.dir, { "checkout", "-q", "--detach", next_commit })
      T.assert_true(before[name].git ~= State.snapshot()[name].git, "a moved HEAD must trigger a reload")
      T.assert_eq(#clutch.build({ needed = true }).failed, 0)
      T.assert_eq(built, 2)
      T.assert_eq(T.records(opts)[name].commit, next_commit)
    end)
    Git.clone_argv = clone
  else
    io.stderr:write("  SKIP  Git does not support reftable\n")
  end
end
T.test("only HEAD itself is the commit checked out, never a tag or a branch with that name", function()
  local repo = T.make_repo("named_head", "named_head")
  local commit = TestGit.run(repo.work, { "rev-parse", "HEAD" })
  for _, format in ipairs({ "files", "reftable" }) do
    local dir = Util.join(T.tmp, "named-head-" .. format)
    local argv = format == "files" and { "clone", "-q", repo.url, dir }
      or { "clone", "-q", "--ref-format=reftable", repo.url, dir }
    local res = Process.exec(TestGit.argv(argv), { env = TestGit.env() })
    if res and res.ok then
      TestGit.run(dir, { "update-ref", "refs/tags/HEAD", commit })
      TestGit.run(dir, { "update-ref", "refs/heads/HEAD", commit })
      T.assert_eq(Git.current_commit(dir), commit, format .. ": on a branch")
      TestGit.run(dir, { "symbolic-ref", "HEAD", "refs/heads/gone" })
      T.assert_eq(Git.current_commit(dir), nil, format .. ": on a branch with no commit")
      TestGit.run(dir, { "update-ref", "--no-deref", "HEAD", commit })
      T.assert_eq(Git.current_commit(dir), commit, format .. ": detached")
    else
      T.assert_true(format == "reftable", "a plain clone works")
      io.stderr:write("  SKIP  Git does not support reftable\n")
    end
  end
end)

T.test("worker HEAD fallback is bounded and offline and rejects invalid answers", function()
  F.patched(Git, "head_commit", function()
    return function()
      return nil
    end
  end, function()
    for _, answer in ipairs({ "not a hash", "", string.rep("a", 40) .. "\nextra" }) do
      F.patched(Git, "exec", function()
        return function(_, opts)
          T.assert_eq(opts.timeout, 5)
          T.assert_eq(opts.max_stdout, 128)
          T.assert_eq(opts.env.GIT_ALLOW_PROTOCOL, "")
          T.assert_eq(opts.env.GIT_NO_LAZY_FETCH, "1")
          T.assert_eq(opts.env.GIT_NO_REPLACE_OBJECTS, "1")
          return { ok = true, stdout = answer }
        end
      end, function()
        T.assert_eq(Git.current_commit(T.tmp), nil)
      end)
    end
    F.patched(Git, "exec", function()
      return function()
        return { ok = true, stdout = string.rep("a", 40), truncated = true }
      end
    end, function()
      T.assert_eq(Git.current_commit(T.tmp), nil)
    end)
    F.patched(Git, "exec", function()
      return function()
        return nil, "unreadable"
      end
    end, function()
      T.assert_eq(Git.current_commit(T.tmp), nil)
    end)
  end)
end)
T.finish()
