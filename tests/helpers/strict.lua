-- Shared harness and fixtures for the strict_lockfile suites (tests/strict_*_spec.lua).
--
-- Usage (after the suite has put `<root>/lua` and `<root>/tests` on package.path):
--
--   local T = require("helpers.strict").new("strict_load")  -- temp dir /tmp/clutch_rex_..._test_...
--   T.test("name", function() ... end)
--   T.finish()                                               -- prints results, raises on failure
--
-- In a suite run as a config load (`rex config check`, or LuaJIT and Lua 5.4), a require() made
-- synchronously by the suite's main chunk counts as the config load, as it does for a real
-- config. `T.at_runtime` runs code off that chunk's stack, the way Rex runs an action or event
-- callback after the config load. In a suite run with `rex do`, nothing is the config load.

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Process = require("clutch.core.process")
local Util = require("clutch.core.util")
local TestGit = require("helpers.git")
local Tmp = require("helpers.tmp")
local clutch = require("clutch")

---@diagnostic disable-next-line: deprecated -- Lua 5.1 has only `unpack`
local unpack = table.unpack or unpack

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
  T.tmp = Tmp.root(label)
  Fs.mkdir_p(T.tmp)
  TestGit.setup(T.tmp)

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

  --- `pcall(fn, ...)` the way Rex runs a callback after the config load: not from the config's
  --- main chunk. It runs in a coroutine, which has its own stack.
  function T.at_runtime(fn, ...)
    local args = { n = select("#", ...), ... }
    local res
    coroutine.wrap(function()
      res = { n = 0 }
      local function keep(...)
        res = { n = select("#", ...), ... }
      end
      keep(pcall(fn, unpack(args, 1, args.n)))
    end)()
    return unpack(res, 1, res.n)
  end

  --- The git subcommands clutch.rex starts while `fn` runs.
  function T.git_calls(fn)
    local calls = {}
    local orig = Process.exec
    Process.exec = function(argv, opts)
      if type(argv) == "table" then
        for _, a in ipairs(argv) do
          if
            a == "status"
            or a == "ls-files"
            or a == "log"
            or a == "rev-parse"
            or a == "ls-tree"
            or a == "cat-file"
          then
            calls[#calls + 1] = a
            break
          end
        end
      end
      return orig(argv, opts)
    end
    local ok, err = pcall(fn)
    Process.exec = orig
    if not ok then
      error(err, 0)
    end
    return calls
  end

  --- An installed, locked plugin `name` with modules `<name>_main` and `<name>_main.extra`, plus
  --- `opts.files` (path -> content) and `opts.links` (path -> symlink target) in its commit.
  --- Returns its directory, a function that runs setup with strict_lockfile (forgetting its
  --- modules first), and the main module name.
  ---@param name string
  ---@param opts? {lazy?: boolean, init?: string, files?: table<string, string>, links?: table<string, string>, extra_specs?: table[]}
  function T.fixture(name, opts)
    opts = opts or {}
    local base = Util.join(T.tmp, name)
    local work = Util.join(base, "remote")
    local main = name .. "_main"
    Fs.mkdir_p(Util.join(work, "lua", main))
    Fs.write_file(Util.join(work, "lua", main, "init.lua"), opts.init or "return { setup = function() end }\n")
    Fs.write_file(Util.join(work, "lua", main, "extra.lua"), "return { v = 1 }\n")
    for rel, content in pairs(opts.files or {}) do
      local path = Util.join(work, rel)
      Fs.mkdir_p(path:match("^(.*)/[^/]+$"))
      Fs.write_file(path, content)
    end
    TestGit.run(work, { "init", "-q", "-b", "main" })
    TestGit.run(work, { "add", "-A" })
    for rel, target in pairs(opts.links or {}) do
      TestGit.stage_link(work, rel, target)
    end
    TestGit.run(work, { "commit", "-q", "-m", "init" })
    local spec = { { url = "file://" .. work, name = name, main = main, lazy = opts.lazy == true } }
    for _, extra in ipairs(opts.extra_specs or {}) do
      spec[#spec + 1] = extra
    end
    -- Only the checkout and its pin matter here. Running the installer, build
    -- tracking and shell sync inside each config check consumes its time budget.
    local options = T.options(base)
    local dir = Util.join(options.root, name)
    TestGit.run(base, { "clone", "-q", spec[1].url, dir })
    local sha = TestGit.run(dir, { "rev-parse", "HEAD" })
    assert(
      Fs.write_file(
        options.lockfile,
        assert(Util.json_encode({ [name] = { url = spec[1].url, commit = sha, branch = "main" } }))
      )
    )
    local strict = T.options(base, { security = { strict_lockfile = true } })
    local function load()
      for k in pairs(package.loaded) do
        if k == main or k:sub(1, #main + 1) == main .. "." then
          package.loaded[k] = nil
        end
      end
      clutch.setup(spec, strict)
    end
    return dir, load, main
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
