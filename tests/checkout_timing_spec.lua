-- Give the real checks predictable durations. The checks of two plugins overlap,
-- and the checks for metadata include a checkout check and a blob read.
local script_path = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("\\", "/")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir
  .. "/lua/?.lua;"
  .. root_dir
  .. "/lua/?/init.lua;"
  .. root_dir
  .. "/tests/?.lua;"
  .. package.path

local Builds = require("clutch.manage.builds")
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.revision").new("checkout_timing")
local eq, check = T.assert_eq, T.assert_true

-- A synchronous Git command takes 1 ms. A command started now finishes in
-- 10 ms, however many others are started before the first wait.
local function with_clock(fn, tick)
  local exec, now = Git.exec, Util.now_ms
  local symlink, incomplete, needs = Fs.is_symlink, Git.incomplete_reason, Builds.needs_build
  local clock = { time = 0, open = 0, peak = 0, probes = 0 }
  Util.now_ms = function()
    clock.time = clock.time + (tick or 0)
    return clock.time
  end
  Fs.is_symlink = function(path)
    clock.probes = clock.probes + 1
    clock.time = clock.time + 7
    return symlink(path)
  end
  Git.incomplete_reason = function(plugin)
    clock.time = clock.time + 3
    return incomplete(plugin)
  end
  Builds.needs_build = function(...)
    clock.time = clock.time + 11
    return needs(...)
  end
  Git.exec = function(args, opts)
    local result, err = exec(args, opts)
    if not result or not opts or opts.wait ~= false then
      clock.time = clock.time + 1
      return result, err
    end
    local ready = clock.time + 10
    clock.open = clock.open + 1
    clock.peak = math.max(clock.peak, clock.open)
    return {
      wait = function()
        clock.time = math.max(clock.time, ready)
        clock.open = clock.open - 1
        return result:wait()
      end,
    }
  end
  local ok, err = pcall(fn, clock)
  Git.exec, Util.now_ms = exec, now
  Fs.is_symlink, Git.incomplete_reason, Builds.needs_build = symlink, incomplete, needs
  check(ok, tostring(err))
  eq(clock.open, 0)
end

T.test("setup counts overlapping checkout checks once and keeps hooks and later loads out", function()
  local opts = T.options(T.tmp, { security = { require_revision_approval = true } })
  local spec = {}
  Config.setup(opts)
  for _, name in ipairs({ "first", "later" }) do
    local url, commit = T.checkout(opts, name, { ["clutch.lua"] = "return {}" })
    local plugin = { name = name, url = url, lazy = name == "later" }
    T.approve_at(plugin, commit)
    spec[#spec + 1] = plugin
  end

  with_clock(function(clock)
    local during
    spec[1].init = function()
      during = clutch.profile().checkout_checks_ms
      clock.time = clock.time + 100
    end
    spec[1].config = function()
      clock.time = clock.time + 200
    end
    T.load(spec, opts, {})
    eq(clock.probes, 2, "metadata classified each checkout once")
    eq(clock.peak, 6, "both pre-init checks overlapped")
    eq(during, nil, "a partial setup has no timing to report")
    local profile = clutch.profile()
    eq(profile.setup_ms, clock.time)
    eq(#profile.plugins, 1)
    eq(profile.plugins[1].time_ms, 200)
    local elapsed = clock.time - 300
    check(elapsed > 0)
    eq(profile.checkout_checks_ms, elapsed, "only elapsed checkout time belongs in the total")
    clutch.load("later")
    eq(#clutch.stats().plugins, 2)
    check(clock.time > profile.setup_ms, "the lazy check actually ran")
    eq(clutch.profile().checkout_checks_ms, elapsed)
    local health = clutch.health()
    eq(health.checkout_checks_ms, elapsed)
    local detail
    for _, item in ipairs(health.checks) do
      if item.label == "checkout checks" then
        eq(item.level, "info")
        detail = item.detail
      end
    end
    check(detail and detail:find(("%.2fms"):format(elapsed), 1, true), tostring(detail))
    eq(clutch.profile().checkout_checks_ms, elapsed)
  end)

  T.load({}, T.options(T.tmp), {})
  eq(clutch.profile().checkout_checks_ms, nil, "disabling checks cleared the timing")
  eq(clutch.health().checkout_checks_ms, nil)
end)

T.test("strict mode counts a refused activation even when no plugin loads", function()
  local opts = T.options(Util.join(T.tmp, "strict"), { security = { strict_lockfile = true } })
  local url, commit = T.checkout(opts, "locked", { ["README.md"] = "original" })
  local pin = { locked = { url = url, branch = "main", commit = commit } }
  assert(Fs.write_file(opts.lockfile, assert(Util.json_encode(pin))))
  assert(Fs.write_file(Util.join(opts.root, "locked", "README.md"), "edited"))
  with_clock(function(clock)
    T.load({ { name = "locked", url = url } }, opts, {})
    local profile = clutch.stats()
    check(Config.plugins.locked._.lock_rejected)
    eq(#profile.plugins, 0)
    eq(clock.peak, 2, "both status commands ran")
    eq(profile.checkout_checks_ms, clock.time)
  end)
end)

T.test("an incomplete checkout can be refused before metadata or Git runs", function()
  local opts = T.options(Util.join(T.tmp, "incomplete"), {
    security = { strict_lockfile = true },
    pkg = { enabled = false },
  })
  local dir = Util.join(opts.root, "busy", ".git")
  assert(Fs.write_file(Util.join(dir, "HEAD"), "ref: refs/heads/main\n"))
  assert(Fs.write_file(Util.join(dir, Git.DISCARD_RECORD), "pending"))
  with_clock(function(clock)
    T.load({ { name = "busy", url = "file:///nowhere/busy" } }, opts, {})
    eq(Config.plugins.busy._.held_back, Git.DISCARD_INCOMPLETE)
    eq(clock.time, 3)
    eq(clutch.stats().checkout_checks_ms, clock.time)
  end)
end)

T.test("a directory identified as a local link contributes no checkout time", function()
  local base = Util.join(T.tmp, "linked")
  local opts = T.options(base, { security = { strict_lockfile = true } })
  local target = Util.join(base, "local")
  assert(Fs.mkdir_p(opts.root))
  assert(Fs.mkdir_p(target))
  require("helpers.host").dir_link(target, Util.join(opts.root, "linked"))
  with_clock(function(clock)
    T.load({ { name = "linked", url = "file:///nowhere/linked" } }, opts, {})
    eq(clock.probes, 1)
    check(Config.plugins.linked._.is_local)
    eq(#clutch.stats().plugins, 1)
    eq(clutch.stats().checkout_checks_ms, 0)
  end, 1)
end)

T.test("local and virtual plugins cost no checks, a build decision counts even before the batch", function()
  local dir = Util.join(T.tmp, "local")
  Fs.mkdir_p(dir)
  local opts = T.options(Util.join(T.tmp, "build"), {
    security = { require_revision_approval = true },
    pkg = { enabled = false },
  })
  local url, commit = T.checkout(opts, "built", { ["README.md"] = "needs a build" })
  local plugin = { name = "built", url = url, build = "make" }
  Config.setup(opts)
  T.approve_at(plugin, commit)
  -- Advance the clock on every read to detect even an empty batch timed by mistake.
  with_clock(function()
    T.load({ { name = "local", dir = dir }, { name = "virtual", virtual = true } }, opts, {})
    eq(#clutch.stats().plugins, 2)
    eq(clutch.stats().checkout_checks_ms, 0)
  end, 1)
  with_clock(function(clock)
    T.load({ plugin }, opts, {})
    check(Config.plugins.built._.needs_build)
    eq(#clutch.stats().plugins, 0)
    check(clock.time >= 14, "checked for an incomplete checkout and a missing build")
    eq(clutch.stats().checkout_checks_ms, clock.time)
  end)
end)

T.finish()
