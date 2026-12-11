local Config = require("clutch.core.config")
local Oplock = require("clutch.manage.oplock")
local Process = require("clutch.core.process")
local Progress = require("clutch.manage.progress")
local Util = require("clutch.core.util")

---@class ClutchManageRunner
local M = {}

---@class ClutchRunnerJob
---@field name string
---@field argv string[]
---@field cwd? string
---@field env? table<string, string|false>
---@field timeout? number
---@field on_before? fun(job: ClutchRunnerJob)
---@field on_after? fun(job: ClutchRunnerJob, res: ClutchProcessResult?, err: string?)

---@class ClutchRunnerResult
---@field name string
---@field ok boolean
---@field result? ClutchProcessResult
---@field error? string
---@field elapsed_ms number

--- Execute a list of process jobs in parallel batches up to `concurrency` using `Process.start`.
--- With `verb` ("fetching"), reports how many are running and each one that finishes
--- (`Progress.emit`).
---@param jobs ClutchRunnerJob[]
---@param opts? {concurrency?: integer, verb?: string}
---@return table<string, ClutchRunnerResult>
function M.run_parallel(jobs, opts)
  local concurrency = (opts and opts.concurrency) or Config.options.concurrency or 8
  if concurrency < 1 then
    concurrency = 1
  end

  local results = {}
  local index = 1
  local total = #jobs
  local verb = opts and opts.verb
  local done = 0
  if verb and total > 0 then
    Progress.emit(verb, total == 1 and jobs[1].name or Progress.plugins(total))
  end

  while index <= total do
    local batch = {}
    local limit = math.min(total, index + concurrency - 1)
    for i = index, limit do
      local job = jobs[i]
      -- Jobs change checkouts (clone, fetch, checkout): only while we hold the lock.
      Oplock.ensure()
      if type(job.on_before) == "function" then
        job.on_before(job)
      end
      local t0 = Util.now_ms()
      local handle, serr = Process.start(job.argv, {
        cwd = job.cwd,
        env = job.env,
        timeout = job.timeout or Config.options.git.timeout or 120,
      })
      batch[#batch + 1] = {
        job = job,
        handle = handle,
        start_err = serr,
        start_ms = t0,
      }
    end

    for _, item in ipairs(batch) do
      local job = item.job
      local res, err
      if item.handle then
        res, err = item.handle:wait(job.timeout or Config.options.git.timeout or 120)
      else
        err = item.start_err or "Failed to start process"
      end
      local ok = res ~= nil and res.ok == true
      if not ok and not err then
        err = res and Util.trim(res.stderr) ~= "" and Util.trim(res.stderr)
          or ("Command exited with code " .. tostring(res and res.code or -1))
      end
      local elapsed = math.max(0, Util.now_ms() - item.start_ms)
      if type(job.on_after) == "function" then
        job.on_after(job, res, ok and nil or err)
      end
      results[job.name] = {
        name = job.name,
        ok = ok,
        result = res,
        error = ok and nil or err,
        elapsed_ms = elapsed,
      }
      done = done + 1
      if verb and total > 1 then
        Progress.emit(verb, ("%d of %d done"):format(done, total))
      end
    end

    index = limit + 1
  end

  return results
end

return M
