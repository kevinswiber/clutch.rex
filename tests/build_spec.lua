-- Build tracking: build records in <state_dir>/builds.json, holding back a plugin whose build
-- failed, which plugins `cmd=build` builds (only those that need it, those whose build spec
-- changed, and all of them with force), and build records written before the work they guard. Build
-- tracking at config load is in tests/build_load_spec.lua.
--
--   tests/run.sh rex tests/build_spec.lua
--   luajit tests/build_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Report = require("clutch.report")
local Script = require("clutch.script")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("build")
local marks = _G --[[@as table<string, any>]] -- markers set by plugin code that tests load

io.stderr:write("Running clutch.rex build tracking tests in " .. _VERSION .. "...\n")

T.test("records builds; a failed build at a new commit holds the plugin back until it builds", function()
  local repo = T.make_repo("alpha", "alpha")
  local base = Util.join(T.tmp, "hold")
  local opts = T.options(base)
  -- The build fails while the repo contains a file named `broken`.
  local spec = { { url = repo.url, name = "alpha", opts = {}, build = "test ! -f broken" } }

  T.load(spec, opts, { "alpha" })
  local inst = clutch.install()
  T.assert_eq(#inst.failed, 0, Util.inspect(inst.failed))
  T.assert_eq(inst.built[1], "alpha")
  local rec = T.records(opts).alpha
  T.assert_true(rec, "record written after install")
  T.assert_eq(rec.commit, repo.head(), "record has the installed commit")
  T.assert_eq(rec.ok, true)
  T.assert_eq(rec.build, "test ! -f broken", "record has the build spec")
  T.assert_true(type(rec.time) == "number")
  T.assert_eq(Git.head_commit(Config.plugins.alpha.dir), Git.info(Config.plugins.alpha.dir).commit)

  T.load(spec, opts, { "alpha" })
  T.assert_true(marks.__alpha, "built plugin loads")
  T.assert_eq(Config.plugins.alpha._.needs_build, nil)

  local bad = repo.commit("broken", "1\n")
  local upd = clutch.update()
  T.assert_eq(#upd.failed, 1, Util.inspect(upd))
  rec = T.records(opts).alpha
  T.assert_eq(rec.commit, bad, "record moves to the new commit")
  T.assert_eq(rec.ok, false)
  T.assert_true(rec.error and rec.error ~= "", "record keeps the error")

  T.load(spec, opts, { "alpha" })
  T.assert_eq(marks.__alpha, nil, "held back: setup() never ran")
  T.assert_true(not Config.plugins.alpha._.loaded, "held back: not loaded")
  T.assert_eq(Config.plugins.alpha._.needs_build, "the last build failed")
  T.assert_true(not pcall(require, "alpha"), "held back: its modules don't load on require")

  local st = T.status_of("alpha")
  T.assert_eq(st.needs_build, "the last build failed")
  T.assert_eq(st.held_back, true)
  T.assert_eq(st.held_back_reason, "the last build failed")
  T.assert_true(st.build and st.build.error, "status shows the last build error")
  local warned = false
  for _, c in ipairs(clutch.health().checks) do
    if c.label == "alpha" and c.detail:find("needs build", 1, true) then
      warned = true
    end
  end
  T.assert_true(warned, "health warns")
  local ver = clutch.verify()
  T.assert_eq(ver.ok, false, "verify reports the pending build")
  local text = Script.format("status", clutch.status())
  T.assert_true(text:find("not loaded, needs build: the last build failed", 1, true), text)
  text = Script.format("build", clutch.build({ plugins = "nope" }))
  T.assert_true(text:find("nope: Unknown plugin", 1, true), text)
  T.assert_true(Script.format("build", { built = {} }):find("nothing to do", 1, true))

  -- Fixed upstream: sync updates and builds, and the plugin loads again.
  local good = repo.commit("broken", nil)
  local sync = clutch.sync()
  T.assert_eq(#sync.update.failed, 0, Util.inspect(sync.update.failed))
  T.assert_eq(#sync.build.built, 0, "update built it; sync doesn't build it twice")
  rec = T.records(opts).alpha
  T.assert_eq(rec.commit, good)
  T.assert_eq(rec.ok, true)
  T.assert_eq(rec.error, nil)

  -- Built, but this config load held it back and hasn't been replaced: the build is no longer
  -- owed, the plugin still isn't loaded, and the Status report doesn't call it healthy.
  st = T.status_of("alpha")
  T.assert_eq(st.needs_build, nil)
  T.assert_eq(st.loaded, false)
  T.assert_eq(st.held_back, true)
  T.assert_eq(st.held_back_reason, "the last build failed")
  local view = Report.view("status", clutch.status())
  local shown = {}
  for _, item in ipairs(view.items) do
    shown[#shown + 1] = type(item) == "table" and item.text or item
  end
  local listed = table.concat(shown, "\n")
  T.assert_true(listed:find("  held back  alpha", 1, true), listed)
  T.assert_true(
    listed:find(
      "not loaded: what held it back is gone (the last build failed): run Plugins: Reload Rex Config",
      1,
      true
    ),
    listed
  )
  T.assert_eq(view.mark, "warn")
  view = Report.view("status", clutch.status(), { plugin = "alpha" })
  T.assert_eq(view.headline, "Not loaded until the Rex config reloads")

  T.load(spec, opts, { "alpha" })
  T.assert_true(marks.__alpha, "loads after a good build")
  st = T.status_of("alpha")
  T.assert_eq(st.held_back, false)
  T.assert_eq(st.held_back_reason, nil)
end)

T.test("cmd=build builds only what needs it; a changed build spec needs a build; force rebuilds all", function()
  local repo_b = T.make_repo("beta", "beta")
  local repo_g = T.make_repo("gamma", "gamma")
  local base = Util.join(T.tmp, "select")
  local opts = T.options(base)
  local counts = { beta = 0, gamma = 0 }
  local function counter(name)
    return function()
      counts[name] = counts[name] + 1
    end
  end
  local spec = {
    { url = repo_b.url, name = "beta", opts = {}, build = counter("beta") },
    { url = repo_g.url, name = "gamma", opts = {}, build = counter("gamma") },
  }
  T.load(spec, opts, { "beta", "gamma" })
  clutch.install()
  T.assert_eq(counts.beta, 1)
  T.assert_eq(counts.gamma, 1)
  T.assert_eq(T.records(opts).gamma.build, "function")

  local res = clutch.build()
  T.assert_eq(#res.built, 0, "nothing needs a build")
  T.assert_eq(#res.up_to_date, 2)
  T.assert_eq(counts.beta + counts.gamma, 2)
  local text = Script.format("build", res)
  T.assert_true(text:find("2 already built for their commit", 1, true), text)

  -- gamma's build step changes: it needs a build and is held back; beta still loads.
  local shell = Util.norm(assert(require("clutch.manage.git").shell()))
  local spec2 = {
    spec[1],
    { url = repo_g.url, name = "gamma", opts = {}, build = { shell, "-c", "true" } },
  }
  T.load(spec2, opts, { "beta", "gamma" })
  T.assert_true(marks.__beta, "beta loads")
  T.assert_eq(marks.__gamma, nil, "gamma held back")
  T.assert_eq(Config.plugins.gamma._.needs_build, "the build step changed since the last build")

  res = clutch.build()
  T.assert_eq(table.concat(res.built, ","), "gamma", "builds only gamma")
  T.assert_eq(counts.beta, 1, "beta not rebuilt")
  T.assert_eq(T.records(opts).gamma.build, 'argv: "' .. shell .. '" "-c" "true"')
  T.load(spec2, opts, { "beta", "gamma" })
  T.assert_true(marks.__gamma, "gamma loads after its build")

  res = clutch.build({ force = true })
  T.assert_eq(#res.built, 2, "force rebuilds every plugin with a build")
  T.assert_eq(counts.beta, 2)

  res = clutch.build({ plugins = "beta" })
  T.assert_eq(table.concat(res.built, ","), "beta", "naming a plugin builds it")
  T.assert_eq(counts.beta, 3)
end)

T.test("install doesn't move a checkout into place when its pending build record can't be saved", function()
  local repo = T.make_repo("uw", "uw")
  local opts = T.options(Util.join(T.tmp, "uw"))
  local builds = 0
  T.load({
    {
      url = repo.url,
      name = "uw",
      opts = {},
      build = function()
        builds = builds + 1
      end,
    },
  }, opts, { "uw" })
  local res
  require("helpers.force").new(T).patched(Fs, "write_file", function(write)
    return function(path, ...)
      if path == Util.join(opts.state_dir, "builds.json") then
        return false, "injected write failure"
      end
      return write(path, ...)
    end
  end, function()
    res = clutch.install()
  end)
  T.assert_eq(#res.installed, 0, Util.inspect(res))
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(res.failed[1].error:find("build record", 1, true), res.failed[1].error)
  T.assert_true(not Fs.exists(Config.plugins.uw.dir), "checkout not moved into place")
  T.assert_eq(builds, 0)
  for _, e in ipairs(Fs.list_dir(opts.root)) do
    T.assert_true(e.name:sub(1, 9) ~= ".staging-", "staging removed: " .. e.name)
  end
end)

T.test("a rebuild at the same commit marks the plugin unbuilt while the build runs", function()
  local repo = T.make_repo("rb", "rb")
  local opts = T.options(Util.join(T.tmp, "rb"))
  local seen
  T.load({
    {
      url = repo.url,
      name = "rb",
      opts = {},
      build = function()
        seen = T.records(opts).rb
      end,
    },
  }, opts, { "rb" })
  T.assert_eq(#clutch.install().failed, 0)
  T.assert_eq(T.records(opts).rb.ok, true)
  seen = nil
  local res = clutch.build({ plugins = { "rb" } })
  T.assert_eq(#res.built, 1, Util.inspect(res))
  T.assert_true(seen and seen.pending == true and seen.ok == false, Util.inspect(seen))
  T.assert_eq(T.records(opts).rb.ok, true)
end)

T.test("a build whose result can't be saved is reported as failed", function()
  local repo = T.make_repo("rw", "rw")
  local opts = T.options(Util.join(T.tmp, "rw"))
  local path = Util.join(opts.state_dir, "builds.json")
  local break_state = false
  T.load({
    {
      url = repo.url,
      name = "rw",
      opts = {},
      build = function()
        if break_state then
          -- The build itself succeeds, but the record written after it can't be.
          os.remove(path)
          Fs.mkdir_p(path)
        end
      end,
    },
  }, opts, { "rw" })
  T.assert_eq(#clutch.install().failed, 0)
  break_state = true
  local res = clutch.build({ plugins = { "rw" } })
  Fs.rm_rf(path)
  T.assert_eq(#res.built, 0, Util.inspect(res))
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(res.failed[1].error:find("build record", 1, true), res.failed[1].error)
end)

T.test("a build record that can't be saved isn't saved by a later write either", function()
  local Builds = require("clutch.manage.builds")
  local opts = T.options(Util.join(T.tmp, "rs"))
  T.load({}, opts, {})
  local plugin = { name = "rs", build = "true" }
  T.assert_true(Builds.pending(plugin, string.rep("a", 40)))
  local save = Builds.save
  Builds.save = function()
    return false, "injected failure"
  end
  local ok, saved = pcall(Builds.record, plugin, string.rep("a", 40), true)
  Builds.save = save
  T.assert_true(ok, tostring(saved))
  T.assert_eq(saved, false)
  T.assert_eq(Builds.get("rs").pending, true, "the pending record is back in memory")
  -- A later write in the same run saves the pending record, not the lost success.
  T.assert_true(Builds.pending({ name = "other", build = "true" }, string.rep("b", 40)))
  T.assert_eq(T.records(opts).rs.pending, true, Util.inspect(T.records(opts)))
end)

T.test("builds.json with an entry that isn't a table is invalid: it holds back, and nothing writes over it", function()
  local Builds = require("clutch.manage.builds")
  local repo = T.make_repo("sc", "sc")
  local opts = T.options(Util.join(T.tmp, "sc"))
  local spec = { { url = repo.url, name = "sc", opts = {}, build = "true" } }
  T.load(spec, opts, { "sc" })
  T.assert_eq(#clutch.install().failed, 0)
  local path = Util.join(opts.state_dir, "builds.json")
  -- Scalar entries, and a document that is no table at all.
  local contents = { '{"sc":true}\n', '{"sc":1}\n', '{"sc":"built"}\n', "null\n", "true\n" }
  if type(rex) == "table" then
    -- Rex's decoder checks the syntax too. A standalone Lua's is lenient, as it was before.
    contents[#contents + 1] = '{"sc":{"seq":01}}\n'
    contents[#contents + 1] = '{"sc":{"ok":true},}\n'
  end
  for _, content in ipairs(contents) do
    assert(Fs.write_file(path, content))
    Builds.reset()

    local records, err = Builds.read_disk()
    T.assert_eq(records, nil, content)
    T.assert_true(err and err:find("invalid build records", 1, true), content .. tostring(err))

    -- The config load's hold-back check reads the same file.
    marks.__sc = nil
    local ok, load_err = pcall(T.load, spec, opts, { "sc" })
    T.assert_true(ok, content .. tostring(load_err))
    local reason = Config.plugins.sc._.held_back
    T.assert_true(reason and reason:find("Could not read build records", 1, true), content .. tostring(reason))
    T.assert_eq(marks.__sc, nil, content .. "held back: setup() never ran")

    -- So does an operation: it neither adopts the plugin nor writes over the file.
    Builds.reset()
    local nok, needs = pcall(Builds.needs_build, Config.plugins.sc, repo.head())
    T.assert_true(nok, content .. tostring(needs))
    T.assert_true(needs and needs:find("Could not read build records", 1, true), content .. tostring(needs))
    local aok, aerr = pcall(Builds.adopt)
    T.assert_eq(aok, false, content .. "adoption stops on the unreadable file")
    T.assert_true(tostring(aerr):find("Could not read build records", 1, true), content .. tostring(aerr))
    T.assert_eq(Builds.records.sc, nil, content .. "nothing adopted")
    local saved, save_err = Builds.save()
    T.assert_eq(saved, false, content)
    T.assert_true(save_err and save_err:find("invalid build records", 1, true), content .. tostring(save_err))
    T.assert_eq(Fs.read_file(path), content)
  end
end)

T.test("builds.json: an empty list is no records, and a null entry or field is absent", function()
  local Builds = require("clutch.manage.builds")
  local opts = T.options(Util.join(T.tmp, "nullfield"))
  T.load({}, opts, {})
  local path = Util.join(opts.state_dir, "builds.json")
  assert(Fs.write_file(path, "[]\n"))
  local records, err = Builds.read_disk()
  T.assert_eq(err, nil)
  records = assert(records)
  T.assert_eq(next(records), nil, Util.inspect(records))

  local commit = string.rep("a", 40)
  assert(Fs.write_file(path, '{"nf":{"commit":"' .. commit .. '","ok":true,"seq":null,"error":null}}\n'))
  records, err = Builds.read_disk()
  T.assert_eq(err, nil)
  local rec = assert(records).nf
  T.assert_eq(rec.commit, commit)
  T.assert_eq(rec.ok, true)
  T.assert_eq(rawget(rec, "seq"), nil, "a null field is absent")
  T.assert_eq(rawget(rec, "error"), nil, "a null field is absent")
  T.assert_eq(Builds.seq(rec), nil)

  -- An entry that is `null` is no record, as a missing one.
  assert(Fs.write_file(path, '{"nf":null}\n'))
  records, err = Builds.read_disk()
  T.assert_eq(err, nil)
  T.assert_eq(assert(records).nf, nil)
end)

T.finish()
