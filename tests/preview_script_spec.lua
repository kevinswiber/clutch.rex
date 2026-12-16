-- Exercise the worker in process. Its printed output goes to the job log when detached,
-- and even foreground checks leave a status file for Last Background Run.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Builds = require("clutch.manage.builds")
local Fs = require("clutch.core.fs")
local Job = require("clutch.manage.job")
local Manage = require("clutch.manage")
local Script = require("clutch.script")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local T = require("helpers.build").new("preview_script")
local eq, check = T.assert_eq, T.assert_true

local opts = T.options(T.tmp)
local repo = T.make_repo("example", "example")
local installed = repo.commit("build.sh", "echo installed-script\n")
local dir = Util.join(opts.root, "example")
TestGit.run(T.tmp, { "clone", "-q", repo.url, dir })
local target = repo.commit("build.sh", "echo proposed-script\n")
local secret, prior = "PRIVATE_BUILD_ARGUMENT", "PRIVATE_PAST_FAILURE"
local build = { "sh", "build.sh", secret }
local spec = { { name = "example", url = repo.url, build = build } }
local config = Util.join(opts.config_dir, "init.lua")
assert(Fs.write_file(config, ('require("clutch").setup(%s, %s)'):format(Util.inspect(spec), Util.inspect(opts))))
local record = { commit = installed, build = Builds.fingerprint(build), ok = false, error = prior .. " " .. secret }
local builds = assert(Util.json_encode({ example = record }))
local builds_path = Util.join(opts.state_dir, "builds.json")
assert(Fs.write_file(builds_path, builds))

local function run(args)
  args.config, args.plugin, args.preview = config, "example", true
  local output = {}
  local code = Script.main(args, {
    print = function(line)
      output[#output + 1] = line
    end,
    reload = function()
      error("a preview must never reload")
    end,
  })
  return code, table.concat(output, "\n")
end

local function preview(args, reveal)
  args.cmd = "check"
  local code, text = run(args)
  eq(code, 0, text)
  check(not text:find(prior, 1, true), "printed the previous build error")
  eq(text:find(secret, 1, true) ~= nil, reveal == true, "configured argument in printed output")
  local id = args.job or T.last_job().id
  local raw = assert(Fs.read_file(Job.run_path(id)))
  check(not raw:find(secret, 1, true) and not raw:find(prior, 1, true), "leaked into status.json")
  local status = assert(Job.run(id))
  eq(status.state, "finished")
  eq(status.changed, false)
  check(status.summary:find(target, 1, true), "missing target in the saved preview")
  eq(Fs.read_file(builds_path), builds, "the previous build record must stay intact")
  return text
end

T.test("a preview shows both commits and the changed script without the configured argument", function()
  local text = preview({})
  for _, value in ipairs({ installed, target, "build.sh", "echo installed-script", "echo proposed-script" }) do
    check(text:find(value, 1, true), "missing " .. value)
  end
end)

T.test("explicit foreground text shows the configured argument without saving it", function()
  preview({ show_build = true }, true)
end)

T.test("JSON never includes the configured argument even with show_build", function()
  local json = preview({ show_build = true, json = true })
  eq(assert(Util.json_decode(json)).ok, true)
  check(json:find(target, 1, true), "missing target in JSON")
end)

T.test("a worker with a reserved job id never prints the configured argument", function()
  assert(Script.load_config(config))
  local id = assert(Job.reserve())
  local text = preview({ show_build = true, job = id, job_state = opts.state_dir })
  check(text:find("echo proposed-script", 1, true), "the job log still needs the diff")
  eq(TestGit.run(dir, { "rev-parse", "HEAD" }), installed)
end)

T.test("preview on Update is a usage error before any update starts", function()
  local saved, called = Manage.update, false
  Manage.update = function()
    called = true
    return {}
  end
  local ok, code = pcall(run, { cmd = "update" })
  Manage.update = saved
  check(ok, code)
  eq(called, false)
  eq(code, 2)
end)

T.test("the worker receives the exact plugin name even when Rex would interpret it as a number", function()
  local other = T.make_repo("other", "other")
  local names = { { name = "1e3", url = repo.url }, { name = "1000", url = other.url } }
  for _, p in ipairs(names) do
    TestGit.run(T.tmp, { "clone", "-q", p.url, Util.join(opts.root, p.name) })
  end
  local path = Util.join(opts.config_dir, "numbers.lua")
  assert(Fs.write_file(path, ('require("clutch").setup(%s, %s)'):format(Util.inspect(names), Util.inspect(opts))))
  assert(Script.load_config(path))
  check(T.Config.plugins["1e3"] and T.Config.plugins["1000"], "expected two separate plugins")
  local id = assert(Job.reserve())
  local argv = Job.script_argv("rex", "check", { job = id, job_state = opts.state_dir, plugin = "1e3", preview = true })
  eq(argv[#argv - 1], "--args")
  local args = assert(Util.json_decode(argv[#argv]))
  eq(args.plugin, "1e3")
  eq(args.config, path)
  eq(args.job_state, opts.state_dir)
  local code = Script.main(args, { print = function() end })
  local status = assert(Job.run(id))
  eq(code, 0, status.summary)
  check(status.summary:find("1e3 on ", 1, true), status.summary)
  check(not status.summary:find("1000 on ", 1, true))
end)

T.finish()
