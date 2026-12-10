-- Build records are written before the work they guard: an install whose pending record can't
-- be saved doesn't move the checkout into place, and a rebuild at the same commit marks the
-- plugin unbuilt while the build runs.
--
--   tests/run.sh rex tests/build_record_spec.lua
--   luajit tests/build_record_spec.lua
--   lua5.4 tests/build_record_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("build_record")

io.stderr:write("Running clutch.rex build record tests in " .. _VERSION .. "...\n")

T.test("install doesn't move a checkout into place when its pending build record can't be saved", function()
  local repo = T.make_repo("uw", "uw")
  local opts = T.options(Util.join(T.tmp, "uw"))
  -- A directory where builds.json goes: reads find nothing and writes fail.
  Fs.mkdir_p(Util.join(opts.state_dir, "builds.json"))
  local builds = 0
  T.load({
    {
      url = repo.url,
      name = "uw",
      opts = {},
      build = function()
        builds = builds + 1
      end,
    },
  }, opts, { "uw" })
  local res = clutch.install()
  T.assert_eq(#res.installed, 0, Util.inspect(res))
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(res.failed[1].error:find("build record", 1, true), res.failed[1].error)
  T.assert_true(not Fs.exists(Config.plugins.uw.dir), "checkout not moved into place")
  T.assert_eq(builds, 0)
  for _, e in ipairs(Fs.list_dir(opts.root)) do
    T.assert_true(e.name:sub(1, 9) ~= ".staging-", "staging removed: " .. e.name)
  end
end)

T.test("a rebuild at the same commit marks the plugin unbuilt while the build runs", function()
  local repo = T.make_repo("rb", "rb")
  local opts = T.options(Util.join(T.tmp, "rb"))
  local seen
  T.load({
    {
      url = repo.url,
      name = "rb",
      opts = {},
      build = function()
        seen = T.records(opts).rb
      end,
    },
  }, opts, { "rb" })
  T.assert_eq(#clutch.install().failed, 0)
  T.assert_eq(T.records(opts).rb.ok, true)
  seen = nil
  local res = clutch.build({ plugins = { "rb" } })
  T.assert_eq(#res.built, 1, Util.inspect(res))
  T.assert_true(seen and seen.pending == true and seen.ok == false, Util.inspect(seen))
  T.assert_eq(T.records(opts).rb.ok, true)
end)

T.test("a build whose result can't be saved is reported as failed", function()
  local repo = T.make_repo("rw", "rw")
  local opts = T.options(Util.join(T.tmp, "rw"))
  local path = Util.join(opts.state_dir, "builds.json")
  local break_state = false
  T.load({
    {
      url = repo.url,
      name = "rw",
      opts = {},
      build = function()
        if break_state then
          -- The build itself succeeds, but the record written after it can't be.
          os.remove(path)
          Fs.mkdir_p(path)
        end
      end,
    },
  }, opts, { "rw" })
  T.assert_eq(#clutch.install().failed, 0)
  break_state = true
  local res = clutch.build({ plugins = { "rw" } })
  Fs.rm_rf(path)
  T.assert_eq(#res.built, 0, Util.inspect(res))
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(res.failed[1].error:find("build record", 1, true), res.failed[1].error)
end)

T.finish()
