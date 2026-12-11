-- Shared harness and plugin repo fixtures, first written for the build tracking suites and now
-- used by most tests/*_spec.lua files.
--
-- Usage (after the suite has put `<root>/lua` and `<root>/tests` on package.path):
--
--   local T = require("helpers.build").new("build")   -- temp dir /tmp/clutch_rex_build_...
--   T.test("name", function() ... end)
--   T.finish()                                        -- prints results, raises on failure

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Util = require("clutch.core.util")
local TestGit = require("helpers.git")
local clutch = require("clutch")

local M = {}

---@param label string
function M.new(label)
  local T = { passed = 0, failed = 0 }

  function T.assert_eq(actual, expected, msg)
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

  function T.assert_true(val, msg)
    if not val then
      error(msg or "Expected truthy value", 2)
    end
  end

  function T.test(name, fn)
    local ok, err = xpcall(fn, function(e)
      return debug.traceback(tostring(e), 2)
    end)
    if ok then
      T.passed = T.passed + 1
      io.stderr:write("  PASS  " .. name .. "\n")
    else
      T.failed = T.failed + 1
      io.stderr:write("  FAIL  " .. name .. "\n" .. tostring(err) .. "\n")
    end
  end

  math.randomseed(os.time() + math.floor((os.clock() * 1000000) % 1000000))
  T.tmp = ("/tmp/clutch_rex_%s_test_%d_%d"):format(label, os.time(), math.random(10000, 99999))
  Fs.mkdir_p(T.tmp)
  TestGit.setup(T.tmp)

  --- A one-commit plugin repo whose `setup()` sets `_G.__<module>`.
  function T.make_repo(name, module)
    local work = Util.join(T.tmp, "remote_" .. name)
    Fs.mkdir_p(Util.join(work, "lua", module))
    Fs.write_file(
      Util.join(work, "lua", module, "init.lua"),
      "local M = {}\nfunction M.setup(opts) _G.__" .. module .. " = true end\nreturn M\n"
    )
    TestGit.run(work, { "init", "-q", "-b", "main" })
    TestGit.run(work, { "add", "-A" })
    TestGit.run(work, { "commit", "-q", "-m", "init" })
    return {
      work = work,
      url = "file://" .. work,
      head = function()
        return TestGit.run(work, { "rev-parse", "HEAD" })
      end,
      --- Commit `content` to `rel`, or delete `rel` when content is nil.
      commit = function(rel, content)
        if content then
          Fs.write_file(Util.join(work, rel), content)
        else
          os.remove(Util.join(work, rel))
        end
        TestGit.run(work, { "add", "-A" })
        TestGit.run(work, { "commit", "-q", "-m", "change " .. rel })
        return TestGit.run(work, { "rev-parse", "HEAD" })
      end,
    }
  end

  --- setup() options with every path under `base`.
  function T.options(base, extra)
    local o = {
      root = Util.join(base, "data"),
      config_dir = Util.join(base, "config"),
      lockfile = Util.join(base, "config", "clutch-lock.json"),
      state_dir = Util.join(base, "state"),
      git = { filter = false },
      actions = { enabled = false },
      install = { missing = false },
    }
    for k, v in pairs(extra or {}) do
      o[k] = v
    end
    return o
  end

  --- Run setup() as a config load would, forgetting modules and flags from earlier loads.
  function T.load(spec, opts, modules)
    for _, m in ipairs(modules) do
      package.loaded[m] = nil
      _G["__" .. m] = nil
    end
    clutch.setup(spec, opts)
  end

  function T.status_of(name)
    for _, p in ipairs(clutch.status().plugins) do
      if p.name == name then
        return p
      end
    end
  end

  --- The status of the most recent background run. A missing status fails the test, as indexing
  --- nil would.
  ---@return table<string, any>
  function T.last_job()
    local last = require("clutch.manage.job").last()
    assert(last, "no background run status")
    return last
  end

  --- The decoded builds.json.
  function T.records(opts)
    return Util.json_decode(Fs.read_file(Util.join(opts.state_dir, "builds.json")) or "{}") or {}
  end

  function T.finish()
    if T.failed == 0 then
      Fs.rm_rf(T.tmp)
    else
      io.stderr:write("Kept fixtures for inspection: " .. T.tmp .. "\n")
    end
    io.stderr:write(string.format("\nResults: %d passed, %d failed\n", T.passed, T.failed))
    if T.failed > 0 then
      error("clutch.rex " .. label .. " suite failed (" .. tostring(T.failed) .. " failure(s))", 0)
    end
  end

  T.Config = Config
  return T
end

return M
