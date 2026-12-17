-- Ref names can denote the same loose path even when lowercasing them gives different bytes.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("ref_alias")
local F = require("helpers.force").new(T)
local eq, check = T.assert_eq, T.assert_true

local function resolves(dir, ref)
  local alias = assert(Git.read_objects(dir, { "show-ref", "--verify", "--quiet", ref }))
  check(alias.ok or alias.code == 1, alias.stderr)
  return alias.ok
end

local function cleaned(dir)
  for _, entry in ipairs(Fs.list_dir(Util.join(dir, ".git", "refs"))) do
    check(not entry.name:match("^%.clutch%-paths%-"), "left behind " .. entry.name)
  end
end

local function tag_move(name, local_tag, incoming, alternate, opts)
  opts = opts or {}
  local old, dir, file = F.installed(name)
  local p = Config.plugins[name]
  local first = old.head()
  if opts.ignore_case ~= nil then
    TestGit.run(dir, { "config", "core.ignorecase", tostring(opts.ignore_case) })
  end
  TestGit.run(dir, { "tag", local_tag })
  -- Ask Git about the actual storage. Case-sensitive volumes can keep both.
  local alias = resolves(dir, "refs/tags/" .. alternate)
  local fork = T.make_repo(name .. "_fork", name)
  local latest = fork.commit("build.sh", "echo changed\n")
  TestGit.run(fork.work, { "tag", incoming })
  p.url = fork.url
  if alias then
    local err = F.refused_switch(p, old, file, opts.force)
    check(err:find("tag", 1, true), err)
    eq(TestGit.run(dir, { "rev-parse", "refs/tags/" .. alternate }), first)
  else
    local result = clutch.update({ plugins = name })
    eq(#result.failed, 0, Util.inspect(result.failed))
    eq(TestGit.run(dir, { "rev-parse", "HEAD" }), latest)
    eq(TestGit.run(dir, { "rev-parse", "refs/tags/" .. incoming }), latest)
  end
  eq(TestGit.run(dir, { "rev-parse", "refs/tags/" .. local_tag }), first)
  cleaned(dir)
end

T.test("a source switch preserves a local tag whose spelling aliases an incoming tag", function()
  tag_move("equal", "τέλος", "ΤΈΛΟΣ", "ΤΈΛΟΣ")
end)

T.test("a local tag can block a differently spelled parent before forced discard", function()
  tag_move("child", "τέλος", "ΤΈΛΟΣ/v2", "ΤΈΛΟΣ", { force = true })
end)

T.test("an incoming tag can alias a directory of local tags", function()
  tag_move("parent", "τέλος/v1", "ΤΈΛΟΣ", "ΤΈΛΟΣ/v1")
end)

T.test("ref paths still follow the volume when core.ignorecase is false", function()
  tag_move("upper", "Archive/τέλος", "archive/ΤΈΛΟΣ", "archive/ΤΈΛΟΣ", { ignore_case = false })
end)

T.test("distinct tags in the same non-ASCII directory can coexist", function()
  tag_move("siblings", "Δοκιμή%1/v1", "Δοκιμή%1/v2", "Δοκιμή%1/v2")
end)

T.test("mapped tracking refs respect aliases outside the origin namespace", function()
  local old, dir, file = F.installed("mapped")
  local p = Config.plugins.mapped
  local existing, alternate = "refs/remotes/team/τέλος", "refs/remotes/team/ΤΈΛΟΣ"
  TestGit.run(dir, { "update-ref", existing, old.head() })
  TestGit.run(dir, { "config", "--add", "remote.origin.fetch", "+refs/heads/main:" .. alternate .. "/next" })
  local fork = T.make_repo("mapped_fork", "mapped")
  local latest = fork.commit("build.sh", "echo changed\n")
  p.url = fork.url
  if resolves(dir, alternate) then
    local err = F.refused_switch(p, old, file, false)
    check(err:find("tracking ref", 1, true), err)
  else
    local result = clutch.update({ plugins = p.name })
    eq(#result.failed, 0, Util.inspect(result.failed))
    eq(TestGit.run(dir, { "rev-parse", alternate .. "/next" }), latest)
  end
  eq(TestGit.run(dir, { "rev-parse", existing }), old.head())
  cleaned(dir)
end)

T.test("an unreadable spelling check stops before forced discard and cleans up", function()
  local old, dir, file = F.installed("unreadable")
  local p = Config.plugins.unreadable
  local fork = T.make_repo("unreadable_fork", "unreadable")
  local latest = fork.commit("build.sh", "echo changed\n")
  TestGit.run(fork.work, { "tag", "τέλος" })
  p.url = fork.url
  local reftable = TestGit.run(dir, { "rev-parse", "--show-ref-format" }) == "reftable"
  local read_marker = false
  F.patched(Fs, "read_all", function(read)
    return function(path, limit)
      if path:find("/.clutch-paths-", 1, true) then
        read_marker = true
        return nil, "simulated read failure", false
      end
      return read(path, limit)
    end
  end, function()
    if reftable then
      local result = clutch.update({ plugins = p.name })
      eq(#result.failed, 0, Util.inspect(result.failed))
      eq(TestGit.run(dir, { "rev-parse", "refs/tags/τέλος" }), latest)
    else
      local err = F.refused_switch(p, old, file, true)
      check(err:find("simulated read failure", 1, true), err)
    end
  end)
  eq(read_marker, not reftable)
  cleaned(dir)
end)

T.finish()
