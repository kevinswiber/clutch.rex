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
      { name = "null", url = one.url, lazy = true, build = "echo private-argument > ok.txt" },
      { name = "1e3", url = two.url, lazy = true },
    }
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
    end)
  end)
end
T.finish()
