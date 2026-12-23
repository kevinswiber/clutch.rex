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
local Script = require("clutch.script")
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
          action = calls[#calls].action,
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

T.test("an approved proposal cannot prompt for or submit another decision", function()
  local result = Util.deepcopy(data)
  result.target, result.preview.approved_for = "update", "update"
  result.preview.current = ("b"):rep(40)
  result.preview.changes = {}
  local bytes = assert(Util.json_encode(result))
  for _, eligible in ipairs({ true, false }) do
    local o, e, calls, output, st = viewer({ "a", "approve", "s", "B", "q" })
    e.owns = function()
      return eligible
    end
    o.review = result.target
    st.review.body, st.review.token = bytes, Approval.pane_token(o.job, nonce, bytes)
    eq(assert(Review.decode(st, o)).token, nil)
    eq(Review.main(o, e), 0, output())
    eq(#calls, 0)
    check(output():find("Already approved", 1, true), output())
    check(output():find("Run Update separately", 1, true), output())
    check(not output():find("[a] Approve", 1, true) and not output():find("token", 1, true), output())
  end
end)

T.test("an unchanged check is read-only on both interactive and manual clients", function()
  local result = Util.deepcopy(data)
  result.target = "update"
  local p = result.preview
  p.up_to_date, p.from_empty, p.changes = true, nil, {}
  p.build, p.build_status = "argv", "succeeded"
  local bytes = assert(Util.json_encode(result))
  for _, eligible in ipairs({ true, false }) do
    local o, e, calls, output, st = viewer({ "a", "approve", "B", "s", "q" })
    e.owns = function()
      return eligible
    end
    if eligible then
      o.keys = true
      local keys = { "a", "y", "B", "q" }
      e.key = function()
        return table.remove(keys, 1)
      end
    end
    o.review = result.target
    st.review.body, st.review.token = bytes, Approval.pane_token(o.job, nonce, bytes)
    eq(Review.main(o, e), 0, output())
    eq(#calls, 0)
    check(output():find("Up to date · Already approved · Build succeeded", 1, true), output())
    for _, absent in ipairs({ "[a] Approve", "Skip this review", "token", "argv", "proposed" }) do
      check(not output():find(absent, 1, true), output())
    end
  end
  p.up_to_date, p.build_status = nil, nil
  local text = table.concat(Pane.layout(Script.review_lines(p), 96), "\n")
  check(text:find("Command with arguments", 1, true), text)
  check(not text:find(Pane.YELLOW, 1, true), text)
  p.up_to_date, p.build_status = true, "required"
  text = table.concat(Pane.layout(Script.review_lines(p), 96), "\n")
  check(text:find(Pane.YELLOW .. "build", 1, true), text)
end)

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
        keys = { "a" }
      elseif stage == 2 then
        keys = fresh and { "y" } or { "y", "e", "s" }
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

T.test("the confirmation names the block program beside the build, and hides its arguments", function()
  local o, e, _, without = viewer({ "a", "n", "q" })
  eq(Review.main(o, e), 0)
  check(not without():find("Block program", 1, true))

  local o2, e2, calls, output, st = viewer({ "a", "n", "q" })
  local with = assert(Util.json_decode(body))
  with.preview.block = { name = "clutch.null", program = "bin/p", arguments = true, change = "present" }
  local text = assert(Util.json_encode(with))
  st.review = { body = text, nonce = nonce, token = assert(Approval.pane_token("first", nonce, text)) }
  eq(Review.main(o2, e2), 0)
  eq(#calls, 0)
  local screen = output():match("Approve this revision%?.*")
  check(screen and screen:find("Block program: bin/p", 1, true), output())
  check(screen:find("Block arguments: hidden. Check them in your Rex config.", 1, true), output())
end)

-- A nonblocking read can return nil between any two bytes, including
-- during the job before a fresh screen. Each chunk is a separate poll.
local function keys_in(chunks, during_job)
  local o, e, calls, out = viewer({})
  o.keys = true
  local pending = ""
  e.key = function()
    if pending ~= "" then
      local k = pending:sub(1, 1)
      pending = pending:sub(2)
      return k
    end
  end
  local sleep, invoke, watch = e.sleep, e.invoke, e.watch
  e.sleep = function(dt)
    sleep(dt)
    pending = table.remove(chunks, 1) or "q"
  end
  e.watch = function(a, input)
    if during_job and a.id == "decision" then
      pending = during_job
      while input.key() do
      end
    end
    return watch(a)
  end
  e.invoke = function(name, args)
    if name == "clutch_status" then
      return {
        review_site = o.site,
        plugins = {
          {
            name = "null",
            installed = true,
            revision = true,
            full_commit = sha,
            revision_grant = grant,
            has_build = true,
            needs_build = #calls == 1 and "pending" or nil,
          },
        },
      }
    end
    return invoke(name, args)
  end
  eq(Review.main(o, e), 0, out())
  local actions = {}
  for _, call in ipairs(calls) do
    actions[#actions + 1] = call.action
  end
  return table.concat(actions, ","), out()
end

T.test("Down arrow tails never start a build, even across a worker boundary", function()
  local intros = { "\27[", "\27O", "\155", "\143", "\194\155", "\194\143", "\27[[", "\27[1;5", "\27[1234567890;" }
  for _, intro in ipairs(intros) do
    eq(keys_in({ "a", "y", intro .. "B" }), "approve")
    eq(keys_in({ "a", "y", intro, "B" }), "approve")
    eq(keys_in({ "a", "y", "B" }, intro), "approve")
  end
  eq(keys_in({ "a", "y", "\27", "[", "B" }), "approve")
  eq(keys_in({ "a", "y", "\27[", "B", "B" }), "approve,build", "a later intentional key still works")
end)

T.test("a command must be the only key in its input batch", function()
  eq(keys_in({ "ay", "y" }), "")
  eq(keys_in({ "a", "yes" }), "")
  eq(keys_in({ "a", "y", "Build" }), "approve")
  eq(keys_in({ "a", "y", "1", "B" }), "approve,build")
  eq(keys_in({ "a", "y", "1B" }), "approve")
  eq(keys_in({ "a", "y", "1", "t" }), "approve")
  eq(keys_in({ "skip" }), "")
  eq(keys_in({ "a", "n", "s" }), "skip")
end)

T.test("ignore bracketed paste through partial reads, screen changes and line breaks", function()
  local first, last = "\27[200~", "\27[201~"
  eq(keys_in({ first .. "ma", "ybe" .. last }), "")
  eq(keys_in({ "\155200~", "a", "y", "\155201~" }), "")
  eq(keys_in({ "a", first, "y", last }), "")
  eq(keys_in({ "a", "y", "B", last }, first), "approve")
  eq(keys_in({ "a", "y", "00~", "B", last }, "\27[2"), "approve")
  local text = first .. "maybe\nBs" .. last
  local chunks = {}
  for i = 1, #text do
    chunks[i] = text:sub(i, i)
  end
  local actions, out = keys_in(chunks)
  eq(actions, "")
  check(out:find("\27[?2004h", 1, true) and out:find("\27[?2004l", 1, true))
  eq(keys_in({ first, "a", last, "a", "y", "B" }), "approve,build")
  local o, e, calls = viewer({ first, "a", "approve", last, "q" })
  eq(Review.main(o, e), 0)
  eq(#calls, 0)
  o, e, calls = viewer({ "a", first, "approve", last, "approve", "q" })
  eq(Review.main(o, e), 0)
  eq(#calls, 1)
  eq(calls[1].action, "approve")
end)

T.test("UTF-8 continuation bytes cannot end a paste or eat the next choice", function()
  local first, last = "\27[200~", "\27[201~"
  eq(keys_in({ first .. "Û201~", "a", "y", last }), "")
  eq(keys_in({ "a", "y", first .. "𝄛201~", "B", last }), "approve")
  eq(keys_in({ first, "\155201~", "a", "y", last }), "")
  eq(keys_in({ "\155200~", last, "a", "y", "\155201~" }), "")
  eq(keys_in({ first .. "\194\155201~", "a", "y", last }), "")
  eq(keys_in({ "\194", "\155200~", "a", "y", "\194\155201~" }), "")
  eq(keys_in({ "\194\155200~", "\155201~", "a", "y", "\194\155201~", "s" }), "skip")
  eq(keys_in({ "\155200~", "\194\155201~", "a", "y", "\155201~", "s" }), "skip")
  local text, chunks = first .. "ě201~ay" .. last, {}
  for i = 1, #text do
    chunks[i] = text:sub(i, i)
  end
  eq(keys_in(chunks), "")
  eq(keys_in({ "ś", "a", "y" }), "approve")
  eq(keys_in({ "Ï", "a", "👏", "y" }), "approve")
  local o, e, calls = viewer({ first .. "Û201~", "a", "approve", last, "q" })
  eq(Review.main(o, e), 0)
  eq(#calls, 0)
end)

T.test("a line break ends a partial key but keeps a paste in progress", function()
  for _, fragment in ipairs({ "ś", "👏", "\27", "\27[", "\27O", "\27[200" }) do
    local o, e, calls = viewer({ "a", fragment, "approve", "q" })
    eq(Review.main(o, e), 0)
    eq(#calls, 1)
    eq(calls[1].action, "approve")
  end
end)

T.test("source whitespace survives wrapping in the review pane", function()
  local function rows(s)
    local p = Util.deepcopy(data.preview)
    p.changes[1].diff = { first = 1, lines = { "+ " .. s } }
    local items = Script.review_lines(p)
    local wrapped = Pane.layout({ items[#items] }, 29)
    local parts = {}
    for i, line in ipairs(wrapped) do
      eq(line:sub(1, 13), (" "):rep(13))
      parts[i] = line:sub(14)
    end
    return table.concat(parts)
  end
  local one, three = 'return "alpha bravo and more text"', 'return "alpha   bravo and more text"'
  check(rows(one) ~= rows(three))
  check(rows(three):find(three, 1, true))
  local wide = "  東京   " .. ("字 "):rep(11) .. "  "
  local wrapped = Pane.layout({ { text = wide, literal = true, indent = 0 } }, 9)
  eq(table.concat(wrapped), wide)
  for _, line in ipairs(wrapped) do
    check(Pane.width(line) <= 9)
  end
end)

T.test("wrapped file names and source stay out of the review's label column", function()
  local p = Util.deepcopy(data.preview)
  local label = "  added      README.md"
  p.changes[1].path = ("p"):rep(16) .. label
  p.changes[1].diff = { first = 1, lines = { "+ " .. (" "):rep(14) .. label } }
  local items = Script.review_lines(p)
  for _, i in ipairs({ #items - 2, #items }) do
    local rows = Pane.layout({ items[i] }, 29)
    check(#rows > 1)
    local parts = { rows[1] }
    for row = 2, #rows do
      eq(rows[row]:sub(1, 13), (" "):rep(13))
      parts[row] = rows[row]:sub(14)
    end
    eq(table.concat(parts), items[i].text)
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

T.test("the remaining list keeps skipped reviews, approved proposals and deferred builds separate", function()
  local function tasks()
    return {
      { name = "null", installed = true, revision = true, needs_approval = true },
      { name = "missing", installed = false, revision = true },
      {
        name = "later",
        url = "https://user:SECRET@example.invalid/team/repo?token=SECRET#SECRET",
        installed = true,
        revision = true,
        full_commit = sha,
        revision_grant = grant,
        has_build = true,
        needs_build = "pending",
        approved_proposal = { target = "update", commit = ("e"):rep(40) },
      },
      { name = "dev", dev = true, revision = true },
    }
  end
  local function replay(input, change)
    local o, e, calls, out = viewer(input)
    local invoke, reads = e.invoke, 0
    e.owns = function()
      return not e.lost_focus
    end
    e.invoke = function(name, args)
      if name == "clutch_status" then
        reads = reads + 1
        local plugins = tasks()
        if change then
          change(e, plugins, reads)
        end
        return { review_site = e.other_site or "local", plugins = plugins }
      end
      return invoke(name, args)
    end
    local watch = e.watch
    e.watch = function(request)
      if #calls == 2 then
        return 0, nil -- close the next job without making any decision
      end
      return watch(request)
    end
    eq(Review.main(o, e), 0, out())
    return calls, out()
  end
  local calls, output = replay({ "s", "3", "t", "4", "t", "q" })
  eq(#calls, 1, output)
  check(output:find("2 to review · 1 approved to apply · 1 to build", 1, true), output)
  check(output:find("Review install · missing", 1, true), output)
  check(not output:find("[n] Review next · null", 1, true), output)
  check(output:find("[B] Build later", 1, true), output)
  check(output:find("https://example.invalid/team/repo", 1, true), "show the same source as Preview")
  check(not output:find("SECRET", 1, true), "task details exposed private URL fields")
  check(output:find("Run Update separately", 1, true), output)
  calls = replay({ "s", "3", "B" })
  eq(#calls, 2)
  eq(calls[2].plugin, "later")
  eq(calls[2].action, "build")
  eq(calls[2].site, "local")
  eq(calls[2].grant, grant)
  eq(calls[2].token, nil)
  calls = replay({ "s", "n" })
  eq(calls[2].plugin, "missing")
  eq(calls[2].action, "review")
  eq(calls[2].target, "install")
  calls = replay({ "s", "4", "r" })
  eq(calls[2].plugin, "later")
  eq(calls[2].action, "review")
  eq(calls[2].target, "update")
  for _, mode in ipairs({ "grant", "commit", "gone", "focus", "site" }) do
    calls, output = replay({ "s", "3", "B", "q" }, function(env, plugins, reads)
      if reads == 3 then
        if mode == "focus" then
          env.lost_focus = true
        elseif mode == "grant" then
          plugins[3].revision_grant = ("d"):rep(64)
        elseif mode == "commit" then
          plugins[3].full_commit = ("b"):rep(40)
        elseif mode == "gone" then
          plugins[3].needs_build = nil
        else
          env.other_site = "changed"
        end
      end
    end)
    eq(#calls, 1, mode)
    check(output:find("Skipped this review", 1, true), output)
    check(output:find("Tasks changed or unavailable", 1, true), output)
  end
end)

T.test("an owned pane can resume after losing focus while a worker ran", function()
  for _, returns in ipairs({ true, false }) do
    local o, e, calls, out = viewer({ "a", "approve", "B", "q" })
    local invoke, wait = e.invoke, e.wait
    local focused = true
    e.owns = function(_, _, allow_unfocused)
      return focused or allow_unfocused
    end
    e.wait = function()
      local key = wait()
      if key == "B" then
        focused = returns
      end
      return key
    end
    e.invoke = function(name, args)
      if name == "clutch_status" then
        return {
          review_site = o.site,
          plugins = {
            {
              name = "null",
              installed = true,
              revision = true,
              full_commit = sha,
              revision_grant = grant,
              has_build = true,
              needs_build = #calls == 1 and "pending" or nil,
            },
          },
        }
      end
      if args.action == "approve" then
        focused = false
      end
      return invoke(name, args)
    end
    eq(Review.main(o, e), 0)
    check(out():find("[B] Build null", 1, true), out())
    eq(#calls, returns and 2 or 1)
    if returns then
      eq(calls[2].action, "build")
      eq(calls[2].grant, grant)
    else
      check(out():find("Tasks changed or unavailable", 1, true), out())
    end
  end
end)

T.test("losing ownership after approval keeps the outcome and hides every follow-up", function()
  local o, e, calls, out = viewer({ "a", "approve", "B", "n", "1", "q" })
  local invoke = e.invoke
  e.owns = function()
    return #calls == 0
  end
  e.invoke = function(name, args)
    if name == "clutch_status" then
      return {
        review_site = "local",
        plugins = {
          {
            name = "null",
            installed = true,
            revision = true,
            full_commit = sha,
            revision_grant = grant,
            has_build = true,
            needs_build = "pending",
          },
          { name = "another", installed = true, revision = true, needs_approval = true },
        },
      }
    end
    return invoke(name, args)
  end
  eq(Review.main(o, e), 0, out())
  eq(#calls, 1)
  check(out():find("Approved. Build required.", 1, true), out())
  check(not out():find("[B] Build", 1, true) and not out():find("Review next", 1, true), out())
end)

T.test("a failed follow-up identifies both the completed decision and the requested task", function()
  for _, refused in ipairs({ true, false }) do
    local o, e, calls, out = viewer({ "s", "n", "q" })
    local invoke = e.invoke
    e.invoke = function(name, args)
      if name == "clutch_status" then
        return { review_site = o.site, plugins = { { name = "other", installed = false, revision = true } } }
      end
      if #calls > 0 then
        eq(args.plugin, "other")
        eq(args.action, "review")
        if refused then
          return { started = false, error = "worker refused" }
        end
        return nil, "reply lost"
      end
      return invoke(name, args)
    end
    eq(Review.main(o, e), 1)
    eq(#calls, 1)
    local stopped = assert(out():match("Plugin review stopped.*"))
    check(stopped:find("Skipped this review", 1, true), stopped)
    check(stopped:find("Review install · other", 1, true), stopped)
    check(stopped:find(refused and "Not started" or "Start unconfirmed", 1, true), stopped)
    check(stopped:find(refused and "worker refused" or "reply lost", 1, true), stopped)
  end
end)

T.test("paging through tasks starts nothing and preserves the installed review shortcut", function()
  local o, e, calls, out = viewer({ "s", "m", "1", "t", "p", "q" })
  local invoke = e.invoke
  e.invoke = function(name, args)
    if name == "clutch_status" then
      local plugins = { { name = "z", installed = true, needs_approval = true, revision = true } }
      for i = 1, 5 do
        plugins[#plugins + 1] = { name = "missing" .. i, installed = false, revision = true }
      end
      return { review_site = "local", plugins = plugins }
    end
    return invoke(name, args)
  end
  eq(Review.main(o, e), 0, out())
  eq(#calls, 1)
  check(out():find("[n] Review next · z", 1, true), out())
  check(out():find("[r] Review installed · z", 1, true), out())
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

T.test("the blocker pane keeps the completed decision and names the follow-up that did not start", function()
  local id = assert(Job.reserve())
  assert(Job.write_run(id, { cmd = "sync", state = "finished", ok = true, finished_at = 1, summary = "other run" }))
  assert(Fs.write_file(Job.exit_path(id), "0"))
  for _, build in ipairs({ true, false }) do
    local o, e, calls, out = viewer(build and { "a", "approve", "B", "q" } or { "s", "n", "q" })
    local invoke, watch = e.invoke, e.watch
    local blocker = build and id or "pruned"
    local start, requests = nil, 0
    e.invoke = function(name, args)
      if name == "clutch_status" then
        local plugin = build
            and {
              name = "null",
              installed = true,
              revision = true,
              full_commit = sha,
              revision_grant = grant,
              has_build = true,
              needs_build = "pending",
            }
          or { name = "other", installed = false, revision = true }
        return { review_site = o.site, plugins = { plugin } }
      end
      if #calls > 0 then
        requests = requests + 1
        eq(args.action, build and "build" or "review")
        eq(args.plugin, build and "null" or "other")
        return { started = false, busy = true, blocker = blocker }
      end
      return invoke(name, args)
    end
    e.watch = function(a, env, refocus)
      if a.id ~= blocker then
        return watch(a)
      end
      eq(a.follow, false)
      start = #out() + 1
      return Watch.main(a, env, refocus)
    end
    eq(Review.main(o, e), 0, out())
    eq(#calls, 1)
    eq(requests, 1)
    local pane = out():sub(assert(start))
    check(pane:find("null · server", 1, true), pane)
    check(pane:find(build and "Approved. Build required." or "Skipped this review", 1, true), pane)
    local task = build and "Build approved revision · null" or "Review install · other"
    local at = assert(pane:find("Not started · " .. task, 1, true), pane)
    check(at < assert(pane:find(build and "other run" or "No background run pruned", 1, true)), pane)
    check(not pane:find("Start unconfirmed", 1, true), pane)
  end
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
  -- The plugin runs, and its block waits for a review of its own.
  plugin.block_approval = "Block approval required."
  eq(Review.outcome(data, "build", plugin, false), "Already built. Block approval required.")
  plugin.block_approval = nil
  check(Review.outcome(data, "skip", nil, false, true):find("Earlier approvals are unchanged"))
  for _, target in ipairs({ "update", "restore", "install" }) do
    local text, offer = Review.outcome({ target = target }, "approve", plugin)
    check(text:find("separately"))
    eq(Review.outcome({ target = target }, "approve", nil, true, true), text, "still show the next step without status")
    eq(offer, nil)
  end
end)

T.finish()
