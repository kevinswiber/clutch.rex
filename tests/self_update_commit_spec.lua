-- Tests for pinning clutch.rex to a commit, and for dropping the pin. Split from
-- tests/self_update_commit_spec.lua to keep each file well under Rex's config-load limit.
--
--   rex config check tests/self_update_commit_spec.lua
--   luajit tests/self_update_commit_spec.lua
--   lua5.4 tests/self_update_commit_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fixture = require("helpers.me_fixture")
local Fs = require("clutch.core.fs")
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
local tmp_root = "/tmp/clutch_rex_self_commit_test_" .. tostring(os.time()) .. "_" .. tostring(math.random(10000, 99999))
Fs.mkdir_p(tmp_root)
local fx = Fixture.new(tmp_root)
local real_me = Config.me

local up = fx.upstream("clutch.rex")

io.stderr:write("Running clutch.rex self-update commit pin tests in " .. _VERSION .. "...\n")

test("a commit pin applies to clutch.rex, and dropping it tracks the default branch", function()
  local opts = fx.options(Util.join(tmp_root, "pins"))
  local newest = up.commit("return 'newest'\n", "newest")
  local me_dir = fx.clone(up.url, Util.join(opts.root, "clutch.rex"), newest)
  Config.me = me_dir

  local function update_with(spec)
    clutch.setup({ spec }, opts)
    return clutch.update()
  end

  local upd = update_with({ up.url, commit = up.first:sub(1, 10) })
  assert_eq(#upd.failed, 0, Util.inspect(upd.failed))
  assert_eq(fx.head(me_dir), up.first)

  update_with({ up.url })
  assert_eq(fx.head(me_dir), newest, "back to tracking the default branch")
end)

Config.me = real_me
Fs.rm_rf(tmp_root)

io.stderr:write(string.format("\nResults: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  error("clutch.rex self-update pin test suite failed (" .. tostring(failed) .. " failure(s))", 0)
end
