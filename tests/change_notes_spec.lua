-- Every change a reload must pick up is noted the moment it happens, so an error raised later in
-- the operation (the operation lock lost, a late write failure) still reports it: through the API
-- the raised error carries it (Git.partially_changed), and bin/clutch.lua (Script.main) exits 1
-- with changed=true and reloads once. Covers Sync's nested steps, a submodule repair at the same
-- commit, clutch.rex's own swap, Clean, and Build.
--
--   tests/run.sh rex tests/change_notes_spec.lua
--   luajit tests/change_notes_spec.lua
--   lua5.4 tests/change_notes_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Builds = require("clutch.manage.builds")
local Config = require("clutch.core.config")
local Fixture = require("helpers.me_fixture")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Job = require("clutch.manage.job")
local Manage = require("clutch.manage")
local Oplock = require("clutch.manage.oplock")
local Script = require("clutch.script")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("change_notes")
local F = require("helpers.force").new(T)

io.stderr:write("Running clutch.rex change note tests in " .. _VERSION .. "...\n")

--- `v` as a Lua expression (strings, numbers, booleans, and tables of them).
local function serialize(v)
  if type(v) == "table" then
    local keys = {}
    for k in pairs(v) do
      keys[#keys + 1] = k
    end
    table.sort(keys, function(a, b)
      return tostring(a) < tostring(b)
    end)
    local parts = {}
    for _, k in ipairs(keys) do
      parts[#parts + 1] = "[" .. serialize(k) .. "] = " .. serialize(v[k])
    end
    return "{ " .. table.concat(parts, ", ") .. " }"
  elseif type(v) == "string" then
    return ("%q"):format(v)
  end
  return tostring(v)
end

--- Set up `spec` with `opts` as a config load would, and write a config file that does the same
--- for Script.main.
local function setup(base, spec, opts, modules)
  local config = Util.join(base, "script-config", "init.lua")
  Fs.write_file(config, 'require("clutch").setup(' .. serialize(spec) .. ", " .. serialize(opts) .. ")\n")
  T.load(spec, opts, modules or {})
  return config
end

--- An error that says the operation lost its lock (what `Oplock.ensure` raises then).
local function lost()
  error(Oplock.LOST .. " (injected)", 0)
end

--- Run `cmd` (an API call in mode "api", Script.main otherwise) inside `inject`, which installs
--- the failure and calls its argument. It must fail, and report `name` in `list`.
local function check(mode, cmd, config, args, inject, name, list)
  if mode == "api" then
    local ok, err
    inject(function()
      ok, err = pcall(Manage[cmd == "self-update" and "update" or cmd], args)
    end)
    T.assert_true(not ok, "the operation raised")
    local found
    for _, c in ipairs(Git.partially_changed(err) or {}) do
      if c.name == name and c.list == list then
        found = c
      end
    end
    T.assert_true(found, ("%s reported in %s: %s"):format(name, list, tostring(err)))
    return
  end
  local script_args = { cmd = cmd, config = config }
  for k, v in pairs(args or {}) do
    script_args[k] = v
  end
  local reloads, code = 0, nil
  inject(function()
    code = Script.main(script_args, {
      print = function() end,
      reload = function()
        reloads = reloads + 1
        return { reloaded = true }
      end,
    })
  end)
  local last = Job.last()
  T.assert_eq(code, 1, "the run failed: " .. tostring(last and last.summary))
  T.assert_eq(last.changed, true, "the status says something changed: " .. tostring(last.summary))
  T.assert_eq(reloads, 1, "reloaded once")
  T.assert_true(last.summary:find(name, 1, true), last.summary)
end

for _, mode in ipairs({ "api", "script" }) do
  T.test(mode .. ": a sync whose clean loses the lock still reports the plugin its install added", function()
    local base = Util.join(T.tmp, "sync-" .. mode)
    local repo = T.make_repo("sy" .. mode, "sy" .. mode)
    local opts = T.options(base)
    local name = "sy" .. mode
    local config = setup(base, { { url = repo.url, name = name, opts = {} } }, opts, { name })
    Fs.write_file(Util.join(opts.root, "stray", "file.txt"), "x\n")
    local armed = false
    check(mode, "sync", config, nil, function(run)
      F.patched(Manage, "clean", function(clean)
        return function(...)
          armed = true
          return clean(...)
        end
      end, function()
        F.patched(Oplock, "ensure", function(ensure)
          return function()
            if armed then
              lost()
            end
            return ensure()
          end
        end, run)
      end)
    end, name, "installed")
    T.assert_true(armed, "the clean step ran")
    T.assert_true(Fs.exists(Util.join(opts.root, name, ".git")), "installed")
    T.assert_true(Fs.exists(Util.join(opts.root, "stray")), "nothing cleaned")
  end)

  T.test(mode .. ": a clean that fails late still reports what it removed", function()
    local base = Util.join(T.tmp, "clean-" .. mode)
    local opts = T.options(base)
    local config = setup(base, {}, opts)
    local stray = Util.join(opts.root, "stray")
    Fs.write_file(Util.join(stray, "file.txt"), "x\n")
    check(mode, "clean", config, nil, function(run)
      F.patched(Builds, "adopt", function(adopt)
        return function(...)
          if not Fs.exists(stray) then
            error("builds.json: injected write failure", 0)
          end
          return adopt(...)
        end
      end, run)
    end, "stray", "removed")
    T.assert_true(not Fs.exists(stray), "removed")
  end)

  T.test(mode .. ": a build that fails late still reports what it built", function()
    local base = Util.join(T.tmp, "build-" .. mode)
    local name = "bd" .. mode
    local repo = T.make_repo(name, name)
    local opts = T.options(base)
    local config = setup(
      base,
      { { url = repo.url, name = name, opts = {}, build = "echo built >> built.txt" } },
      opts,
      { name }
    )
    T.assert_eq(#clutch.install().failed, 0)
    local out = Util.join(Config.plugins[name].dir, "built.txt")
    check(mode, "build", config, { force = true }, function(run)
      F.patched(Builds, "adopt", function(adopt)
        return function(...)
          if (Fs.read_file(out) or ""):gsub("[^\n]", "") == "\n\n" then
            error("builds.json: injected write failure", 0)
          end
          return adopt(...)
        end
      end, run)
    end, name, "built")
    T.assert_eq(Fs.read_file(out), "built\nbuilt\n", "built again")
  end)

  T.test(mode .. ": a submodule repair that loses the lock before its build still reports it", function()
    local base = Util.join(T.tmp, "sub-" .. mode)
    local name = "sm" .. mode
    local sub = T.make_repo("subsrc" .. mode, "subsrc" .. mode)
    local repo = T.make_repo(name, name)
    local opts = T.options(base)
    local spec = { { url = repo.url, name = name, opts = {}, build = "echo built >> built.txt" } }
    local config = setup(base, spec, opts, { name })
    T.assert_eq(#clutch.install().failed, 0)
    local dir = Config.plugins[name].dir
    Fs.write_file(
      Util.join(repo.work, ".gitmodules"),
      '[submodule "sub"]\n\tpath = sub\n\turl = file://' .. Util.join(T.tmp, "no-such-repo") .. "\n"
    )
    TestGit.run(repo.work, { "update-index", "--add", "--cacheinfo", "160000," .. sub.head() .. ",sub" })
    TestGit.run(repo.work, { "add", ".gitmodules" })
    TestGit.run(repo.work, { "commit", "-q", "-m", "add sub" })
    T.assert_true(#clutch.update().failed > 0, "the submodule can't be set up yet")
    T.assert_true(Git.submodules_incomplete(Config.plugins[name]), "marked")
    -- Make the submodule reachable: the next update repairs it at the same commit.
    local modules = Util.join(dir, ".git", "modules", "sub")
    TestGit.run(T.tmp, { "clone", "-q", "--bare", sub.work, modules })
    TestGit.run(T.tmp, { "--git-dir=" .. modules, "config", "core.bare", "false" })
    T.load(spec, opts, { name })
    local repaired = false
    check(mode, "update", config, nil, function(run)
      F.patched(Git, "update_submodules", function(update_submodules)
        return function(...)
          local a, b = update_submodules(...)
          repaired = a == true
          return a, b
        end
      end, function()
        F.patched(Oplock, "ensure", function(ensure)
          return function()
            if repaired then
              lost()
            end
            return ensure()
          end
        end, run)
      end)
    end, name, "updated")
    T.assert_true(repaired, "the submodules were set up")
    T.assert_true(not Git.submodules_incomplete(Config.plugins[name]), "the mark is gone")
  end)

  T.test(mode .. ": a self-update that loses the lock after the swap still reports clutch.rex", function()
    local fx = Fixture.new(Util.join(T.tmp, "me-" .. mode))
    local up = fx.upstream("clutch.rex")
    local base = Util.join(T.tmp, "me-" .. mode, "life")
    local opts = fx.options(base)
    local real_me = Config.me
    local me_dir = fx.clone(up.url, Util.join(opts.root, "clutch.rex"))
    Config.me = me_dir
    local ok, err = pcall(function()
      local config = setup(base, { { up.url } }, opts)
      local second = up.commit("return 2\n", "second")
      local guards = 0
      check(mode, "self-update", config, nil, function(run)
        F.patched(Fs, "swap_dir", function(swap_dir)
          return function(from, to, aside, guard, ...)
            -- The third fence is the one before removing the backup: the new checkout is in.
            return swap_dir(from, to, aside, function()
              guards = guards + 1
              if guards == 3 then
                lost()
              end
              return guard()
            end, ...)
          end
        end, run)
      end, "clutch.rex", "updated")
      T.assert_eq(guards, 3, "stopped at the fence before removing the backup")
      T.assert_eq(fx.head(me_dir), second, "swapped")
    end)
    Config.me = real_me
    if not ok then
      error(err, 0)
    end
  end)
end

T.finish()
