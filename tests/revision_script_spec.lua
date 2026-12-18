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
  args.config, args.plugin, args.action, args.target = config, "reviewed", "review", args.target or "current"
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
    check(status.summary:find("build type Command with arguments", 1, true), status.summary)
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

T.test("an unchanged approved update preserves a pending review and reports the actual build state", function()
  local Approval = require("clutch.manage.approval")
  local Builds = require("clutch.manage.builds")
  assert(Script.load_config(config))
  local function check_update()
    local id = assert(Job.reserve())
    local code, text = run({ cmd = "revision", target = "update", job = id, job_state = opts.state_dir })
    eq(code, 0, text)
    check(not text:find(secret, 1, true))
    return assert(Job.run(id)), text
  end
  local first = check_update()
  local p = require("clutch.core.config").plugins.reviewed
  local request = { job = first.id, review = "update", plugin = p.name, site = Manage.status().review_site }
  local review = assert(Review.decode(first, request))
  check(review.preview.from_empty and review.preview.changes[1])
  check(Manage.revision({ plugin = p.name, action = "approve", token = review.token }).saved)
  local pending = T.decide(p, "review", nil, "current")
  check(pending.preview.from_empty and pending.token)
  local disk = assert(Fs.read_file(Approval.path(p)))
  local _, waiting = check_update()
  check(waiting:find("Build required", 1, true) and not waiting:find("Build succeeded", 1, true), waiting)
  local build = { ok = true, approval = review.grant, commit = tip }
  assert(Fs.write_file(Builds.path(), assert(Util.json_encode({ reviewed = build }))))
  local result, text = check_update()
  request.job = result.id
  local same = assert(Review.decode(result, request))
  check(same.preview.up_to_date)
  eq(same.token, nil)
  eq(Approval.pending(p, result.review.token), nil, "the display checksum cannot approve a revision")
  eq(#same.preview.changes, 0)
  check(text:find("Up to date · Already approved · Build succeeded", 1, true), text)
  for _, absent in ipairs({ "token", "Approve or Skip", "proposed", "empty tree", "answer" }) do
    check(not text:find(absent, 1, true), text)
  end
  eq(result.changed, false)
  eq(Fs.read_file(Approval.path(p)), disk)
  T.decide(p, "skip", pending.token)
  for _, record in ipairs({
    { ok = true, approval = ("0"):rep(64), commit = tip },
    { ok = false, approval = review.grant, commit = tip, error = secret },
  }) do
    assert(Fs.write_file(Builds.path(), assert(Util.json_encode({ reviewed = record }))))
    local _, mismatch = check_update()
    check(mismatch:find("Build required", 1, true) and not mismatch:find("Build succeeded", 1, true), mismatch)
  end
  assert(Fs.write_file(Builds.path(), "{"))
  local _, unknown = check_update()
  check(unknown:find("Build status unavailable", 1, true) and not unknown:find("Build succeeded", 1, true), unknown)
  assert(os.remove(Builds.path()))
  p = require("clutch.core.config").plugins.reviewed
  p.build = { "tool", "changed" }
  local changed = T.decide(p, "review", nil, "update")
  check(changed.token and changed.preview.from_empty and changed.preview.changes[1])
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
