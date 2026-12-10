-- How clutch.rex replaces its own checkout: Fs.swap_dir and staging failures. The swap and its
-- recovery are in tests/self_update_recover_spec.lua; the rest of the self-update tests are in
-- tests/self_update_spec.lua and the other tests/self_update_*_spec.lua files.
--
--   rex config check tests/self_update_swap_spec.lua
--   luajit tests/self_update_swap_spec.lua
--   lua5.4 tests/self_update_swap_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fixture = require("helpers.me_fixture")
local Fs = require("clutch.core.fs")
local Process = require("clutch.core.process")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")

local passed, failed = 0, 0

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    error(
      (msg or "Assertion failed") .. "\n  expected: " .. Util.inspect(expected) .. "\n  actual:   " .. Util.inspect(actual),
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

math.randomseed(os.time() + math.floor((os.clock() * 1000000) % 1000000))
local tmp_root = "/tmp/clutch_rex_self_swap_test_" .. tostring(os.time()) .. "_" .. tostring(math.random(10000, 99999))
Fs.mkdir_p(tmp_root)
local fx = Fixture.new(tmp_root)
local real_me = Config.me

local up = fx.upstream("clutch.rex")
-- Let the fixture serve partial clones, as GitHub does for the bootstrap's --filter=blob:none.
TestGit.run(up.work, { "config", "uploadpack.allowFilter", "true" })

--- Every file under `dir` (including .git) with its content, as one string.
local function snapshot(dir)
  local res = Process.exec({ "/usr/bin/find", dir, "-type", "f" }, { timeout = 10 })
  local files = {}
  for line in res.stdout:gmatch("[^\n]+") do
    files[#files + 1] = line
  end
  table.sort(files)
  local parts = {}
  for _, f in ipairs(files) do
    parts[#parts + 1] = f .. "\0" .. tostring(Fs.read_file(f))
  end
  return table.concat(parts, "\0\0")
end

--- Names in the plugin root that clutch.rex uses for staging and swaps.
local function leftovers(root)
  local out = {}
  for _, e in ipairs(Fs.list_dir(root)) do
    if e.name:sub(1, 9) == ".staging-" or e.name:sub(1, 5) == ".old-" then
      out[#out + 1] = e.name
    end
  end
  return out
end

io.stderr:write("Running clutch.rex self-update swap tests in " .. _VERSION .. "...\n")

test("Fs.swap_dir puts the old directory back when the move fails", function()
  local base = Util.join(tmp_root, "swapdir")
  local to, aside = Util.join(base, "live"), Util.join(base, ".aside")
  Fs.write_file(Util.join(to, "f"), "old")
  local ok, err = Fs.swap_dir(Util.join(base, "missing"), to, aside)
  assert_true(not ok and err, "moving a missing directory fails")
  assert_eq(Fs.read_file(Util.join(to, "f")), "old")
  assert_true(not Fs.exists(aside))
  Fs.write_file(Util.join(base, "new", "f"), "new")
  assert_true(Fs.swap_dir(Util.join(base, "new"), to, aside))
  assert_eq(Fs.read_file(Util.join(to, "f")), "new")
  assert_true(not Fs.exists(aside) and not Fs.exists(Util.join(base, "new")))
end)

test("a staging failure leaves the live checkout byte-identical", function()
  local opts = fx.options(Util.join(tmp_root, "fail"))
  local me_dir = fx.clone(up.url, Util.join(opts.root, "clutch.rex"))
  Config.me = me_dir
  up.commit("return 'next'\n", "next")
  local before = snapshot(me_dir)

  -- An unsigned target is refused.
  clutch.setup({ { up.url, verify_signature = true } }, opts)
  local upd = clutch.update()
  assert_true(upd.failed[1] and upd.failed[1].error:find("Signature verification failed", 1, true), Util.inspect(upd))
  assert_eq(snapshot(me_dir), before, "the live checkout must not change")
  assert_eq(#leftovers(opts.root), 0, Util.inspect(leftovers(opts.root)))

  -- A locked commit that doesn't exist.
  clutch.setup({ { up.url } }, opts)
  Fs.write_file(opts.lockfile, '{ "clutch.rex": { "branch": "main", "commit": "' .. string.rep("0", 40) .. '" } }\n')
  local rest = clutch.restore()
  assert_true(rest.failed[1] and rest.failed[1].error:find("Locked commit not found", 1, true), Util.inspect(rest))
  assert_eq(snapshot(me_dir), before, "the live checkout must not change")
  assert_eq(#leftovers(opts.root), 0)

  -- Untracked files would be lost in a swap, so they block it.
  Fs.write_file(Util.join(me_dir, "notes.txt"), "mine\n")
  upd = clutch.update()
  assert_true(upd.self_skipped and upd.self_skipped:find("untracked files", 1, true), Util.inspect(upd))
  assert_eq(Fs.read_file(Util.join(me_dir, "notes.txt")), "mine\n")
end)

Config.me = real_me
Fs.rm_rf(tmp_root)

io.stderr:write(string.format("\nResults: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  error("clutch.rex self-update swap test suite failed (" .. tostring(failed) .. " failure(s))", 0)
end
