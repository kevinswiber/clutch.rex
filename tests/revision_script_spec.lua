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
local Review = require("clutch.review")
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
    if args.job then
      local request = { job = id, review = "current", plugin = args.plugin, site = Manage.status().review_site }
      local review = assert(Review.decode(status, request))
      eq(review.preview.target, tip)
      check(status.summary:find(review.token, 1, true))
      local original = status.review.body
      status.review.body = original:gsub("answer", "danger")
      eq(Review.decode(status, request), nil, "modified excerpt")
      status.review.body = original
      status.id, request.job = "another-job", "another-job"
      eq(Review.decode(status, request), nil, "copied result")
      status.id, request.job = id, id
      request.site = "another-installation"
      eq(Review.decode(status, request), nil)
    end
  end
end)

T.test("an explicit selection and a missing build step remain visible", function()
  local cfg = Util.join(opts.config_dir, "build.lua")
  assert(
    Fs.write_file(
      cfg,
      ('require("clutch").setup(%s, %s)'):format(
        Util.inspect({ { name = "reviewed", url = repo.url } }),
        Util.inspect(opts)
      )
    )
  )
  eq(Script.main({ cmd = "build", config = cfg, plugin = "reviewed" }, { print = function() end }), 0)
  local job = T.last_job()
  eq(job.selection, "named")
  eq(job.plugin, "reviewed")
  check(job.summary:find("Named build · reviewed", 1, true))
  check(job.summary:find("reviewed · no build step", 1, true), job.summary)
  eq(Script.main({ cmd = "build", config = cfg }, { print = function() end }), 0)
  eq(T.last_job().selection, "all")
  check(T.last_job().summary:find("Pending builds across all plugins", 1, true))
end)

T.test("a revision request cannot fall through to a normal Update", function()
  local code = run({ cmd = "update" })
  eq(code, 2)
  eq(pcall(Manage.update, { action = "review", plugins = "reviewed" }), false)
  eq(pcall(Manage.update, { grant = "stale", plugins = "reviewed" }), false)
end)

T.finish()
