-- Recovery after an interrupted forced update that added more files than one command line can
-- name: taking them back is batched by count and by bytes, so it never exceeds the system's
-- argument limit (1 MiB on macOS), and the plugin recovers on its own.
--
--   tests/run.sh rex tests/force_many_spec.lua
--   luajit tests/force_many_spec.lua
--   lua5.4 tests/force_many_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local T = require("helpers.build").new("force_many")
local F = require("helpers.force").new(T)

io.stderr:write("Running clutch.rex force many-files tests in " .. _VERSION .. "...\n")

T.test("recovery takes back more files than fit on one command line", function()
  local name = "mf"
  local repo, dir = F.installed(name)
  local before = Git.head_commit(dir)
  -- 1,600 tiny files with ~800-byte paths: well over 1 MiB of `--cacheinfo` arguments.
  local deep = Util.join("d", ("'"):rep(200), ("'"):rep(190) .. "b", ("c"):rep(200))
  Fs.mkdir_p(Util.join(repo.work, deep))
  local count = 1600
  for i = 1, count do
    local f = assert(io.open(Util.join(repo.work, deep, ("f%05d"):format(i) .. ("x"):rep(190)), "wb"))
    f:write("x\n")
    f:close()
  end
  TestGit.run(repo.work, { "add", "-A" })
  TestGit.run(repo.work, { "commit", "-q", "-m", "many" })
  local target = repo.head()
  Fs.write_file(Util.join(dir, "lua", name, "init.lua"), "return 'edit'\n")
  F.interrupted_update(dir)
  local largest = 0
  F.patched(Git, "exec", function(exec)
    return function(args, ...)
      if args[3] == "--cacheinfo" then
        local size = 0
        for _, arg in ipairs(args) do
          local _, quotes = arg:gsub("'", "")
          size = size + #arg + 3 * quotes + 3
        end
        largest = math.max(largest, size)
      end
      return exec(args, ...)
    end
  end, function()
    F.assert_recovers(dir, before, target, name, before)
  end)
  T.assert_true(largest > 0 and largest < 100 * 1024, "quoted command bytes: " .. largest)
end)

T.finish()
