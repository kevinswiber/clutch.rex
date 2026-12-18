-- A captured spec and a live runtime can describe the same checkout differently.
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
local Script = require("clutch.script")
local Server = require("helpers.server")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.revision").new("runtime")
local eq, check = T.assert_eq, T.assert_true

local function entry(st, name)
  for _, p in ipairs(st.plugins) do
    if p.name == name then
      return p
    end
  end
  error("missing plugin " .. name)
end

T.test("capture is explicit and leaves activation unknown, even after a previous setup", function()
  local opts = T.options(Util.join(T.tmp, "capture"))
  local spec = {
    { name = "active", virtual = true, lazy = false },
    { name = "later", virtual = true, lazy = true },
    { name = "off", virtual = true, cond = false },
  }
  clutch.setup(spec, opts)
  local live = clutch.status()
  eq(live.status_source, "runtime")
  eq(live.runtime_observed, true)
  eq(entry(live, "active").activation, "active")
  eq(entry(live, "active").runtime_commit, nil)
  eq(entry(live, "clutch.rex").activation, "active")
  eq(entry(live, "clutch.rex").runtime_commit, nil)
  eq(entry(live, "later").activation, "on_demand")
  eq(entry(live, "off").activation, "disabled")
  local config = Util.join(opts.config_dir, "init.lua")
  assert(Fs.write_file(config, ("require('clutch').setup(%s,%s)"):format(Util.inspect(spec), Util.inspect(opts))))
  assert(Script.load_config(config))
  local captured = clutch.status()
  eq(captured.status_source, "spec")
  eq(captured.runtime_observed, false)
  for _, p in ipairs(captured.plugins) do
    eq(p.activation, "unknown")
    eq(p.runtime_commit, nil)
  end
  eq(entry(captured, "active").loaded, false, "legacy field")
  local text = Script.format("status", captured)
  check(text:find("clutch_status", 1, true), text)
  check(not Script.format("status", live):find("clutch_status", 1, true))
end)

T.test("a hold or config error takes precedence over the legacy loaded flag", function()
  local opts = T.options(Util.join(T.tmp, "failed"))
  clutch.setup({
    {
      name = "problem",
      virtual = true,
      lazy = false,
      config = function()
        error("deliberate config failure")
      end,
    },
  }, opts)
  local failed = entry(clutch.status(), "problem")
  check(failed.loaded and failed.error)
  eq(failed.activation, "failed")
  T.Config.plugins.problem._.held_back = "refusing further reads"
  local held = entry(clutch.status(), "problem")
  check(held.loaded and held.held_back)
  eq(held.activation, "held")
end)

local rex_bin, why_not = Server.find_rex()
if not rex_bin then
  io.stderr:write("  SKIP  scratch server: " .. why_not .. "\n")
else
  T.test("live status can still describe the earlier approved revision after a failed reload", function()
    local base = Util.join(T.tmp, "compare")
    local opts = T.options(base, { actions = { enabled = true }, security = { require_revision_approval = true } })
    local repo = T.make_repo("eager", "eager")
    local first = repo.head()
    local root = require("helpers.host").root(root_dir)
    local config = Util.join(opts.config_dir, "init.lua")
    local marker = Util.join(base, "active")
    local dir = Util.join(opts.root, "eager")
    Fs.mkdir_p(opts.root)
    TestGit.run(T.tmp, { "clone", "-q", repo.url, dir })
    local specs = {
      { name = "eager", url = repo.url, lazy = false, build = { "git", "--version" } },
      { name = "waiting", url = repo.url .. "-waiting", lazy = false },
      { name = "later", virtual = true, lazy = true },
      { name = "off", virtual = true, cond = false },
    }
    clutch.setup(specs, opts)
    local p = T.Config.plugins.eager
    T.grant(p, "current")
    local source = ([=[
      package.path = %q .. package.path
      local clutch = require("clutch")
      local spec = %s
      spec[1].config = function()
        local f = assert(io.open(%q, "a"))
        f:write("active\n")
        f:close()
      end
      if not clutch._script and io.open(%q) then error("deliberate reload failure") end
      clutch.setup(spec, %s)
    ]=]):format(
      root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;",
      Util.inspect(specs),
      marker,
      Util.join(dir, "break-reload"),
      Util.inspect(opts)
    )
    assert(Fs.write_file(config, source))
    Server.with(
      { rex = rex_bin, base = Util.join(base, "server"), config = config, env = { "GIT_ALLOW_PROTOCOL=file" } },
      function(server)
        local function script(cmd, fail)
          local args = { cmd = cmd, config = config, json = true, plugin = cmd ~= "status" and "eager" or nil }
          local res = assert(
            server.exec({ "do", Util.join(root, "bin", "clutch.lua"), "--args", assert(Util.json_encode(args)) }, 45)
          )
          eq(res.ok, not fail, res.stdout .. res.stderr)
          return assert(Util.json_decode(res.stdout), res.stdout .. res.stderr)
        end
        local function runtime()
          local res = assert(server.exec({ "do", "clutch_status", "--json" }, 20))
          check(res.ok, res.stdout .. res.stderr)
          local data = assert(Util.json_decode(res.stdout))
          return data.result or data
        end
        check(not Fs.present(marker))
        check(script("build").reload.reloaded)
        local live = runtime()
        local captured = script("status").result
        eq(Util.trim(assert(Fs.read_file(marker))), "active")
        eq(live.status_source, "runtime")
        eq(captured.status_source, "spec")
        eq(live.runtime_observed, true)
        eq(captured.runtime_observed, false)
        eq(entry(live, "eager").activation, "active")
        eq(entry(live, "waiting").activation, "held")
        eq(entry(live, "later").activation, "on_demand")
        eq(entry(live, "off").activation, "disabled")
        eq(entry(captured, "eager").activation, "unknown")
        eq(entry(captured, "eager").full_commit, first)
        eq(entry(live, "eager").runtime_commit, first)
        eq(entry(captured, "eager").runtime_commit, nil)
        local second = repo.commit("break-reload", "changed")
        T.grant(p, "update")
        local failed = script("update", true)
        eq(failed.ok, false)
        eq(failed.reload.reloaded, false)
        local still_running = runtime()
        eq(entry(still_running, "later").runtime_commit, nil)
        local old = entry(still_running, "eager")
        eq(old.full_commit, second, "fresh checkout state")
        eq(old.runtime_commit, first, "older config is still active")
        eq(old.activation, "active")
        eq(Util.trim(assert(Fs.read_file(marker))), "active")
      end
    )
  end)
end
T.finish()
