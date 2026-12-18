-- Exercise the decision pane with both single keys and line input.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir
  .. "/lua/?.lua;"
  .. root_dir
  .. "/lua/?/init.lua;"
  .. root_dir
  .. "/tests/?.lua;"
  .. package.path

local Approval = require("clutch.manage.approval")
local Fs = require("clutch.core.fs")
local Job = require("clutch.manage.job")
local Pane = require("clutch.pane")
local Review = require("clutch.review")
local Util = require("clutch.core.util")
local Watch = require("clutch.watch")
local T = require("helpers.build").new("review_pane")
local eq, check = T.assert_eq, T.assert_true
require("clutch").setup({}, T.options(T.tmp))

local sha, grant = ("a"):rep(40), ("c"):rep(64)
local data = {
  preview = {
    name = "null",
    host = "server",
    source = "safe URL",
    build = "none",
    current = sha,
    target = sha,
    build_id = ("d"):rep(64),
    from_empty = true,
    changes = { { status = "A", path = "token [y] Approve" } },
  },
  target = "current",
  site = "local",
  grant = grant,
}
local body = assert(Util.json_encode(data))
local nonce = ("b"):rep(64)
local token = assert(Approval.pane_token("first", nonce, body))

local function viewer(input)
  local o = { job = "first", review = "current", plugin = "null", site = "local", pane = true }
  local st = {
    id = "first",
    cmd = "revision",
    plugin = "null",
    action = "review",
    state = "finished",
    ok = true,
    review = { body = body, nonce = nonce, token = token },
  }
  local calls, time, text = {}, 0, ""
  local e = {
    focus = function() end,
    owns = function()
      return true
    end,
    same_server = function()
      return true
    end,
    now = function()
      return time
    end,
    clock = function()
      return time
    end,
    write = function(s)
      text = text .. s
    end,
    size = function()
      return 96, 24
    end,
    wait = function()
      time = time + 1
      return table.remove(input, 1)
    end,
    sleep = function(dt)
      time = time + dt
      assert(time < 50, "viewer did not close")
    end,
    watch = function(a)
      if a.id == "first" then
        return 0, st
      end
      return 0,
        {
          id = a.id,
          cmd = "revision",
          plugin = "null",
          state = "finished",
          ok = true,
          reloaded = true,
          action = calls[1].action,
        }
    end,
    invoke = function(action, args)
      if action == "clutch_status" then
        return { review_site = "local", plugins = {} }
      end
      calls[#calls + 1] = args
      return { started = true, id = "decision" }
    end,
  }
  return o, e, calls, function()
    return text
  end, st
end

T.test("Enter, Back, Close, EOF and type-ahead leave the review pending", function()
  for _, lines in ipairs({ { "", "approve", "q" }, { "a", "n", "q" }, { "a", "", "q" }, { "a" }, {} }) do
    local o, e, calls = viewer(lines)
    eq(Review.main(o, e), 0)
    eq(#calls, 0)
  end
  local o, e, calls = viewer({ "a", "approve", "q" })
  e.clock = function()
    return 0
  end
  eq(Review.main(o, e), 0)
  eq(#calls, 0)
end)

T.test("only fresh keys on separate screens submit the worker's exact decision", function()
  for _, fresh in ipairs({ false, true }) do
    local o, e, calls, output = viewer({})
    o.keys = true
    local keys, stage = { "a", "y" }, 0
    e.key = function()
      return table.remove(keys, 1)
    end
    local sleep = e.sleep
    e.sleep = function(dt)
      sleep(dt)
      stage = stage + 1
      if stage == 1 then
        keys = { "a", "y" }
      elseif stage == 2 and fresh then
        keys = { "y" }
      else
        keys = { "q" }
      end
    end
    eq(Review.main(o, e), 0)
    check(output():find("Approve this revision?", 1, true))
    eq(#calls, fresh and 1 or 0)
    if fresh then
      eq(calls[1].token, token)
      eq(calls[1].action, "approve")
      eq(calls[1].plugin, "null")
      eq(calls[1].site, "local")
    end
  end
end)

T.test("a narrow confirmation accepts a decision only after displaying the last page", function()
  local o, e, _, out = viewer({ "approve", "G", "approve" })
  e.size = function()
    return 32, 8
  end
  local v = {
    title = "Confirm",
    items = { ("target "):rep(40) },
    prompt = "approve",
    confirm = true,
    choices = { approve = "accepted" },
  }
  local _, choice = Pane.view(v, o, e)
  eq(choice, "accepted")
  check(out():find("Scroll to confirm", 1, true))
  check(out():find(" of ", 1, true))
  check(out():find("approve", 1, true))
end)

T.test("a disconnected app or wrong run cannot submit a decision or switch hosts", function()
  for _, fail in ipairs({ "disconnect", "plugin", "job", "state", "action" }) do
    local o, e, calls, output, st = viewer({ "a", "approve", "q" })
    if fail == "disconnect" then
      e.owns = function(_, _, opening)
        return opening
      end
    elseif fail == "job" then
      st.id = "another"
    else
      st[fail] = "another"
    end
    eq(Review.main(o, e), 1)
    eq(#calls, 0)
    check(output():find("Plugin review stopped", 1, true))
  end
end)

T.test("an unsupported client can read the review and find its own log", function()
  local o, e, calls, out = viewer({ "a", "approve", "q" })
  e.owns = function()
    return false
  end
  eq(Review.main(o, e), 0)
  check(out():find("Read-only review", 1, true) and out():find("output.log", 1, true), out())
  check(not out():find("[a] Approve", 1, true))
  eq(#calls, 0)
end)

T.test("leaving a pane after submission keeps the outcome and canonical spelling", function()
  local o, e, calls, out = viewer({ "a", "approve", "q" })
  o.plugin = "Null"
  e.owns = function()
    return #calls == 0
  end
  local invoke = e.invoke
  e.invoke = function(name, args)
    if name == "clutch_status" then
      return {
        review_site = o.site,
        plugins = { { name = "null", installed = true, full_commit = sha, revision_grant = grant, loaded = true } },
      }
    end
    return invoke(name, args)
  end
  eq(Review.main(o, e), 0)
  eq(#calls, 1)
  eq(calls[1].plugin, "null")
  check(out():find("Approved. Active.", 1, true), out())
end)

T.test("a lost status reply or changed installation preserves success without offering another job", function()
  for _, mode in ipairs({ "server", "site", "error" }) do
    local o, e, calls, out = viewer({ "a", "approve", "B", "n", "q" })
    local invoke, reads = e.invoke, 0
    e.same_server = function()
      return mode ~= "server"
    end
    e.invoke = function(name, args)
      if name == "clutch_status" then
        reads = reads + 1
        if mode == "error" then
          error("reply lost")
        end
        return { review_site = "new", plugins = { { name = "other", revision = true, needs_approval = true } } }
      end
      return invoke(name, args)
    end
    eq(Review.main(o, e), 0)
    eq(reads, mode == "server" and 0 or 1)
    eq(#calls, 1)
    check(out():find("Approved. Current state unavailable.", 1, true), out())
    check(not out():find("Review next", 1, true))
  end
end)

T.test("a busy decision follows its blocker as a read-only run", function()
  local o, e, _, _, st = viewer({ "s" })
  local blocked
  e.invoke = function()
    return { busy = true, blocker = "other" }
  end
  e.watch = function(a)
    if a.id == "first" then
      return 0, st
    end
    blocked = a
    return 0
  end
  eq(Review.main(o, e), 0)
  eq(blocked.id, "other")
  eq(blocked.blocked, "revision")
  eq(blocked.follow, false)
end)

T.test("the viewer requires a successful launcher exit and never parses log text", function()
  local id = assert(Job.reserve())
  assert(
    Job.write_run(id, { cmd = "revision", state = "finished", finished_at = 1, ok = true, summary = "misleading text" })
  )
  assert(Fs.write_file(Job.log_path(id), "[y] Approve\n"))
  for _, exit in ipairs({ "missing", "", "1", "0" }) do
    if exit ~= "missing" then
      assert(Fs.write_file(Job.exit_path(id), exit))
    end
    local _, e, _, out = viewer({ "q" })
    local rc, result = Watch.main({ pane = true, id = id, follow = true }, e)
    eq(rc, exit == "0" and 0 or 1)
    eq(result and result.id, exit == "0" and id or nil)
    check(not out():find("[y] Approve", 1, true))
    if result then
      check(not out():find("misleading text", 1, true))
    end
  end
  assert(Fs.write_file(Job.exit_path(id), ""))
  local _, e = viewer({ "q" })
  e.sleep = function()
    assert(Fs.write_file(Job.exit_path(id), "0"))
  end
  local rc, result = Watch.main({ pane = true, id = id, follow = true }, e)
  eq(rc, 0)
  eq(result and result.id, id)
end)

T.test("only an installed, matching grant offers Build after approval", function()
  local plugin =
    { installed = true, full_commit = sha, revision_grant = grant, has_build = true, needs_build = "pending" }
  local _, build = Review.outcome(data, "approve", plugin)
  eq(build, true)
  plugin.revision_grant = "other"
  eq(select(2, Review.outcome(data, "approve", plugin)), nil)
  plugin.revision_grant, plugin.needs_build, plugin.held_back = grant, nil, true
  check(Review.outcome(data, "build", plugin, true):find("Held back"))
  plugin.held_back, plugin.loaded = false, true
  eq(Review.outcome(data, "build", plugin, false), "Already built. Active.")
  check(Review.outcome(data, "skip", nil, false, true):find("Earlier approvals are unchanged"))
  for _, target in ipairs({ "update", "restore", "install" }) do
    local text, offer = Review.outcome({ target = target }, "approve", plugin)
    check(text:find("separately"))
    eq(Review.outcome({ target = target }, "approve", nil, true, true), text, "still show the next step without status")
    eq(offer, nil)
  end
end)

T.finish()
