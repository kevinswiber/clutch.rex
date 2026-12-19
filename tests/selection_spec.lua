-- A named operation must resolve the entire selection before changing anything.
local script_path = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("\\", "/")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir
  .. "/lua/?.lua;"
  .. root_dir
  .. "/lua/?/init.lua;"
  .. root_dir
  .. "/tests/?.lua;"
  .. package.path

local clutch = require("clutch")
local Fs = require("clutch.core.fs")
local Script = require("clutch.script")
local Util = require("clutch.core.util")
local T = require("helpers.build").new("selection")
local eq, check = T.assert_eq, T.assert_true

T.test("case variants name one plugin in Install, Check, Update, Verify and Restore", function()
  local opts = T.options(Util.join(T.tmp, "case"))
  local one, two = T.make_repo("one", "sample"), T.make_repo("two", "other")
  clutch.setup({
    { name = "Sample.rex", url = one.url, lazy = true },
    { name = "other", url = two.url, lazy = true },
  }, opts)
  local names = { "sample.rex", "SAMPLE.rex" }
  local installed = clutch.install({ plugins = names })
  eq(#installed.installed, 1, Util.inspect(installed))
  eq(installed.installed[1].name, "Sample.rex")
  local first = assert(Fs.read_file(opts.lockfile))
  local second = one.commit("new", "candidate")
  local status = clutch.check({ plugins = names })
  eq(#status.updates, 1)
  eq(status.updates[1].name, "Sample.rex")
  local updated = clutch.update({ plugins = names })
  eq(#updated.updated, 1, Util.inspect(updated))
  eq(Util.json_decode(assert(Fs.read_file(opts.lockfile)))["Sample.rex"].commit, second)
  eq(clutch.verify({ plugins = names }).verified[1].name, "Sample.rex")
  assert(Fs.write_file(opts.lockfile, first))
  eq(clutch.restore({ plugins = "SAMPLE.REX" }).restored[1].name, "Sample.rex")
  check(not Fs.present(Util.join(opts.root, "other")))
  eq(names[1], "sample.rex", "caller's selection is unchanged")
end)

T.test("a typo stops even a mixed Sync before installation, cleanup, builds or pin writes", function()
  local opts = T.options(Util.join(T.tmp, "mixed"))
  local repo = T.make_repo("missing", "missing")
  local count = 0
  local dir = Util.join(opts.root, "localplugin")
  Fs.mkdir_p(dir)
  local stray = Util.join(opts.root, "stray")
  Fs.mkdir_p(stray)
  clutch.setup({
    { name = "Missing", url = repo.url, lazy = true },
    {
      name = "localplugin",
      dir = dir,
      lazy = true,
      build = function()
        count = count + 1
      end,
    },
  }, opts)
  for _, cmd in ipairs({ "sync", "install", "build", "update", "restore", "check", "verify" }) do
    local result = clutch[cmd]({ plugins = { "localplugin", "Missing", "typo.rex", "absent" } })
    check(result.invalid_selection, cmd)
    check(Script.failed(cmd, result), cmd .. " " .. Util.inspect(result))
    local text = Script.format(cmd, result)
    check(text:find("typo.rex", 1, true) and text:find("absent", 1, true), text)
    eq(#(result.changes or {}), 0, cmd)
    check(Fs.present(stray), cmd)
    check(not Fs.present(Util.join(opts.root, "Missing")), cmd)
    check(not Fs.present(opts.lockfile), cmd)
    eq(count, 0, cmd)
  end
  local built = clutch.build({ plugins = { "LOCALPLUGIN", "localplugin" } })
  eq(#built.built, 1, Util.inspect(built))
  eq(count, 1)
end)

T.test("empty or malformed Lua filters never select everything or start Sync cleanup", function()
  local opts = T.options(Util.join(T.tmp, "invalid"))
  local stray = Util.join(opts.root, "keep")
  Fs.mkdir_p(stray)
  clutch.setup({ { name = "item", virtual = true } }, opts)
  for _, names in ipairs({ false, 42, "", {}, { true }, { item = true }, { [2] = "item" }, { "item", "a\nb" } }) do
    local result = clutch.sync({ plugins = names })
    check(Script.failed("sync", result), Util.inspect(names))
    check(Fs.present(stray))
    check(not Fs.present(opts.lockfile))
  end
  local result = clutch.check({ plugins = "CLUTCH.REX" })
  eq(result.skipped[1], "clutch.rex")
  check(result.self_skipped)
  eq(#clutch.install({ plugins = "CLUTCH.REX" }).failed, 1)
  eq(#clutch.build({ plugins = "Clutch.rex" }).failed, 1)
end)

T.finish()
