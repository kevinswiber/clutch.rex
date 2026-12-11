-- The evidence recovery takes a file back on: the raw hash of the bytes the interrupted run's
-- checkout was about to write, recorded before it wrote them. A file that now renders the same
-- under changed conversion settings (a smudge filter, line endings) is not enough; a run killed
-- during its checkout is still finished automatically when the settings are unchanged.
--
--   tests/run.sh rex tests/force_evidence_spec.lua
--   luajit tests/force_evidence_spec.lua
--   lua5.4 tests/force_evidence_spec.lua

local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir .. "/lua/?.lua;" .. root_dir .. "/lua/?/init.lua;" .. package.path
package.path = root_dir .. "/tests/?.lua;" .. package.path

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.build").new("force_evidence")
local F = require("helpers.force").new(T)

io.stderr:write("Running clutch.rex force evidence tests in " .. _VERSION .. "...\n")

-- Each case: attributes committed before install, config before the interrupted run, the file
-- upstream adds, what the run writes, and the user's edit plus a settings change after which
-- the recorded blob renders as that edit.
local cases = {
  smudge = {
    attributes = "*.txt filter=day\n",
    config = {
      { "filter.day.smudge", "sed s/@/Monday/" },
      { "filter.day.clean", "sed -e s/Monday/@/ -e s/Tuesday/@/" },
    },
    content = "Build: @\n",
    written = "Build: Monday\n",
    edit = "Build: Tuesday\n",
    after = { { "filter.day.smudge", "sed s/@/Tuesday/" } },
  },
  eol = {
    attributes = "*.txt text\n",
    config = { { "core.autocrlf", "false" }, { "core.eol", "crlf" } },
    content = "one\ntwo\n",
    written = "one\r\ntwo\r\n",
    edit = "one\ntwo\n",
    after = { { "core.eol", "lf" } },
  },
}

local function configure(dir, list)
  for _, kv in ipairs(list) do
    TestGit.run(dir, { "config", kv[1], kv[2] })
  end
end

--- Install, add `b.txt` upstream, and interrupt a forced update to it (`interrupt(dir)`).
local function interrupted(name, case, interrupt)
  local repo, dir, file = F.installed(name, { [".gitattributes"] = case.attributes })
  configure(dir, case.config)
  local before = Git.head_commit(dir)
  repo.commit("b.txt", case.content)
  Fs.write_file(file, "return 'edit'\n")
  interrupt(dir)
  local path = Util.join(dir, "b.txt")
  T.assert_eq(Fs.read_file(path), case.written, "what the checkout wrote")
  return repo, dir, path, before
end

for _, kind in ipairs({ "smudge", "eol" }) do
  local case = cases[kind]

  T.test("recovery leaves an edit that renders as the recorded file after a " .. kind .. " change", function()
    local name = "ev" .. kind
    local repo, dir, path, before = interrupted(name, case, F.interrupted_update)
    Fs.write_file(path, case.edit)
    configure(dir, case.after)
    local target = repo.commit("b.txt", nil)
    local res = clutch.update({ force = true })
    T.assert_eq(#res.failed, 1, Util.inspect(res))
    local err = res.failed[1].error
    T.assert_true(err:find("b.txt", 1, true) and err:find("nothing changed", 1, true), err)
    T.assert_eq(Fs.read_file(path), case.edit, "the edit is still there")
    T.assert_eq(Git.incomplete_reason(Config.plugins[name]), Git.DISCARD_INCOMPLETE, "held back")
    T.assert_eq(Git.head_commit(dir), before)
    F.assert_cleaned_up(dir)
    os.remove(path)
    res = clutch.update({ force = true })
    T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
    T.assert_eq(Git.head_commit(dir), target)
  end)
end

--- A forced update whose private checkout is killed after writing the files, before it wrote
--- its index.
local function killed_in_checkout(dir)
  F.patched(Git, "exec", function(exec)
    return function(args, opts)
      local env = opts and opts.env
      if args[1] == "checkout" and env and env.GIT_DIR then
        local saved = Fs.read_file(env.GIT_INDEX_FILE)
        exec(args, opts)
        Fs.write_file(env.GIT_INDEX_FILE, saved)
        return { ok = false, code = 137, stdout = "", stderr = "killed" }
      end
      return exec(args, opts)
    end
  end, function()
    local res = clutch.update({ force = true })
    T.assert_eq(#res.failed, 1, Util.inspect(res))
  end)
  F.assert_cleaned_up(dir)
end

for _, kind in ipairs({ "smudge", "eol" }) do
  T.test("a checkout killed partway with " .. kind .. " conversion is finished automatically", function()
    local name = "ek" .. kind
    local repo, dir, path, before = interrupted(name, cases[kind], killed_in_checkout)
    local target = repo.commit("b.txt", nil)
    F.assert_recovers(dir, before, target, name)
    T.assert_true(not Fs.exists(path), "removed with the path upstream dropped")
  end)
end

T.test("a record without raw hashes leaves the file to the user", function()
  local name = "eo"
  local repo, dir, file = F.installed(name)
  repo.commit("b.txt", "plain\n")
  Fs.write_file(file, "return 'edit'\n")
  F.interrupted_update(dir)
  -- A record as written before raw hashes: drop them.
  local record = Util.join(dir, ".git", Git.DISCARD_RECORD)
  Fs.write_file(record, (Fs.read_file(record):gsub("(new %d+ %x+ %x+) %x+\n", "%1\n")))
  local target = repo.commit("b.txt", nil)
  local res = clutch.update({ force = true })
  T.assert_eq(#res.failed, 1, Util.inspect(res))
  T.assert_true(res.failed[1].error:find("b.txt", 1, true), res.failed[1].error)
  T.assert_eq(Fs.read_file(Util.join(dir, "b.txt")), "plain\n")
  os.remove(Util.join(dir, "b.txt"))
  res = clutch.update({ force = true })
  T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
  T.assert_eq(Git.head_commit(dir), target)
end)

T.finish()
