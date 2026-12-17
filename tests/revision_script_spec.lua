-- Only an explicit foreground review may print the configured command.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir
  .. "/lua/?.lua;"
  .. root_dir
  .. "/lua/?/init.lua;"
  .. root_dir
  .. "/tests/?.lua;"
  .. package.path

local Fs = require("clutch.core.fs")
local Job = require("clutch.manage.job")
local Manage = require("clutch.manage")
local Script = require("clutch.script")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local T = require("helpers.revision").new("rev_script")
local eq, check = T.assert_eq, T.assert_true

local opts = T.options(T.tmp, { security = { require_revision_approval = true } })
local repo = T.make_repo("reviewed", "reviewed")
local tip = repo.commit("clutch.lua", "return { opts = { answer = 42 } }\n")
local secret = "BUILD_SECRET_ARGUMENT"
local spec = { { name = "reviewed", url = repo.url, build = { "tool", secret } } }
local config = Util.join(opts.config_dir, "init.lua")
assert(Fs.write_file(config, ('require("clutch").setup(%s, %s)'):format(Util.inspect(spec), Util.inspect(opts))))
TestGit.run(T.tmp, { "clone", "-q", repo.url, Util.join(opts.root, "reviewed") })

local function run(args)
  args.config, args.plugin, args.action, args.target = config, "reviewed", "review", "current"
  local output = {}
  local code = Script.main(args, {
    print = function(line)
      output[#output + 1] = line
    end,
    reload = function()
      error("Review must not reload")
    end,
  })
  return code, table.concat(output, "\n")
end

T.test("review reports hide arguments from JSON, background output and persisted summaries", function()
  assert(Script.load_config(config))
  local job = assert(Job.reserve())
  for i, args in ipairs({
    {},
    { show_build = true },
    { show_build = true, json = true },
    { show_build = true, job = job, job_state = opts.state_dir },
  }) do
    args.cmd = "revision"
    local code, out = run(args)
    eq(code, 0, out)
    check(out:find("answer", 1, true), out)
    check(out:find(tip, 1, true), out)
    eq(out:find(secret, 1, true) ~= nil, i == 2, out)
    local id = args.job or T.last_job().id
    local raw = assert(Fs.read_file(Job.run_path(id)))
    check(not raw:find(secret, 1, true))
    local status = assert(Job.run(id))
    eq(status.state, "finished")
    eq(status.changed, false)
    check(status.summary:find(tip, 1, true))
  end
end)

T.test("a revision request cannot fall through to a normal Update", function()
  local code = run({ cmd = "update" })
  eq(code, 2)
  eq(pcall(Manage.update, { action = "review", plugins = "reviewed" }), false)
end)

T.finish()
