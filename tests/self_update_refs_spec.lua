-- Staging copies the live .git/config, so the refs must use the same storage.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Semver = require("clutch.manage.semver")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("self_update_refs")
local F = require("helpers.force").new(T)
local fx = require("helpers.me_fixture").new(T.tmp)
local eq, check = T.assert_eq, T.assert_true
local real_me = Config.me
local name = "clutch.rex"
local up = fx.upstream(name)
local tip = up.commit("return 2\n", "second")

local function fixture(label, format, restore)
  local opts = fx.options(Util.join(T.tmp, label))
  local dir = Util.join(opts.root, name)
  Fs.mkdir_p(opts.root)
  TestGit.run(T.tmp, { "clone", "-q", "--filter=blob:none", "--ref-format=" .. format, up.url, dir })
  if not restore then
    TestGit.run(dir, { "reset", "-q", "--hard", up.first })
  end
  Config.me = dir
  local pin = { [name] = { branch = "main", commit = up.first, url = up.url } }
  assert(Fs.write_file(opts.lockfile, assert(Util.json_encode(pin))))
  clutch.setup({ { up.url } }, opts)
  return dir, opts
end

local function run(operation, live, default)
  local dir, opts = fixture(operation .. "_" .. live .. "_" .. default, live, operation == "restore")
  local expected = operation == "restore" and up.first or tip
  -- Set the default only on Clutch's staging clone. The live checkout
  -- and upstream already exist, and the caller's environment stays intact.
  F.patched(Git, "exec", function(exec)
    return function(args, options)
      if args[1] == "clone" then
        options = options or {}
        options.env = options.env or {}
        options.env.GIT_DEFAULT_REF_FORMAT = default
      end
      return exec(args, options)
    end
  end, function()
    local result = clutch[operation]({ plugins = name })
    eq(#result.failed, 0, Util.inspect(result.failed))
  end)
  eq(fx.head(dir), expected)
  eq(fx.read_lock(opts)[name].commit, expected)
  eq(TestGit.run(dir, { "rev-parse", "--show-ref-format" }), live)
  eq(Git.get_origin(dir), up.url)
  eq(TestGit.run(dir, { "config", "branch.main.merge" }), "refs/heads/main")
  eq(TestGit.run(dir, { "config", "remote.origin.promisor" }), "true")
  eq(TestGit.run(dir, { "config", "remote.origin.partialclonefilter" }), "blob:none")
end

local version = assert(Git.version())
T.test("Git before 2.44 needs neither a format probe nor a clone option", function()
  F.patched(Git, "version", function()
    return function()
      return Semver.version("2.43.0")
    end
  end, function()
    F.patched(Git, "exec", function()
      return function(args)
        eq(args[1], "clone")
        eq(table.concat(args, " "):find("--ref-format", 1, true), nil)
        return nil, "stopped before clone"
      end
    end, function()
      local ok, err = Git.clone_local("old", "stage")
      eq(ok, false)
      eq(err, "stopped before clone")
    end)
  end)
end)

if version >= assert(Semver.version("2.45.0")) then
  for _, operation in ipairs({ "update", "restore" }) do
    for _, live in ipairs({ "files", "reftable" }) do
      for _, default in ipairs({ "files", "reftable" }) do
        T.test(operation .. " keeps " .. live .. " when Git defaults to " .. default, function()
          run(operation, live, default)
        end)
      end
    end
  end

  T.test("an unreadable ref format stops staging before the checkout or pin changes", function()
    local dir, opts = fixture("unreadable", "files", false)
    F.patched(Git, "read_objects", function(read)
      return function(path, args, ...)
        if path == dir and args[2] == "--show-ref-format" then
          return { ok = true, stdout = "files\n", truncated = true }
        end
        return read(path, args, ...)
      end
    end, function()
      local result = clutch.update({ plugins = name })
      eq(#result.failed, 1, Util.inspect(result))
      check(result.failed[1].error:find("ref format", 1, true), result.failed[1].error)
    end)
    eq(fx.head(dir), up.first)
    eq(fx.read_lock(opts)[name].commit, up.first)
    eq(Git.get_origin(dir), up.url)
    for _, entry in ipairs(Fs.list_dir(opts.root)) do
      check(not entry.name:match("^%.staging%-"), entry.name)
    end
  end)
else
  io.stderr:write("  SKIP  reftable clones require Git 2.45 or newer\n")
end

Config.me = real_me
T.finish()
