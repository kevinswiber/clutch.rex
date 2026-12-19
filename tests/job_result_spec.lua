-- Polling must account for exactly one run without returning its private data.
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
local Process = require("clutch.core.process")
local Server = require("helpers.server")
local Util = require("clutch.core.util")
local T = require("helpers.build").new("result")
local eq, check = T.assert_eq, T.assert_true

local function setup(name)
  require("clutch").setup({}, T.options(Util.join(T.tmp, name)))
end

T.test("a later success cannot replace an earlier failure, even during pruning", function()
  setup("private")
  local one, two = "100-1", "101-2"
  assert(Job.write_run(one, {
    cmd = "revision",
    plugin = "null",
    action = "review",
    target = "update",
    state = "running",
    background = true,
    log = "SECRET",
    started_at = 10,
  }))
  Job.publish(one)
  assert(Job.write_run(two, { cmd = "check", state = "finished", ok = true, background = true, finished_at = 20 }))
  assert(Fs.write_file(Job.exit_path(two), "0\n"))
  Job.publish(two)
  eq(Job.last().id, two)
  local pending = Job.result(one)
  eq(pending.state, "running")
  eq(pending.ok, nil)
  eq(pending.terminal, false)
  assert(Job.write_run(one, {
    cmd = "revision",
    plugin = "null",
    action = "review",
    target = "update",
    state = "finished",
    background = true,
    ok = false,
    operation_ok = false,
    changed = false,
    reload = false,
    site = ("d"):rep(64),
    started_at = 10,
    finished_at = 30,
    log = "SECRET",
    config = "SECRET",
    summary = "SECRET",
    review = { body = "SECRET" },
    reload_error = "SECRET",
    reload_warnings = { "SECRET" },
    token = "SECRET",
    other = "SECRET",
  }))
  assert(Fs.write_file(Job.exit_path(one), "1\n"))
  local failed = Job.result(one)
  eq(failed.id, one)
  eq(failed.state, "finished")
  eq(failed.terminal, true)
  eq(failed.ok, false)
  eq(failed.exit_code, 1)
  eq(failed.operation_ok, false)
  eq(failed.reload, false)
  eq(failed.plugin, "null")
  eq(failed.site, ("d"):rep(64))
  check(not assert(Util.json_encode(failed)):find("SECRET"))
  eq(Job.result(two).ok, true)
  eq(Job.last().id, two)
  local keep = Job.KEEP_RUNS
  Job.KEEP_RUNS = 1
  Job.prune_runs(two)
  Job.KEEP_RUNS = keep
  eq(Job.result(one).state, "unavailable")
  eq(Job.result(two).id, two)
end)

T.test("an exit before completion cannot look like a successful operation or reload", function()
  setup("early")
  for _, state in ipairs({ "started", "running", "reloading" }) do
    local id = "early-" .. state
    assert(Job.write_run(id, {
      cmd = "update",
      state = state,
      started_at = os.time() - 120,
      background = true,
      ok = state == "reloading",
      operation_ok = state == "reloading" or nil,
      reload = state == "reloading" or nil,
    }))
    local pending = Job.result(id)
    eq(pending.ok, nil)
    eq(pending.terminal, false)
    if state == "started" then
      check(pending.unconfirmed)
    end
    assert(Fs.write_file(Job.exit_path(id), "0\r\n"))
    local early = Job.result(id)
    eq(early.state, "exited")
    eq(early.phase, state)
    eq(early.exit_code, 0)
    eq(early.terminal, true)
    eq(early.ok, false)
  end
end)

T.test("a poll can race the exit write and still verify the reload and launcher", function()
  setup("reload")
  local id = "reloaded"
  local status = {
    cmd = "build",
    state = "finished",
    ok = false,
    background = true,
    finished_at = 50,
    operation_ok = true,
    changed = true,
    reload = true,
    reloaded = false,
  }
  assert(Job.write_run(id, status))
  assert(Fs.write_file(Job.exit_path(id), "1\n"))
  local failed = Job.result(id)
  eq(failed.terminal, true)
  eq(failed.ok, false)
  eq(failed.operation_ok, true)
  eq(failed.changed, true)
  eq(failed.reloaded, false)
  eq(failed.exit_code, 1)

  status.ok, status.reloaded = true, true
  assert(Job.write_run(id, status))
  eq(Job.result(id).ok, false) -- the launcher still reports failure
  assert(Fs.write_file(Job.exit_path(id), "0\n"))
  local read, raced = Fs.read_all, false
  Fs.read_all = function(path, limit)
    if path == Job.exit_path(id) and not raced then
      raced = true
      return nil, "read 0 bytes of 2", false
    end
    return read(path, limit)
  end
  local result = Job.result(id)
  Fs.read_all = read
  check(raced)
  eq(result.id, id)
  eq(result.ok, true)
  eq(result.terminal, true)
  eq(result.reloaded, true)
  eq(result.exit_code, 0)
end)

T.test("require the matching status and complete launcher exit before reporting success", function()
  setup("finish")
  local id = "last"
  local status = { cmd = "update", state = "finished", ok = true, background = true, finished_at = 42 }
  assert(Job.write_run(id, status))
  Job.publish(id)
  eq(Job.result(id).ok, nil)
  for _, raw in ipairs({ "", " ", "0 unknown", "1", "0\n" }) do
    assert(Fs.write_file(Job.exit_path(id), raw))
    local result = Job.result(id)
    if raw == "0\n" then
      eq(result.ok, true)
      eq(result.terminal, true)
      eq(result.exit_code, 0)
    elseif raw == "1" then
      eq(result.ok, false)
      eq(result.terminal, true)
    else
      check(not result.ok)
    end
  end
  for _, invalid in ipairs({ "../x", "", ("x"):rep(65), 5, false }) do
    eq(Job.result(invalid).state, "invalid")
  end
  eq(Job.result("missing").state, "unavailable")
  status.id = "wrong"
  assert(Fs.write_file(Job.run_path(id), assert(Util.json_encode(status))))
  eq(Job.result(id).state, "unavailable")
  assert(Fs.write_file(Job.run_path(id), "{}"))
  eq(Job.result(id).state, "unavailable")
end)

local rex_bin, why_not = Server.find_rex()
if not rex_bin then
  io.stderr:write("  SKIP  scratch server: " .. why_not .. "\n")
else
  T.test("an agent can distinguish a failed review from a later check on a real Rex server", function()
    local opts = T.options(Util.join(T.tmp, "agent"), {
      actions = { enabled = true },
      security = { require_revision_approval = true },
    })
    local config = Util.join(opts.config_dir, "init.lua")
    local repo = T.make_repo("one", "sample")
    local spec = { { name = "null", url = repo.url, lazy = true, build = "echo private-argument" } }
    local by = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;"
    assert(
      Fs.write_file(
        config,
        ("package.path=%q..package.path\nrequire('clutch').setup(%s,%s)"):format(
          by,
          Util.inspect(spec),
          Util.inspect(opts)
        )
      )
    )
    Server.with({
      rex = rex_bin,
      config = config,
      base = Util.join(T.tmp, "srv"),
      env = { "REX_BIN_DIR=" .. Util.dirname(rex_bin), "GIT_ALLOW_PROTOCOL=file" },
    }, function(server)
      local function invoke(action, ...)
        local res = assert(server.exec({ "do", action, "--json", ... }, 20))
        check(res.ok, res.stderr .. res.stdout)
        local data = assert(Util.json_decode(res.stdout))
        return data.result or data
      end
      local function wait(job)
        check(job.started and job.id, Util.inspect(job))
        for _ = 1, 100 do
          local status = invoke("clutch_job", "id=" .. job.id)
          eq(status.id, job.id)
          check(status.log == nil and status.output == nil and status.summary == nil and status.review == nil)
          check(not assert(Util.json_encode(status)):find("private%-argument"))
          if status.terminal then
            eq(status.site, job.site)
            check(job.site and #job.site == 64)
            return status
          end
          Process.exec({ "sleep", "0.05" }, { timeout = 5 })
        end
        error("job did not finish")
      end
      local first = invoke("clutch_revision", "plugin=null", "action=review", "target=nonsense")
      local failed = wait(first)
      eq(failed.ok, false)
      eq(failed.exit_code, 1)
      eq(failed.action, "review")
      eq(failed.plugin, "null")
      local second = invoke("clutch_check", "plugin=null")
      local checked = wait(second)
      eq(checked.ok, true)
      eq(checked.exit_code, 0)
      eq(checked.selection, "named")
      eq(checked.plugin, "null")
      eq(invoke("clutch_job").id, second.id)
      eq(invoke("clutch_job", "id=" .. first.id).ok, false)
      eq(invoke("clutch_job", "job=" .. first.id).id, first.id)
      eq(invoke("clutch_job", "id=gone").state, "unavailable")
      eq(invoke("clutch_job", "id=null").state, "unavailable")
      local review = invoke("clutch_revision", "plugin=null", "action=review", "target=install")
      local done = wait(review)
      eq(done.ok, true)
      eq(done.target, "install")
      eq(done.action, "review")
      local last = invoke("clutch_job")
      eq(last.id, review.id)
      local decision = assert(last.output:match("token%s+(%x+)"))
      check(not assert(Util.json_encode(done)):find(decision, 1, true))
      check(not assert(Util.json_encode(done)):find(repo.url, 1, true))
      eq(invoke("clutch_job", "id=bad/path").state, "invalid")
      eq(invoke("clutch_job", "id=one", "job=two").state, "invalid")
    end)
  end)
end

T.finish()
