-- The supervised agent guide exercised against one disposable Rex server.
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
local Server = require("helpers.server")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local T = require("helpers.build").new("agent")
local eq, check = T.assert_eq, T.assert_true

local function plugin(status, name)
  for _, p in ipairs(status.plugins) do
    if p.name == name then
      return p
    end
  end
  error("no such plugin")
end

local rex_bin, why_not = Server.find_rex()
if not rex_bin then
  io.stderr:write("  SKIP  scratch server: " .. why_not .. "\n")
else
  T.test("inspect, hand off, then verify a literal name, moving target and failed build", function()
    local root = require("helpers.host").root(root_dir)
    local opts = T.options(Util.join(T.tmp, "local"), {
      actions = { enabled = true },
      security = { require_revision_approval = true },
    })
    local config = Util.join(opts.config_dir, "init.lua")
    local one, two = T.make_repo("one", "sample"), T.make_repo("two", "other")
    local initial = one.commit("build.sh", "echo built > marker.txt\n")
    local other = two.head()
    local spec = {
      { name = "null", url = one.url, lazy = false, build = { "sh", "build.sh" } },
      { name = "1e3", url = two.url, lazy = true },
    }
    local by = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;"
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
    local dir = Util.join(opts.root, "1e3")
    Fs.mkdir_p(opts.root)
    TestGit.run(T.tmp, { "clone", "-q", two.url, dir })
    Server.with({
      rex = rex_bin,
      base = Util.join(T.tmp, "srv"),
      config = config,
      env = { "REX_BIN_DIR=" .. Util.dirname(rex_bin), "GIT_ALLOW_PROTOCOL=file" },
    }, function(server)
      local function live()
        local res = assert(server.exec({ "do", "clutch_status", "--json" }, 20))
        check(res.ok)
        local data = assert(Util.json_decode(res.stdout))
        return data.result or data
      end
      local function script(args, failed)
        args.json, args.config = true, config
        local res = assert(
          server.exec({ "do", Util.join(root, "bin", "clutch.lua"), "--args", assert(Util.json_encode(args)) }, 45)
        )
        -- Do not print the report, even if an assertion fails.
        eq(res.code, failed and 1 or 0, args.cmd)
        local data = assert(Util.json_decode(res.stdout))
        eq(data.cmd, args.cmd)
        eq(data.root, opts.root)
        eq(data.ok, not failed)
        return data.result, data
      end
      local state = live()
      local site = assert(state.review_site)
      eq(plugin(state, "null").url, one.url)
      eq(script({ cmd = "status" }).review_site, site)
      local function review(target)
        local report = script({ cmd = "revision", action = "review", target = target, plugin = "null", site = site })
        eq(report.preview.name, "null")
        eq(report.preview.source, one.url)
        return report
      end
      -- The fixture plays the human role only for its own disposable sources.
      local function decision(report, action, failed)
        return script(
          { cmd = "revision", action = action, plugin = "null", token = assert(report.token), site = site },
          failed
        )
      end
      local first = review("install")
      eq(first.preview.target, initial)
      check(decision(first, "approve").saved)
      local _, installed = script({ cmd = "install", plugin = "null" })
      check(installed.reload.reloaded)
      local active = plugin(live(), "null")
      eq(active.full_commit, initial)
      check(active.loaded and active.build.ok and not active.needs_build)

      local pending = review("current")
      -- The ordinary preview reports equality even for an unapproved checkout.
      for name, commit in pairs({ ["null"] = initial, ["1e3"] = other }) do
        local unchanged = script({ cmd = "check", plugin = name, preview = true })
        eq(unchanged.preview.current, commit)
        eq(unchanged.preview.target, commit)
        eq(unchanged.preview.up_to_date, nil)
        eq(unchanged.up_to_date[1], name)
      end
      local before = live()
      eq(plugin(before, "null").revision_hold, nil)
      check(plugin(before, "1e3").revision_hold)
      -- An action acknowledges launch. The watcher follows this exact ID.
      local scope = assert(Util.json_encode({ plugin = "null", preview = true }))
      local launch = assert(server.exec({ "do", "clutch_check", "--args", scope, "--json" }, 20))
      check(launch.ok)
      local reply = assert(Util.json_decode(launch.stdout))
      local job = reply.result or reply
      check(job.started and job.id)
      local watch = assert(Util.json_encode({ cmd = "watch", job = job.id, config = config }))
      local watched = assert(server.exec({ "do", Util.join(root, "bin", "clutch.lua"), "--args", watch }, 45))
      eq(watched.code, 0) -- Its output is private and never parsed.

      local same = review("update")
      check(same.preview.up_to_date)
      eq(same.token, nil)
      local other_new = two.commit("unrelated", "stay here")
      local proposed = one.commit("candidate", "pending")
      local preview = script({ cmd = "check", plugin = "null", preview = true }).preview
      eq(preview.current, initial)
      eq(preview.target, proposed)
      eq(preview.name, "null")
      eq(script({ cmd = "check", plugin = "1e3", preview = true }).preview.target, other_new)
      check(decision(pending, "skip").saved, "Preview and an unchanged check keep a pending decision intact")

      local accepted = review("update")
      eq(accepted.preview.target, proposed)
      eq(decision(accepted, "approve").commit, proposed)
      eq(plugin(live(), "null").full_commit, initial)
      local current = script({ cmd = "check", plugin = "null", preview = true }).preview
      eq(current.current, initial)
      eq(current.target, proposed)
      local update, applied = script({ cmd = "update", plugin = "null" })
      check(applied.changed and applied.reload.reloaded)
      eq(#update.updated, 1)
      eq(update.updated[1].name, "null")
      eq(update.updated[1].to, proposed:sub(1, 7))
      eq(#update.built, 1)
      eq(update.built[1], "null")
      local verified = script({ cmd = "verify", plugin = "null" }).verified
      eq(#verified, 1)
      eq(verified[1].name, "null")
      eq(verified[1].commit, proposed)
      local updated = plugin(live(), "null")
      eq(updated.full_commit, proposed)
      check(updated.loaded and updated.build.ok and not updated.needs_build)
      eq(T.records(opts).null.commit, proposed)
      eq(TestGit.run(dir, { "rev-parse", "HEAD" }), other)

      local moving = one.commit("candidate", "moving")
      local stale = review("update")
      eq(stale.preview.target, moving)
      local changed = one.commit("build.sh", "exit 7\n")
      local denied = decision(stale, "approve", true)
      check(not denied.saved and #denied.failed == 1)
      eq(plugin(live(), "null").full_commit, proposed)
      local latest = review("update")
      eq(latest.preview.target, changed)
      eq(decision(latest, "approve").commit, changed)
      eq(plugin(live(), "null").full_commit, proposed)
      local result, response = script({ cmd = "update", plugin = "null" }, true)
      check(response.changed and #result.failed == 1)
      local after = plugin(live(), "null")
      eq(after.full_commit, changed)
      check(after.build.ok == false and after.needs_build and not after.loaded)
      eq(TestGit.run(dir, { "rev-parse", "HEAD" }), other)
    end)
  end)
end

T.finish()
