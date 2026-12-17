-- A preview compares commits during Check, without switching or building either one.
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
local T = require("helpers.build").new("preview")

local function review(name)
  local result = clutch.check({ plugins = name, preview = true })
  local text = Script.format("check", result)
  T.assert_eq(#result.failed, 0, text)
  T.assert_true(result.preview, text)
  return result.preview, text
end

local function contains(text, part)
  T.assert_true(text:find(part, 1, true), "missing " .. part .. " in " .. text)
end

T.test("shows changed scripts and metadata from fixed commits, leaves local changes and state alone", function()
  local repo = T.make_repo("sample", "sample")
  local opts = T.options(Util.join(T.tmp, "sample"), { pkg = { files = { "./custom.lua" } } })
  local old = repo.commit("build.sh", "echo old\n")
  local built = 0
  local spec = {
    {
      url = repo.url,
      name = "sample",
      opts = {},
      build = function()
        built = built + 1
      end,
    },
  }
  T.load(spec, opts, { "sample" })
  T.assert_eq(#clutch.install().failed, 0)
  T.assert_eq(built, 1)
  local dir = Config.plugins.sample.dir
  local script = Util.join(dir, "build.sh")
  local builds = Util.join(opts.state_dir, "builds.json")
  local history, pin = assert(Fs.read_file(builds)), assert(Fs.read_file(opts.lockfile))
  assert(Fs.write_file(script, "echo PRIVATE_DIRTY_CONTENT\n"))
  local other = "refs/clutch/check/other/heads/main"
  TestGit.run(dir, { "update-ref", other, old })
  local pending = "return {dependencies = {'owner/candidate'}}\n"
  repo.commit("custom.lua", pending)
  repo.commit("clutch.json", '{"name":"metadata"}\n')
  local new = repo.commit("build.sh", "echo new\n")
  local loader = type(setfenv) == "function" and type(loadstring) == "function" and "loadstring" or "load"
  local compile = rawget(_G, loader)
  local compiled = false
  rawset(_G, loader, function(bytes, ...)
    if bytes == pending then
      compiled = true
    end
    return compile(bytes, ...)
  end)
  local original = Git.exec
  local moved = false
  Git.exec = function(args, options)
    if args[1] == "diff-tree" then
      -- Another check or a fetch must not change what this comparison describes.
      T.assert_true(Util.tbl_contains(args, "--no-ext-diff"))
      T.assert_true(Util.tbl_contains(args, "--no-textconv"))
      for _, ref in
        ipairs(
          Util.split(TestGit.run(dir, { "for-each-ref", "--format=%(refname)", "refs/clutch/check/" }), "\n", true)
        )
      do
        if ref ~= other and ref ~= "" then
          TestGit.run(dir, { "update-ref", ref, old })
          moved = true
        end
      end
    end
    if
      args[1] == "diff-tree"
      or args[1] == "cat-file"
      or args[1] == "rev-parse"
      or args[1] == "show-ref"
      or args[1] == "symbolic-ref"
    then
      T.assert_eq(options.env.GIT_NO_LAZY_FETCH, "1")
      T.assert_eq(options.env.GIT_NO_REPLACE_OBJECTS, "1")
      T.assert_eq(options.env.GIT_ALLOW_PROTOCOL, "")
    end
    return original(args, options)
  end
  local ok, p, text = pcall(review, { "sample" })
  Git.exec = original
  rawset(_G, loader, compile)
  T.assert_true(ok, p)
  T.assert_true(moved)
  T.assert_true(not compiled, "the preview must never compile candidate Lua")
  T.assert_eq(p.current, old)
  T.assert_eq(p.target, new)
  contains(text, old)
  contains(text, new)
  contains(text, "opaque")
  contains(text, "custom.lua")
  contains(text, "owner/candidate")
  contains(text, "clutch.json")
  contains(text, "- echo old")
  contains(text, "+ echo new")
  contains(text, "Excludes local edits")
  T.assert_true(not text:find("PRIVATE_DIRTY_CONTENT", 1, true))
  T.assert_eq(Config.plugins.candidate, nil)
  T.assert_eq(TestGit.run(dir, { "rev-parse", "HEAD" }), old)
  T.assert_eq(Fs.read_file(script), "echo PRIVATE_DIRTY_CONTENT\n")
  T.assert_eq(Fs.read_file(builds), history)
  T.assert_eq(Fs.read_file(opts.lockfile), pin)
  T.assert_eq(TestGit.run(dir, { "for-each-ref", "--format=%(refname)", "refs/clutch/check/" }), other)
  T.assert_eq(built, 1)
  T.assert_true(not pcall(clutch.update, { plugins = "sample", preview = true }))
  T.assert_eq(TestGit.run(dir, { "rev-parse", "HEAD" }), old)
end)

T.test("an invalid preview cannot fetch every plugin or fall back to a regular check", function()
  local repo = T.make_repo("eligible", "eligible")
  local opts = T.options(Util.join(T.tmp, "eligible"))
  T.load(
    { { url = repo.url, name = "eligible" }, { name = "virtual", virtual = true }, { name = "local", dir = repo.work } },
    opts,
    {}
  )
  local function refused(name)
    local result = clutch.check({ plugins = name, preview = true })
    T.assert_eq(#result.failed, 1, Util.inspect(result))
    T.assert_eq(result.preview, nil)
  end
  refused("eligible")
  T.assert_eq(#clutch.install({ plugins = "eligible" }).failed, 0)
  local original = Git.check_fetch_argv
  local attempts = 0
  Git.check_fetch_argv = function(...)
    attempts = attempts + 1
    return original(...)
  end
  local ok, err = pcall(function()
    refused(nil)
    refused({})
    refused("unknown")
    refused("virtual")
    refused("local")
    refused("clutch.rex")
    refused({ "eligible", "eligible" })
    refused({ "eligible", "unknown" })
    Config.plugins.eligible.pin = true
    refused("eligible")
  end)
  Git.check_fetch_argv = original
  T.assert_true(ok, err)
  T.assert_eq(attempts, 0)
end)

T.test("marks binary, large and non-regular files, preserves line endings and escapes controls", function()
  local repo = T.make_repo("data", "data")
  local old = repo.commit("install.sh", "before\n")
  T.load({ { name = "data", url = repo.url } }, T.options(Util.join(T.tmp, "data")), {})
  T.assert_eq(#clutch.install().failed, 0)
  local dir = Config.plugins.data.dir
  for path, bytes in pairs({
    ["binary.sh"] = "start\0end",
    ["large.sh"] = ("Q"):rep(16385),
    ["many.sh"] = ("line\n"):rep(257),
    ["clutch.lua"] = "--\27[32m\226\128\174\n--\tline\r\n-- literal \\x1b\n-- no LF",
    ["other.txt"] = "not listed as text",
  }) do
    assert(Fs.write_file(Util.join(repo.work, path), bytes))
  end
  os.remove(Util.join(repo.work, "install.sh"))
  TestGit.run(repo.work, { "add", "-A" })
  -- Store the modes directly so the test works without symlink privileges on Windows.
  local blob = TestGit.run(repo.work, { "rev-parse", ":other.txt" })
  TestGit.run(repo.work, { "update-index", "--add", "--cacheinfo", "160000," .. old .. ",nested" })
  TestGit.run(repo.work, { "update-index", "--add", "--cacheinfo", "120000," .. blob .. ",link.sh" })
  TestGit.run(repo.work, { "commit", "-qm", "add mixed content" })
  local original = Git.exec
  local reads = {}
  Git.exec = function(args, opts)
    if args[1] == "cat-file" and args[2] == "blob" then
      reads[args[3]] = true
    end
    return original(args, opts)
  end
  local ok, p, text = pcall(review, "Data")
  Git.exec = original
  T.assert_true(ok, p)
  T.assert_eq(p.changes[1].path, "clutch.lua")
  T.assert_true(not reads[blob] and not reads[TestGit.run(repo.work, { "rev-parse", "HEAD:large.sh" })])
  for _, part in ipairs({
    "binary or non-UTF-8",
    "file exceeds",
    "text limit",
    "symbolic link",
    "submodule contents unreviewed",
    "path only",
    "- before",
    "\\x1b",
    "\\u{202e}",
    "\\tline\\x0d",
    "literal \\\\x1b",
    "No newline at end of file",
  }) do
    contains(text, part)
  end
  T.assert_true(not text:find("\27", 1, true) and not text:find("not listed as text", 1, true))
  T.assert_eq(TestGit.run(dir, { "rev-parse", "HEAD" }), old)
end)

T.test("an unavailable blob is flagged, and a comparison error still drops this check's refs", function()
  local repo = T.make_repo("missing", "missing")
  local opts = T.options(Util.join(T.tmp, "missing"))
  T.load({ { name = "missing", url = repo.url } }, opts, {})
  T.assert_eq(#clutch.install().failed, 0)
  local dir = Config.plugins.missing.dir
  local target = repo.commit("clutch.lua", "return {}\n")
  local read, raises = Git.read_objects, false
  Git.read_objects = function(path, args, ...)
    if args[1] == "cat-file" then
      if raises then
        error("PRIVATE_DIAGNOSTIC")
      end
      return { ok = false, stderr = "PRIVATE_DIAGNOSTIC" }
    end
    return read(path, args, ...)
  end
  local ok, p, text = pcall(review, "missing")
  raises = true
  local result = clutch.check({ plugins = "missing", preview = true })
  Git.read_objects = read
  T.assert_true(ok, p)
  T.assert_eq(p.target, target)
  contains(text, "blob unavailable")
  T.assert_eq(#result.failed, 1)
  T.assert_true(not (text .. Util.inspect(result)):find("PRIVATE_DIAGNOSTIC", 1, true))
  T.assert_eq(TestGit.run(dir, { "for-each-ref", "--format=%(refname)", "refs/clutch/check/" }), "")
end)

T.test("bounded paths, safe source, opaque callbacks and an unchanged checkout with a new command", function()
  local repo = T.make_repo("list", "list")
  local opts = T.options(Util.join(T.tmp, "list"))
  T.load({ { name = "list", url = repo.url } }, opts, {})
  T.assert_eq(#clutch.install().failed, 0)
  local plugin = Config.plugins.list
  plugin.build = "printf SECRET"
  local same, shown = review("list")
  T.assert_eq(same.current, same.target)
  contains(shown, "build step changed")
  T.assert_true(not shown:find("SECRET", 1, true))
  plugin.build = {
    { "sh", "-c", "SECRET" },
    function()
      error("callback ran")
    end,
  }
  -- Supply a credential-bearing URL only after assembling the local fetch.
  local fetch = Git.check_fetch_argv
  Git.check_fetch_argv = function(entry, ns)
    local argv = fetch(entry, ns)
    entry.url = "https://user:SECRET@example.invalid/team/repo?token=SECRET#SECRET"
    return argv
  end
  for i = 1, 70 do
    assert(Fs.write_file(Util.join(repo.work, "a" .. i .. ".sh"), "echo script\n"))
  end
  local new = repo.commit("clutch.json", "{}\n")
  local ok, p, text = pcall(review, "list")
  Git.check_fetch_argv = fetch
  plugin.url = repo.url
  T.assert_true(ok, p)
  T.assert_eq(p.target, new)
  T.assert_eq(p.source, "https://example.invalid/team/repo")
  T.assert_true(not (text .. assert(Util.json_encode(p))):find("SECRET", 1, true))
  T.assert_eq(#p.changes, 64)
  T.assert_true(p.truncated)
  contains(text, "opaque")
  contains(text, "truncated")
  contains(text, "file limit reached")
  contains(text, "+ {}")
end)

T.finish()
