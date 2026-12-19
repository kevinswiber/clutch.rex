-- Check that review, decision and install reach the same literal plugin in a real worker.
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
local Process = require("clutch.core.process")
local Server = require("helpers.server")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local T = require("helpers.build").new("decision")
local eq, check = T.assert_eq, T.assert_true

local rex_bin, why_not = Server.find_rex()
if not rex_bin then
  io.stderr:write("  SKIP  scratch server: " .. why_not .. "\n")
else
  T.test("a review token is scoped to the named plugin, including names Rex could coerce", function()
    local opts = T.options(Util.join(T.tmp, "root"), {
      actions = { enabled = true },
      security = { require_revision_approval = true },
    })
    local config = Util.join(opts.config_dir, "init.lua")
    local one, two = T.make_repo("one", "sample"), T.make_repo("two", "other")
    local spec = {
      { name = "null", url = one.url, lazy = true, build = "echo private-argument >> ok.txt" },
      { name = "1e3", url = two.url, lazy = true },
    }
    spec[#spec + 1] = { name = "missing", url = T.make_repo("third", "extra").url, lazy = true }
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
      local function run(code, action, name, ...)
        local res = assert(server.exec({ "do", action, "--json", "plugin=" .. name, ... }, 20))
        check(res.ok, res.stderr .. res.stdout)
        local data = assert(Util.json_decode(res.stdout))
        local job = data.result or data
        check(job.started and job.id, res.stdout)
        local exit = Util.join(opts.state_dir, "jobs", "runs", job.id, "exit")
        for _ = 1, 300 do
          if Fs.fast_file_exists(exit) then
            break
          end
          Process.exec({ "sleep", "0.05" }, { timeout = 5 })
        end
        local log = assert(Fs.read_file(job.log))
        eq(tonumber(Fs.read_file(exit) or ""), code, log)
        return log
      end
      local dir = Util.join(opts.root, "null")
      local log = run(0, "clutch_revision", "null", "action=review", "target=install")
      check(log:find(one.head(), 1, true), log)
      check(not log:find("private-argument", 1, true), log)
      local token = assert(log:match("token%s+(%x+)"), log)
      eq(#token, 64)
      check(not Fs.present(dir))
      run(1, "clutch_revision", "1e3", "action=approve", "token=" .. token)
      run(0, "clutch_revision", "null", "action=approve", "token=" .. token)
      check(not Fs.present(dir))
      run(0, "clutch_install", "null", "reload=false")
      eq(TestGit.run(dir, { "rev-parse", "HEAD" }), one.head())
      eq(Util.trim(assert(Fs.read_file(Util.join(dir, "ok.txt")))), "private-argument")
      check(not Fs.present(Util.join(opts.root, "1e3")))
      local same = run(0, "clutch_revision", "null", "action=review", "target=update")
      check(same:find("Up to date · Already approved · Build succeeded", 1, true), same)
      check(not same:find("token", 1, true) and not same:find("private-argument", 1, true), same)

      -- An accidental update of every plugin would try this checkout too.
      local other = Util.join(opts.root, "1e3")
      TestGit.run(T.tmp, { "clone", "-q", two.url, other })
      local before = two.head()
      check(two.commit("another", "newer") ~= before)
      -- Approve with a case variant and use it in a real detached Update.
      local next_head = one.commit("candidate", "new")
      local review = run(0, "clutch_revision", "Null", "action=review", "target=update")
      local next_token = assert(review:match("token%s+(%x+)"), review)
      run(0, "clutch_revision", "Null", "action=approve", "token=" .. next_token)
      local mixed = run(1, "clutch_update", "Null,typo.rex", "reload=false")
      check(mixed:find("typo.rex", 1, true), mixed)
      check(TestGit.run(dir, { "rev-parse", "HEAD" }) ~= next_head)
      eq(TestGit.run(other, { "rev-parse", "HEAD" }), before)
      assert(os.remove(Util.join(dir, "ok.txt")))
      run(0, "clutch_update", "Null,NULL", "reload=false")
      eq(TestGit.run(dir, { "rev-parse", "HEAD" }), next_head)
      eq(Util.json_decode(assert(Fs.read_file(opts.lockfile))).null.commit, next_head)
      eq(Util.trim(assert(Fs.read_file(Util.join(dir, "ok.txt")))), "private-argument")
      eq(TestGit.run(other, { "rev-parse", "HEAD" }), before)

      -- Two installed checkouts awaiting review. Use the real rex.invoke
      -- connection, detached workers and reloads. Supply only the terminal
      -- input and ownership check that ordinarily need a desktop app.
      run(0, "clutch_revision", "null", "action=revoke")
      assert(os.remove(Util.join(dir, "ok.txt")))
      local driver = Util.join(T.tmp, "review.lua")
      local source = [=[
        local job = assert(rex.invoke("clutch_revision", {plugin = "null", action = "review", target = "current"}))
        assert(job.started and job.review_site, "missing review")
        local input, output, clock = {"a","approve","n","s","n","a","approve","2","B","q"}, {}, 0
        local rc = require("clutch.script").main({
          cmd = "review", pane = true, job = job.id, job_state = rex.args.state,
          plugin = "Null", review = "current", site = job.review_site,
          instance = assert(rex.call("server.status")).instance_id,
        }, {review = {
          clock = function() return clock end,
          wait = function() clock = clock + 1; return table.remove(input,1) end,
          owns = function() return true end,
          focus = function() end,
          size = function() return 120, 35 end,
          write = function(s) output[#output+1] = s end,
        }})
        local text = table.concat(output)
        assert(rc == 0 and #input == 0, text)
        for _, expected in ipairs({"[a] Approve", "Build required", "[B] Build null", "Ready on demand",
            "Review next · 1e3", "Skipped this review", "[n] Review install · missing",
            "1 to review · 1 approved to apply · 1 to build", "Recheck Install · missing"}) do
          assert(text:find(expected, 1, true), text)
        end
        assert(not text:find("private-argument", 1, true))
        assert(not text:find("token", 1, true))
      ]=]
      assert(Fs.write_file(driver, ("package.path=%q..package.path\n"):format(by) .. source))
      local result = assert(server.exec({ "do", driver, "state=" .. opts.state_dir }, 45))
      check(result.ok, result.stderr .. result.stdout)
      check(not Fs.present(Util.join(opts.root, "missing")), "Navigation and approval must leave Install separate")
      eq(Util.trim(assert(Fs.read_file(Util.join(dir, "ok.txt")))), "private-argument")
    end)
  end)
end
T.finish()
