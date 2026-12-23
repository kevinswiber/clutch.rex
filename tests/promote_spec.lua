-- Promoting a staged install never replaces or deletes an existing destination.
-- Runs under Rex GopherLua 5.1 (`tests/run.sh rex tests/promote_spec.lua`)
-- and LuaJIT (`luajit tests/promote_spec.lua`).

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local clutch = require("clutch")

local passed = 0
local failed = 0

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    error(
      (msg or "Assertion failed")
        .. "\n  expected: "
        .. Util.inspect(expected)
        .. "\n  actual:   "
        .. Util.inspect(actual),
      2
    )
  end
end

local function assert_true(val, msg)
  if not val then
    error(msg or "Expected truthy value", 2)
  end
end

local function test(name, fn)
  local ok, err = xpcall(fn, function(e)
    return debug.traceback(tostring(e), 2)
  end)
  if ok then
    passed = passed + 1
    io.stderr:write("  PASS  " .. name .. "\n")
  else
    failed = failed + 1
    io.stderr:write("  FAIL  " .. name .. "\n" .. tostring(err) .. "\n")
  end
end

package.path = root_dir .. "/tests/?.lua;" .. package.path
local tmp_root = require("helpers.tmp").root("promote")
Fs.mkdir_p(tmp_root)

local Host = require("helpers.host")
local NativeHelper = require("helpers.native")
local TestGit = require("helpers.git")
TestGit.setup(tmp_root)

--- A byte-exact snapshot of `path`: every entry's type, symlink target, and file contents.
local function snapshot(path)
  local shell, bin = Git.shell()
  local res = Process.exec(
    { assert(shell), "-c", 'ls -ld "$1"; ls -lAR "$1"; find "$1" -type f -exec cat {} +', "sh", path },
    { timeout = 5, env = bin and { PATH = bin .. ";" .. os.getenv("PATH") } or nil }
  )
  assert(res and res.ok, "snapshot failed for " .. path)
  -- `ls -l` shows types, sizes, mtimes, names, and link targets (`-A` skips `..`, which changes as
  -- siblings come and go); drop the "total" lines.
  return (res.stdout:gsub("total %d+\n", ""))
end

local function readlink(path)
  local res = Process.exec({ assert(Host.tool("readlink")), path }, { timeout = 5 })
  return res and res.ok and (res.stdout:gsub("\n$", "")) or nil
end

local function make_src(dir)
  Fs.mkdir_p(Util.join(dir, "lua"))
  assert_true(Fs.write_file(Util.join(dir, "lua", "staged.lua"), "return 'staged'\n"))
end

io.stderr:write("Running clutch.rex promote tests in " .. _VERSION .. "...\n")

test("rename_noreplace: moves into an absent destination", function()
  local base = Util.join(tmp_root, "absent")
  Fs.mkdir_p(base)
  local src, dest = Util.join(base, ".staging-x"), Util.join(base, "x")
  make_src(src)
  local ok, err = Fs.rename_noreplace(src, dest)
  assert_true(ok, err)
  assert_eq(Fs.read_file(Util.join(dest, "lua", "staged.lua")), "return 'staged'\n")
  assert_true(not Fs.exists(src), "source should be gone after the move")
end)

-- Each case builds something at `dest`, then expects the move to be refused and `dest` untouched.
local existing = {
  ["non-empty directory"] = function(dest)
    Fs.mkdir_p(Util.join(dest, "sub"))
    Fs.write_file(Util.join(dest, "keep.txt"), "mine\n")
    Fs.write_file(Util.join(dest, "sub", "deep.txt"), "deep\n")
  end,
  ["empty directory"] = function(dest)
    Fs.mkdir(dest)
  end,
  ["file"] = function(dest)
    Fs.write_file(dest, "a file, not a plugin\n")
  end,
  ["symlink"] = function(dest)
    local target = dest .. "-target"
    Fs.mkdir_p(target)
    Fs.write_file(Util.join(target, "t.txt"), "target\n")
    Host.dir_link(target, dest)
  end,
  ["dangling symlink"] = function(dest)
    Host.dir_link(dest .. "-nowhere", dest)
  end,
}

local kinds = {}
for kind in pairs(existing) do
  kinds[#kinds + 1] = kind
end
table.sort(kinds)

for i, kind in ipairs(kinds) do
  test("rename_noreplace: refuses an existing " .. kind, function()
    local base = Util.join(tmp_root, "helper_" .. i)
    Fs.mkdir_p(base)
    local src, dest = Util.join(base, ".staging-x"), Util.join(base, "x")
    make_src(src)
    existing[kind](dest)
    local before, link_before = snapshot(dest), readlink(dest)

    local ok, err = Fs.rename_noreplace(src, dest)
    assert_true(not ok, "must refuse to replace an existing " .. kind)
    assert_eq(err, dest .. " already exists; not replacing it")
    assert_eq(snapshot(dest), before, "destination must be untouched")
    assert_eq(readlink(dest), link_before, "symlink target must be untouched")
    assert_true(Fs.is_dir(src), "the helper leaves the source for the caller")
  end)
end

test("rename_noreplace: a claim that gets filled in is left alone", function()
  -- Simulate something writing into our claimed directory before the rename: rename(2) then
  -- fails with ENOTEMPTY, and neither directory may be removed.
  local base = Util.join(tmp_root, "filled")
  Fs.mkdir_p(base)
  -- Across parents even Windows uses the claim and retry path.
  local src, dest = Util.join(base, "other", ".staging-x"), Util.join(base, "x")
  make_src(src)
  local real_mkdir = Fs.mkdir
  Fs.mkdir = function(path)
    local ok, err = real_mkdir(path)
    if ok then
      Fs.write_file(Util.join(path, "intruder.txt"), "raced in\n")
    end
    return ok, err
  end
  -- The native helper needs neither a claim nor a retry.
  local ok, err = NativeHelper.without(function()
    return Fs.rename_noreplace(src, dest)
  end)
  Fs.mkdir = real_mkdir
  assert_true(not ok, "rename over a non-empty claim must fail")
  assert(err, "a refused move reports why")
  assert_true(err:find("Could not move", 1, true) ~= nil, err)
  assert_eq(Fs.read_file(Util.join(dest, "intruder.txt")), "raced in\n")
  assert_eq(Fs.read_file(Util.join(src, "lua", "staged.lua")), "return 'staged'\n")
end)

test("rename_noreplace: works where rename refuses an existing directory (Go's os.Rename)", function()
  -- Rex's GopherLua uses Go's os.Rename, which fails on any existing directory. Emulate it so the
  -- retry path runs under every interpreter, not only under Rex.
  local base = Util.join(tmp_root, "gorename")
  Fs.mkdir_p(base)
  -- Across parents even Windows uses the claim and retry path.
  local src, dest = Util.join(base, "other", ".staging-x"), Util.join(base, "x")
  make_src(src)
  local real_rename = os.rename
  local calls = 0
  ---@diagnostic disable-next-line: duplicate-set-field -- stands in for Go's os.rename on purpose
  os.rename = function(from, to)
    calls = calls + 1
    if Fs.is_dir(to) then
      return nil, "rename " .. from .. " " .. to .. ": file exists"
    end
    return real_rename(from, to)
  end
  -- The native helper needs neither a claim nor a retry.
  local ok, err = NativeHelper.without(function()
    return Fs.rename_noreplace(src, dest)
  end)
  os.rename = real_rename
  assert_true(ok, err)
  assert_eq(calls, 2)
  assert_eq(Fs.read_file(Util.join(dest, "lua", "staged.lua")), "return 'staged'\n")
end)

test("install: refuses to replace what appears at the plugin dir, removes staging, reports it", function()
  -- Specs are merged by URL, so each plugin gets its own repo.
  local function make_repo(name)
    local work = Util.join(tmp_root, "remote_" .. name)
    Fs.mkdir_p(Util.join(work, "lua"))
    Fs.write_file(Util.join(work, "lua", "p.lua"), "return {}\n")
    TestGit.run(work, { "init", "-b", "main" })
    TestGit.run(work, { "add", "." })
    TestGit.run(work, { "commit", "-m", "initial" })
    return "file://" .. work
  end

  local root = Util.join(tmp_root, "plugins")
  local cfg_dir = Util.join(tmp_root, "cfg")
  local spec = { { url = make_repo("p-absent"), name = "p-absent" } }
  for i, kind in ipairs(kinds) do
    local name = "p-" .. i
    spec[#spec + 1] = { url = make_repo(name), name = name, kind = kind }
  end
  local plugin_spec = {}
  for _, s in ipairs(spec) do
    plugin_spec[#plugin_spec + 1] = { url = s.url, name = s.name, verify_signature = true }
  end
  clutch.setup(plugin_spec, {
    root = root,
    config_dir = cfg_dir,
    lockfile = Util.join(cfg_dir, "clutch-lock.json"),
    state_dir = Util.join(cfg_dir, "state"),
    git = { filter = false },
    actions = { enabled = false },
    install = { missing = false },
  })

  -- The destinations appear after the clone, while the staged checkout is verified: the
  -- moment a check-then-rename would race with.
  local before = {}
  local real_verify = Git.verify_signature
  Git.verify_signature = function(dir)
    for _, s in ipairs(spec) do
      if s.kind and dir:find("/.staging-" .. s.name .. "-", 1, true) then
        local dest = Util.join(root, s.name)
        existing[s.kind](dest)
        before[s.name] = { snap = snapshot(dest), link = readlink(dest) }
      end
    end
    return true, nil
  end
  local ok, summary = pcall(clutch.install)
  Git.verify_signature = real_verify
  assert_true(ok, tostring(summary))

  assert_eq(#summary.installed, 1, Util.inspect(summary))
  assert_eq(summary.installed[1].name, "p-absent")
  assert_eq(Fs.read_file(Util.join(root, "p-absent", "lua", "p.lua")), "return {}\n")

  assert_eq(#summary.failed, #kinds, Util.inspect(summary.failed))
  local failures = {}
  for _, f in ipairs(summary.failed) do
    failures[f.name] = f.error
  end
  for _, s in ipairs(spec) do
    if s.kind then
      local dest = Util.join(root, s.name)
      assert_eq(failures[s.name], dest .. " already exists; not replacing it", s.kind)
      assert_eq(snapshot(dest), before[s.name].snap, s.kind .. " must be untouched")
      assert_eq(readlink(dest), before[s.name].link, s.kind .. " symlink target must be untouched")
    end
  end
  for _, entry in ipairs(Fs.list_dir(root)) do
    assert_true(entry.name:sub(1, 9) ~= ".staging-", "staging dir left behind: " .. entry.name)
  end
  assert_true(Config.plugins["p-absent"]._.installed)
end)

test("a move nobody answers for is neither undone nor built, and ends a Sync; the next one settles it", function()
  for i, case in ipairs({ { true, "install" }, { false, "install" }, { true, "sync" }, { false, "sync" } }) do
    local moved, first = case[1], case[2]
    local name = "q-" .. i
    local base = Util.join(tmp_root, name)
    local root, cfg_dir = Util.join(base, "data"), Util.join(base, "config")
    local remote = Util.join(base, "remote")
    Fs.mkdir_p(Util.join(remote, "lua"))
    Fs.write_file(Util.join(remote, "lua", "p.lua"), "return {}\n")
    TestGit.run(remote, { "init", "-b", "main" })
    TestGit.run(remote, { "add", "." })
    TestGit.run(remote, { "commit", "-m", "initial" })
    local built = 0
    clutch.setup({
      {
        url = "file://" .. remote,
        name = name,
        build = function()
          built = built + 1
        end,
      },
    }, {
      root = root,
      config_dir = cfg_dir,
      lockfile = Util.join(cfg_dir, "clutch-lock.json"),
      state_dir = Util.join(cfg_dir, "state"),
      git = { filter = false },
      actions = { enabled = false },
      install = { missing = false },
    })
    local rename = Fs.rename_noreplace
    Fs.rename_noreplace = function(src, dest, guard)
      if moved then
        assert_true(rename(src, dest, guard))
      end
      return false, "no answer", true
    end
    local ok, summary = pcall(clutch[first])
    Fs.rename_noreplace = rename
    assert_true(ok, tostring(summary))
    if first == "sync" then
      require("clutch.script").format("sync", summary)
      summary = summary.install
    end
    assert_eq(#summary.failed, 1, Util.inspect(summary))
    assert_true(summary.failed[1].error:find("no answer. Run Plugins: Sync", 1, true), summary.failed[1].error)
    assert_eq(built, 0)
    local names = {}
    for _, entry in ipairs(Fs.list_dir(root)) do
      if entry.type == "directory" then
        names[#names + 1] = entry.name:gsub("^(%.staging%-).*", "%1")
      end
    end
    assert_eq(table.concat(names, " "), moved and name or ".staging-", "the checkout is kept, where it is")
    local builds = require("clutch.manage.builds").load()
    assert_true(builds[name] and builds[name].pending, "it still needs its build: " .. Util.inspect(builds))

    summary = clutch.sync()
    assert_eq(built, 1, Util.inspect(summary))
    assert_eq(Fs.read_file(Util.join(root, name, "lua", "p.lua")), "return {}\n")
    for _, entry in ipairs(Fs.list_dir(root)) do
      assert_true(entry.name:sub(1, 9) ~= ".staging-", "staging dir left behind: " .. entry.name)
    end
  end
end)

test("a move nobody answers for records nothing of what is at the plugin's directory", function()
  local Shell = require("clutch.manage.shell")
  for _, op in ipairs({ "install", "sync", "restore" }) do
    local base = Util.join(tmp_root, "rival-" .. op)
    local root, cfg_dir = Util.join(base, "data"), Util.join(base, "config")
    local remote = Util.join(base, "remote")
    local hook, theirs = Util.join("shell", "zsh", "hook.zsh"), Util.join("shell", "zsh", "theirs.zsh")
    Fs.write_file(Util.join(remote, hook), "echo ours\n")
    TestGit.run(remote, { "init", "-b", "main" })
    TestGit.run(remote, { "add", "." })
    TestGit.run(remote, { "commit", "-m", "initial" })
    clutch.setup({ { url = "file://" .. remote, name = "q", shell = true } }, {
      root = root,
      config_dir = cfg_dir,
      lockfile = Util.join(cfg_dir, "clutch-lock.json"),
      state_dir = Util.join(cfg_dir, "state"),
      git = { filter = false },
      actions = { enabled = false },
      install = { missing = false },
    })
    assert_eq(#clutch.sync().install.installed, 1)
    local function recorded()
      local loader = assert(Fs.read_file(Shell.loader_path("zsh")))
      return Fs.read_file(Util.join(cfg_dir, "clutch-lock.json")) .. loader
    end
    local before = recorded()
    assert_true(before:find("hook", 1, true), before)

    -- The checkout goes, and while it is installed again something else takes its place.
    local dir = Util.join(root, "q")
    assert_true(Fs.rm_rf(dir))
    local rename = Fs.rename_noreplace
    Fs.rename_noreplace = function(_, dest)
      Fs.write_file(Util.join(dest, theirs), "echo theirs\n")
      TestGit.run(dest, { "init", "-b", "main" })
      TestGit.run(dest, { "add", "." })
      TestGit.run(dest, { "commit", "-m", "theirs" })
      return false, "no answer", true
    end
    local ok, summary = pcall(clutch[op])
    Fs.rename_noreplace = rename
    assert_true(ok, tostring(summary))
    assert_eq(#(summary.install or summary).failed, 1, Util.inspect(summary))
    assert_eq(recorded(), before, op)
    assert_eq(Fs.read_file(Util.join(dir, theirs)), "echo theirs\n")
  end
end)

--- Run `fn` with a Git that takes every checkout for another user's, as Git for Windows does on
--- a share: the clone works, and then Git won't read what it made. Git has a switch for that,
--- for its own tests.
---@param fn fun(): table
---@return table
local function distrusted(fn)
  local exec = Git.exec
  ---@diagnostic disable-next-line: duplicate-set-field -- put back below
  Git.exec = function(args, opts)
    local same = Util.tbl_deep_extend("force", {}, opts or {})
    same.env = Util.tbl_deep_extend("force", same.env or {}, {
      GIT_TEST_ASSUME_DIFFERENT_OWNER = "1",
      GIT_CONFIG_NOSYSTEM = "1",
      GIT_CONFIG_GLOBAL = Util.join(tmp_root, "no-gitconfig"),
      GIT_CONFIG_COUNT = "0",
    })
    return exec(args, same)
  end
  local ok, res = pcall(fn)
  Git.exec = exec
  assert_true(ok, tostring(res))
  return res
end

test("a checkout that Git refuses to read is neither installed without a pin nor updated", function()
  local work = Util.join(tmp_root, "remote_owner")
  Fs.mkdir_p(Util.join(work, "lua"))
  Fs.write_file(Util.join(work, "lua", "p.lua"), "return {}\n")
  TestGit.run(work, { "init", "-b", "main" })
  TestGit.run(work, { "add", "." })
  TestGit.run(work, { "commit", "-m", "initial" })
  local root, cfg_dir = Util.join(tmp_root, "owner plugins"), Util.join(tmp_root, "owner cfg")
  -- Git compares the setting with the directory's real name (`/private/tmp` for macOS's `/tmp`).
  local real = Util.dirname(TestGit.run(work, { "rev-parse", "--show-toplevel" }))
  local advice = "Add " .. Util.join(real, "owner plugins") .. "/* to safe.directory"
  clutch.setup({ { url = "file://" .. work, name = "p-owner" } }, {
    root = root,
    config_dir = cfg_dir,
    lockfile = Util.join(cfg_dir, "clutch-lock.json"),
    state_dir = Util.join(cfg_dir, "state"),
    git = { filter = false },
    actions = { enabled = false },
    install = { missing = false },
  })
  local summary = distrusted(clutch.install)
  assert_eq(#summary.installed, 0, Util.inspect(summary))
  assert_eq(#summary.failed, 1, Util.inspect(summary))
  local why = summary.failed[1].error
  assert_true(why:find("Git can't read the new checkout: ", 1, true), why)
  assert_true(why:find("dubious ownership", 1, true), why)
  assert_true(why:find(advice, 1, true), why)
  for _, entry in ipairs(Fs.list_dir(root)) do
    assert_true(entry.name:sub(1, 1) == "." and entry.name:sub(1, 9) ~= ".staging-", "left behind: " .. entry.name)
  end
  assert_true(not (Fs.read_file(Util.join(cfg_dir, "clutch-lock.json")) or ""):find("p-owner", 1, true), "no pin")

  summary = clutch.install()
  assert_eq(#summary.installed, 1, Util.inspect(summary))
  local head = Git.head_commit(Config.plugins["p-owner"].dir)
  summary = distrusted(clutch.update)
  assert_eq(#summary.failed, 1, Util.inspect(summary))
  why = summary.failed[1].error
  assert_true(why:find("dubious ownership", 1, true), "Git's reason: " .. why)
  assert_true(why:find(advice, 1, true), why)
  assert_eq(Git.head_commit(Config.plugins["p-owner"].dir), head)
end)

test("a remote whose default branch is gone still gives a tag, a version, a commit, and a pin", function()
  local work = Util.join(tmp_root, "remote_headless")
  Fs.mkdir_p(Util.join(work, "lua"))
  Fs.write_file(Util.join(work, "lua", "p.lua"), "return {}\n")
  TestGit.run(work, { "init", "-b", "main" })
  TestGit.run(work, { "add", "." })
  TestGit.run(work, { "commit", "-m", "initial" })
  TestGit.run(work, { "tag", "v1.0.0" })
  local head = assert(Git.head_commit(work))
  --- A spec with a remote of its own: two specs with one URL are one plugin.
  local function spec(name, extra)
    local to = Util.join(tmp_root, "headless_" .. name .. ".git")
    if not Fs.exists(to) then
      TestGit.run(tmp_root, { "clone", "--mirror", "file://" .. work, to })
    end
    return Util.tbl_deep_extend("force", { url = "file://" .. to, name = name }, extra or {}), to
  end
  local root, cfg_dir = Util.join(tmp_root, "headless plugins"), Util.join(tmp_root, "headless cfg")
  local function setup(specs)
    clutch.setup(specs, {
      root = root,
      config_dir = cfg_dir,
      lockfile = Util.join(cfg_dir, "clutch-lock.json"),
      state_dir = Util.join(cfg_dir, "state"),
      git = { filter = false },
      actions = { enabled = false },
      install = { missing = false },
    })
  end
  local pinned, pinned_remote = spec("p-pinned")
  setup({ pinned })
  assert_eq(#clutch.install().installed, 1)
  Fs.rm_rf(Config.plugins["p-pinned"].dir)

  -- A rename of the default branch leaves the remote's HEAD at the old name.
  for _, dir in ipairs({ work, pinned_remote }) do
    TestGit.run(dir, { "branch", "-m", "trunk" })
    TestGit.run(dir, { "symbolic-ref", "HEAD", "refs/heads/main" })
  end
  setup({ pinned })
  local summary = clutch.restore()
  assert_eq(#summary.failed, 0, Util.inspect(summary))
  assert_eq(Git.head_commit(Config.plugins["p-pinned"].dir), head, "restored from its pin")

  setup({
    pinned,
    (spec("p-tag", { tag = "v1.0.0" })),
    (spec("p-version", { version = "^1.0" })),
    (spec("p-commit", { commit = head })),
    (spec("p-default")),
  })
  summary = clutch.install()
  assert_eq(#summary.installed, 3, Util.inspect(summary))
  for _, name in ipairs({ "p-tag", "p-version", "p-commit" }) do
    assert_eq(Git.head_commit(Config.plugins[name].dir), head, name)
    assert_eq(Fs.read_file(Util.join(Config.plugins[name].dir, "lua", "p.lua")), "return {}\n", name)
  end

  -- With nothing selected, there is no commit to check out or pin.
  assert_eq(#summary.failed, 1, Util.inspect(summary))
  assert_eq(summary.failed[1].name, "p-default")
  local why = summary.failed[1].error
  assert_true(why:find("no commit checked out", 1, true) and why:find("Set `branch`", 1, true), why)
  assert_true(not Fs.exists(Config.plugins["p-default"].dir), "nothing was installed")
  local lock = assert(Fs.read_file(Util.join(cfg_dir, "clutch-lock.json")))
  assert_true(lock:find('"p-tag"', 1, true) and not lock:find('"p-default"', 1, true), lock)

  -- Nor is there one when the remote has a tag named HEAD, which Git reads where HEAD has none.
  TestGit.run(work, { "symbolic-ref", "HEAD", "refs/heads/trunk" })
  Fs.write_file(Util.join(work, "lua", "p.lua"), "return { later = true }\n")
  TestGit.run(work, { "add", "." })
  TestGit.run(work, { "commit", "-m", "later" })
  TestGit.run(work, { "update-ref", "refs/tags/HEAD", "HEAD" })
  TestGit.run(work, { "tag", "-d", "v1.0.0" })
  local bare = (spec("p-named"))
  local any = (spec("p-any", { version = "*" }))
  local chosen = (spec("p-chosen", { commit = head }))
  for _, name in ipairs({ "p-named", "p-any", "p-chosen" }) do
    TestGit.run(Util.join(tmp_root, "headless_" .. name .. ".git"), { "symbolic-ref", "HEAD", "refs/heads/main" })
  end
  setup({ bare, any, chosen })
  summary = clutch.install()
  assert_eq(#summary.failed, 2, Util.inspect(summary))
  for _, name in ipairs({ "p-named", "p-any" }) do
    assert_true(not Fs.exists(Config.plugins[name].dir), name .. " isn't installed")
  end
  assert_eq(Fs.read_file(Util.join(Config.plugins["p-chosen"].dir, "lua", "p.lua")), "return {}\n")
end)

Fs.rm_rf(tmp_root)

io.stderr:write(string.format("\nResults: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  error("clutch.rex promote test suite failed (" .. tostring(failed) .. " failure(s))", 0)
end
