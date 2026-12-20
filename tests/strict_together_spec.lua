-- A strict check starts its Git commands together and reads the answers in the order it used to
-- ask them: the commands, their verdicts and what runs between two checks stay the same
-- (docs/decisions.md 47).
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir
  .. "/lua/?.lua;"
  .. root_dir
  .. "/lua/?/init.lua;"
  .. root_dir
  .. "/tests/?.lua;"
  .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Process = require("clutch.core.process")
local Strict = require("clutch.core.strict")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local T = require("helpers.revision").new("strict_together")
local eq, check = T.assert_eq, T.assert_true

local TRACKED, INDEX, LUA = "status --untracked-files=no", "ls-files", "status --untracked-files=all"

---@type fun(name: string)? what a plugin's `init` in a spec below reports to
local on_init

--- The modules of a plugin named `name`: its `setup` sets `_G.__<name>`.
local function modules(name)
  return {
    ["lua/" .. name .. "/init.lua"] = "return { setup = function() _G.__" .. name .. " = true end }",
    ["README.md"] = "# " .. name .. "\n",
  }
end

--- Checkouts of `names` under a root of their own, each approved unless `unapproved` names it.
--- Returns the options, the spec, and each plugin's commit.
---@param label string
---@param names string[]
---@param security table
---@param unapproved? table<string, boolean>
local function checkouts(label, names, security, unapproved)
  local opts = T.options(Util.join(T.tmp, label), { security = security })
  local spec, commits, lock = {}, {}, {}
  for i, name in ipairs(names) do
    local url, commit = T.checkout(opts, name, modules(name))
    spec[i] = {
      name = name,
      url = url,
      opts = {},
      init = function()
        if on_init then
          on_init(name)
        end
      end,
    }
    commits[name] = commit
    lock[name] = { url = url, commit = commit, branch = "main" }
  end
  if security.strict_lockfile then
    Fs.mkdir_p(opts.config_dir)
    assert(Fs.write_file(opts.lockfile, assert(Util.json_encode(lock))))
  end
  if security.require_revision_approval then
    Config.setup(opts)
    for i, name in ipairs(names) do
      if not (unapproved and unapproved[name]) then
        T.approve_at(spec[i], commits[name])
      end
    end
  end
  return opts, spec, commits
end

--- The name of a Git command in the events below.
local function command(args)
  if args[1] == "status" then
    return "status " .. tostring(args[3])
  end
  return tostring(args[1])
end

--- What the library's Git commands did while `fn` ran, in order: `start` for one started without
--- a wait, `read` when its answer is first asked for, and `run` for one that is waited for at
--- once. Each names the checkout and the command. `tamper(nth, args)` may answer for the `nth`
--- started command: "unstarted", "unanswered", "no stdout", "failed", "truncated" or "timed out",
--- or make its start or its wait raise ("raises", "wait raises").
---@param fn fun()
---@param tamper? fun(nth: integer, args: string[]): string?
---@param events? string[] a list to add to, for a caller that reads it while `fn` runs
---@return string[] events
---@return integer most the most commands that were started and not yet read
---@return integer left how many are started and not read when `fn` is over
local function watch(fn, tamper, events)
  events = events or {}
  local exec = Git.exec
  local started, flying, most = 0, 0, 0
  Git.exec = function(args, opts)
    local what = ((opts and opts.cwd or "?"):match("([^/\\]+)$") or "?") .. " " .. command(args)
    if not (opts and opts.wait == false) then
      events[#events + 1] = "run " .. what
      return exec(args, opts)
    end
    started = started + 1
    events[#events + 1] = "start " .. what
    local how = tamper and tamper(started, args)
    if how == "unstarted" then
      return nil, "cannot start"
    elseif how == "raises" then
      error("the start raised", 0)
    end
    local pending, err = exec(args, opts)
    if not pending then
      return nil, err
    end
    flying = flying + 1
    most = math.max(most, flying)
    local read = false
    return {
      wait = function()
        if not read then
          read = true
          flying = flying - 1
          events[#events + 1] = "read " .. what
        end
        local result, why = pending:wait()
        if how == "wait raises" then
          error("the wait raised", 0)
        elseif how == "unanswered" then
          return nil, "no answer"
        end
        if result and how then
          local changed = {}
          for k, v in pairs(result) do
            changed[k] = v
          end
          if how == "no stdout" then
            changed.stdout = nil
          elseif how == "failed" then
            changed.ok, changed.code = false, 1
          elseif how == "truncated" then
            changed.truncated = true
          elseif how == "timed out" then
            -- An answer that says it succeeded and ran out of time.
            changed.timed_out = true
          end
          return changed, why
        end
        return result, why
      end,
    }
  end
  local ok, err = pcall(fn)
  Git.exec = exec
  if not ok then
    error(err, 0)
  end
  return events, most, flying
end

--- Under Rex: what reached Rex itself while `fn` ran. `calls` has each command Rex was given,
--- `{ kind = "exec" | "start", argv, opts }`. `events` has a `start` and the first `wait` of each
--- of a strict check's commands (`status`, `ls-files`), and `most` is the most of those that
--- were started and not waited for. With `raise_at`, the first wait on the handle of that one of
--- those commands raises before Rex is asked.
---@param fn fun()
---@param raise_at? integer
---@return table[] calls
---@return string[] events
---@return integer most
---@return integer left how many of them are started and not waited for when `fn` is over
local function rex_watch(fn, raise_at)
  local R = rex ---@type table
  local real = R.exec
  local calls, events, flying, most, nth = {}, {}, 0, 0, 0
  local function counted(argv)
    for _, arg in ipairs(argv) do
      if arg == "status" or arg == "ls-files" then
        return true
      end
    end
    return false
  end
  R.exec = setmetatable({
    start = function(argv, opts)
      calls[#calls + 1] = { kind = "start", argv = argv, opts = opts }
      local handle, err = real.start(argv, opts)
      if not handle then
        return handle, err
      end
      local mine, waited, raises = counted(argv), false, false
      if mine then
        nth = nth + 1
        raises = nth == raise_at
        flying = flying + 1
        most = math.max(most, flying)
        events[#events + 1] = "start"
      end
      return {
        pid = handle.pid,
        wait = function(_, ...)
          if raises then
            raises = false
            error("the handle raised", 0)
          end
          if mine and not waited then
            waited = true
            flying = flying - 1
            events[#events + 1] = "wait"
          end
          return handle:wait(...)
        end,
        running = function()
          return handle:running()
        end,
        kill = function(_, ...)
          return handle:kill(...)
        end,
      }
    end,
  }, {
    __call = function(_, argv, opts)
      calls[#calls + 1] = { kind = "exec", argv = argv, opts = opts }
      return real(argv, opts)
    end,
  })
  local ok, err = pcall(fn)
  R.exec = real
  if not ok then
    error(err, 0)
  end
  return calls, events, most, flying
end

--- The kind (`start`, `read` or `run`) and the checkout of an event.
---@param event string
---@return string kind
---@return string name
local function parts(event)
  local kind, name = event:match("^(%a+) (%S+) ")
  return kind, name
end

T.test("a started command gives what the same command gives when it is waited for", function()
  local opts = checkouts("same", { "same" }, { require_revision_approval = true })
  local dir = Util.join(opts.root, "same")
  for _, case in ipairs({
    { args = { "status", "--porcelain", "--untracked-files=no" } },
    { args = { "ls-tree", "-z", "--full-tree", "HEAD" } },
    -- Fails, with a message on stderr.
    { args = { "rev-parse", "--verify", "refs/heads/none" }, fails = true },
    -- Capped: all of it, and cut short.
    { args = { "ls-files", "--cached", "-v", "-z" }, max = 1024 * 1024 },
    { args = { "ls-files", "--cached", "-v", "-z" }, max = 4, cut = true },
  }) do
    local label = table.concat(case.args, " ") .. (case.max and (" max " .. case.max) or "")
    local waited = assert(Git.read_objects(dir, case.args, false, case.max))
    local pending = assert(Git.begin_read(dir, case.args, false, case.max))
    local later = assert(pending:wait())
    for _, field in ipairs({ "ok", "code", "stdout", "stderr", "timed_out", "truncated" }) do
      eq(later[field], waited[field], label .. ": " .. field)
    end
    eq(waited.ok, not case.fails, label)
    if case.fails then
      check(later.stderr ~= "", label .. ": the message of a failed command")
    end
    if case.max then
      eq(later.truncated, case.cut == true, label)
      check(#later.stdout <= case.max, label)
    end
    -- Asking again gives the same answer and starts nothing.
    eq(pending:wait(), later, label .. ": asked twice")
  end
  -- A program that isn't there has no answer that says ok.
  local pending = Process.begin({ Util.join(T.tmp, "no-such-program") }, { timeout = 5 })
  local result = pending and pending:wait()
  check(not (result and result.ok), "a program that can't start is no success")
end)

T.test("a clean check starts its commands together and reads them in the order it asks", function()
  for _, case in ipairs({
    { name = "both", security = { require_revision_approval = true }, commands = { TRACKED, INDEX, LUA } },
    { name = "locked", security = { strict_lockfile = true }, commands = { TRACKED, LUA } },
  }) do
    local opts, spec = checkouts(case.name, { case.name }, case.security)
    T.load(spec, opts, { case.name })
    local plugin = Config.plugins[case.name]
    eq(rawget(_G, "__" .. case.name), true, tostring(plugin._.held_back or plugin._.error))

    local want = {}
    for _, c in ipairs(case.commands) do
      want[#want + 1] = "start " .. case.name .. " " .. c
    end
    for _, c in ipairs(case.commands) do
      want[#want + 1] = "read " .. case.name .. " " .. c
    end
    local clean, why
    local seen = {}
    local exec, calls = Process.exec, 0
    -- Whatever counts commands at `Process.exec` sees each started one once.
    Process.exec = function(argv, o)
      calls = calls + 1
      seen[#seen + 1] = { cwd = o.cwd, env = o.env, wait = o.wait }
      return exec(argv, o)
    end
    local at_rex
    local ok, events = pcall(watch, function()
      if type(rex) == "table" then
        local _
        _, at_rex = rex_watch(function()
          clean, why = Strict.clean(plugin)
        end)
      else
        clean, why = Strict.clean(plugin)
      end
    end)
    Process.exec = exec
    check(ok, tostring(events))
    eq(clean, true, tostring(why))
    eq(table.concat(events, "\n"), table.concat(want, "\n"))
    if at_rex then
      -- Rex was given every command before it was asked for the first answer.
      local n = #case.commands
      eq(table.concat(at_rex, " "), ("start "):rep(n) .. ("wait "):rep(n - 1) .. "wait", case.name .. ": at Rex")
    end
    eq(calls, #case.commands, "commands at Process.exec")
    for _, call in ipairs(seen) do
      eq(call.wait, false)
      eq(call.cwd, plugin.dir)
      -- The offline environment of `Git.read_objects`.
      eq(call.env.GIT_NO_LAZY_FETCH, "1")
      eq(call.env.GIT_ALLOW_PROTOCOL, "")
      eq(call.env.GIT_NO_REPLACE_OBJECTS, "1")
    end
  end
end)

T.test("a command that failed or gave no answer is never clean", function()
  local opts, spec = checkouts("silent", { "silent" }, { require_revision_approval = true })
  T.load(spec, opts, { "silent" })
  local plugin = Config.plugins.silent
  eq(rawget(_G, "__silent"), true, tostring(plugin._.held_back or plugin._.error))
  local reasons = {
    "could not check the working tree of plugin `silent`",
    "could not check the Git index of plugin `silent`",
    "could not check the working tree of plugin `silent`",
  }
  for nth = 1, 3 do
    for _, how in ipairs({ "unstarted", "unanswered", "no stdout", "failed", "truncated", "timed out" }) do
      local clean, why
      local events = watch(function()
        clean, why = Strict.clean(plugin)
      end, function(n)
        return n == nth and how or nil
      end)
      local label = ("command %d %s"):format(nth, how)
      eq(clean, false, label)
      eq(why, "Revision approval: " .. reasons[nth], label)
      -- The other two were still read: none is left running.
      local reads = 0
      for _, e in ipairs(events) do
        if e:sub(1, 5) == "read " then
          reads = reads + 1
        end
      end
      eq(reads, how == "unstarted" and 2 or 3, label .. ": answers read")
    end
  end
  -- The same through the check that gates a load: it rejects, and remembers it.
  local ok, err
  watch(function()
    ok, err = Strict.check(plugin)
  end, function(n)
    return n == 3 and "unanswered" or nil
  end)
  eq(ok, false)
  eq(err, "Revision approval: " .. reasons[3])
  eq(plugin._.lock_rejected, err)
  eq(plugin._.lock_verified, nil)
  local again
  local events = watch(function()
    ok, again = Strict.check(plugin)
  end)
  eq(ok, false, "a rejection stays for the load")
  eq(again, err, "with its reason")
  eq(#events, 0, "and starts no Git")
end)

T.test("the verdict is the first failure in the order the commands are asked", function()
  local opts, spec = checkouts("order", { "order" }, { require_revision_approval = true })
  local dir = Util.join(opts.root, "order")
  T.load(spec, opts, { "order" })
  local plugin = Config.plugins.order
  local function verdict()
    local _, why = Strict.clean(plugin)
    return why
  end
  -- Everything wrong at once: a tracked edit, a hidden index flag, and Lua that isn't committed.
  assert(Fs.write_file(Util.join(dir, "lua", "order", "extra.lua"), "return 1\n"))
  TestGit.run(dir, { "update-index", "--assume-unchanged", "README.md" })
  assert(Fs.write_file(Util.join(dir, "lua", "order", "init.lua"), "return {}\n"))
  eq(verdict(), "Revision approval: plugin `order` has uncommitted modifications")
  TestGit.run(dir, { "checkout", "-q", "--", "lua/order/init.lua" })
  eq(verdict(), "Revision approval: check for assume-unchanged or skip-worktree entries in plugin `order`")
  TestGit.run(dir, { "update-index", "--no-assume-unchanged", "README.md" })
  eq(verdict(), "Revision approval: plugin `order` has Lua files that are not in the approved commit")
  os.remove(Util.join(dir, "lua", "order", "extra.lua"))
  eq(verdict(), nil)
end)

--- How many of `events` are of `kind` ("start", "read").
local function count(events, kind)
  local n = 0
  for _, event in ipairs(events) do
    if event:sub(1, #kind + 1) == kind .. " " then
      n = n + 1
    end
  end
  return n
end

T.test("an error leaves no command running behind it and stops the verdicts", function()
  local names = { "e1", "e2", "e3", "e4", "e5" }
  local opts, spec = checkouts("errors", names, { require_revision_approval = true })
  T.load(spec, opts, names)
  local plugins = {}
  for i, name in ipairs(names) do
    plugins[i] = Config.plugins[name]
    eq(rawget(_G, "__" .. name), true, tostring(plugins[i]._.held_back or plugins[i]._.error))
  end
  eq(Strict.TOGETHER, 4)

  -- The callback raises at the first verdict, with three more plugins' commands under way.
  local verdicts, ok, err = 0, nil, nil
  local events, most, left = watch(function()
    ok, err = pcall(Strict.check_all, plugins, function()
      verdicts = verdicts + 1
      error("the callback raised", 0)
    end)
  end)
  eq(ok, false)
  eq(err, "the callback raised")
  eq(verdicts, 1, "no verdict after the error")
  eq(most, 12)
  eq(count(events, "start"), 12)
  eq(count(events, "read"), 12, "every started command was waited for")
  eq(left, 0)

  -- A start raises in the middle of the second plugin's check, as Git does when the operation
  -- lock is lost.
  verdicts = 0
  events, most, left = watch(function()
    ok, err = pcall(Strict.check_all, plugins, function()
      verdicts = verdicts + 1
    end)
  end, function(n)
    return n == 5 and "raises" or nil
  end)
  eq(ok, false)
  eq(err, "the start raised")
  eq(verdicts, 0)
  eq(most, 4)
  eq(count(events, "read"), 4, "the four that started were waited for")
  eq(left, 0)

  -- The same for one check on its own, which is what verifies a build.
  for _, case in ipairs({
    { nth = 2, how = "raises", err = "the start raised", reads = 1 },
    { nth = 3, how = "raises", err = "the start raised", reads = 2 },
    { nth = 1, how = "wait raises", err = "the wait raised", reads = 3 },
    { nth = 2, how = "wait raises", err = "the wait raised", reads = 3 },
  }) do
    local label = ("command %d %s"):format(case.nth, case.how)
    local clean
    local seen, _, behind = watch(function()
      ok, err = pcall(function()
        clean = Strict.clean(plugins[1])
      end)
    end, function(n)
      return n == case.nth and case.how or nil
    end)
    eq(ok, false, label)
    eq(err, case.err, label)
    eq(clean, nil, label)
    eq(count(seen, "read"), case.reads, label .. ": answers read")
    eq(behind, 0, label)
  end
  -- An error is no verdict: nothing was rejected, and the next check asks again.
  for _, plugin in ipairs(plugins) do
    eq(plugin._.lock_rejected, nil)
  end
  eq(Strict.check(plugins[1]), true)
end)

T.test("a stand-in for commands has the answer of a started command when the start returns", function()
  local backend = Process._backend
  local waits, execs = 0, 0
  local ok, err = pcall(function()
    -- One that stands in for started commands. A capped command is one of those.
    Process._backend = {
      start = function(_, o)
        return {
          wait = function()
            waits = waits + 1
            o.stdout("0123456789")
            return { ok = true, code = 0, timed_out = false }
          end,
        }
      end,
    }
    local pending = assert(Process.begin({ "anything" }, { max_stdout = 4 }))
    eq(waits, 1, "waited for when the start returns")
    local result = assert(pending:wait())
    eq(waits, 1)
    eq(result.stdout, "0123")
    eq(result.truncated, true)

    -- One that stands in for waited commands gets the options of a waited command.
    Process._backend = {
      exec = function(_, o)
        execs = execs + 1
        eq(o.wait, nil)
        eq(o.timeout, 5)
        return { ok = true, code = 0, stdout = "out", stderr = "", timed_out = false }
      end,
    }
    pending = assert(Process.begin({ "anything" }, { timeout = 5 }))
    eq(execs, 1, "run when the start returns")
    eq(assert(pending:wait()).stdout, "out")
    eq(execs, 1)

    -- One that has no answer gives no pending command.
    Process._backend = {
      exec = function()
        return nil, "no answer"
      end,
    }
    local none, why = Process.begin({ "anything" }, {})
    eq(none, nil)
    eq(why, "no answer")
  end)
  Process._backend = backend
  check(ok, tostring(err))
end)

-- Outside Rex there is no start: a command is run and has its answer.
if type(rex) == "table" then
  T.test("Rex gets a started command with the options of the same command when it is waited for", function()
    local argv = { Git.bin(), "--version" }
    local opts = {
      cwd = T.tmp,
      timeout = 5,
      env = { CLUTCH_TEST_TOGETHER = "1" },
      clear_env = false,
      stderr = false,
      text = false,
      stdin = "",
    }
    local waited, later
    local calls = rex_watch(function()
      waited = assert(Process.exec(argv, opts))
      later = assert(assert(Process.begin(argv, opts)):wait())
    end)
    eq(#calls, 2)
    eq(calls[1].kind, "exec")
    eq(calls[2].kind, "start")
    eq(table.concat(calls[2].argv, "\n"), table.concat(calls[1].argv, "\n"))
    for k, v in pairs(calls[1].opts) do
      eq(calls[2].opts[k], v, "option " .. k)
    end
    for k in pairs(calls[2].opts) do
      check(calls[1].opts[k] ~= nil, "an option the waited command doesn't have: " .. k)
    end
    eq(waited.ok, true, tostring(waited.stderr))
    for _, field in ipairs({ "ok", "code", "stdout", "stderr", "timed_out" }) do
      eq(later[field], waited[field], field)
    end
  end)

  T.test("a handle whose wait raises is waited for again before the error goes on", function()
    local opts, spec = checkouts("handle", { "handle" }, { require_revision_approval = true })
    T.load(spec, opts, { "handle" })
    local plugin = Config.plugins.handle
    eq(rawget(_G, "__handle"), true, tostring(plugin._.held_back or plugin._.error))
    -- The second command is the capped one.
    for nth = 1, 3 do
      local label = "command " .. nth
      local ok, err
      local _, events, _, left = rex_watch(function()
        ok, err = pcall(Strict.clean, plugin)
      end, nth)
      eq(ok, false, label)
      eq(err, "the handle raised", label)
      -- Rex was asked for the end of all three, the one that raised included.
      eq(table.concat(events, " "), "start start start wait wait wait", label)
      eq(left, 0, label)
    end
    eq(plugin._.lock_rejected, nil)
    eq(Strict.clean(plugin), true)
  end)
end

T.test("a load checks every approved plugin before any init, several at a time, and each again alone", function()
  local names = { "a1", "a2", "a3", "a4", "a5", "a6", "a7" }
  local opts, spec, commits = checkouts("many", names, { require_revision_approval = true }, { a7 = true })
  local root = opts.root
  -- a2 has a tracked edit, a4 has Lua that isn't committed, and a7 was never approved.
  assert(Fs.write_file(Util.join(root, "a2", "README.md"), "edited\n"))
  assert(Fs.write_file(Util.join(root, "a4", "lua", "a4", "extra.lua"), "return 1\n"))
  local want = {
    a2 = "Revision approval: plugin `a2` has uncommitted modifications",
    a4 = "Revision approval: plugin `a4` has Lua files that are not in the approved commit",
    a7 = "Revision approval required. Review this plugin on this host before continuing",
  }

  local together = Strict.TOGETHER
  --- One load with `n` plugins' checks under way at a time. Returns its events, the most
  --- commands under way, and how many events there were when the first `init` ran.
  local function load_with(n)
    Strict.TOGETHER = n
    local events, inits, first_init = {}, {}, nil
    local ok, err, most = pcall(function()
      local function load()
        on_init = function(name)
          inits[name] = true
          first_init = first_init or #events
        end
        T.load(spec, opts, names)
      end
      local at_rex
      local _, flying = watch(function()
        if type(rex) == "table" then
          local _
          _, _, at_rex = rex_watch(load)
        else
          load()
        end
      end, nil, events)
      -- Under Rex the commands themselves are under way, not only asked for.
      eq(at_rex or flying, flying, ("at Rex with %d at a time"):format(n))
      return nil, flying
    end)
    on_init = nil
    Strict.TOGETHER = together
    check(ok, tostring(err))
    for _, name in ipairs(names) do
      local p = Config.plugins[name]
      local label = ("%s with %d at a time"):format(name, n)
      eq(p._.held_back, want[name], label)
      eq(rawget(_G, "__" .. name), (not want[name]) and true or nil, label .. ": loaded")
      eq(p._.lock_verified, (not want[name]) and commits[name] or nil, label .. ": verified")
      eq(inits[name], (not want[name]) and true or nil, label .. ": init")
    end
    return events, most, first_init
  end

  -- One plugin at a time is what a loop over `Strict.check` does.
  local alone, most_alone = load_with(1)
  eq(most_alone, 3, "one plugin's commands at a time")
  -- Fewer than one is one: no answer is read before its commands start.
  local _, most_none = load_with(0)
  eq(most_none, 3, "never fewer than one plugin at a time")
  local events, most, first_init = load_with(3)
  eq(most, 9, "three plugins' commands at a time")
  -- The same commands, however many are under way.
  local sorted_alone, sorted = { unpack(alone) }, { unpack(events) }
  table.sort(sorted_alone)
  table.sort(sorted)
  eq(table.concat(sorted, "\n"), table.concat(sorted_alone, "\n"))

  -- Before any `init`: every approved plugin's three commands, each answer read, and several
  -- plugins' commands under way at once. a7 has no grant, so nothing is asked of its checkout.
  local starts, reads, open, overlapped = {}, {}, {}, false
  for i = 1, first_init do
    local kind, name = parts(events[i])
    if kind == "start" then
      starts[name] = (starts[name] or 0) + 1
      open[name] = true
      local under_way = 0
      for _ in pairs(open) do
        under_way = under_way + 1
      end
      overlapped = overlapped or under_way > 1
    elseif kind == "read" then
      reads[name] = (reads[name] or 0) + 1
      if reads[name] == 3 then
        open[name] = nil
      end
    end
  end
  for _, name in ipairs(names) do
    local n = name == "a7" and 0 or 3
    eq(starts[name] or 0, n, name .. ": commands started before any init")
    eq(reads[name] or 0, n, name .. ": answers read before any init")
  end
  check(overlapped, "several plugins' commands were under way before any init")

  -- After the first `init`: each plugin that loads is checked again, on its own. From its first
  -- command to its last answer no other plugin's command starts or is read, because another
  -- plugin's code may have run since.
  local current, own, later = nil, 0, {}
  for i = first_init + 1, #events do
    local kind, name = parts(events[i])
    if kind == "start" or kind == "read" then
      check(current == nil or current == name, "a check at a load ran beside another: " .. events[i])
      current = name
      own = own + 1
      later[name] = (later[name] or 0) + 1
      if own == 6 then
        current, own = nil, 0
      end
    end
  end
  for _, name in ipairs(names) do
    eq(later[name] or 0, want[name] and 0 or 6, name .. ": its own check at the load")
  end
end)

T.finish()
