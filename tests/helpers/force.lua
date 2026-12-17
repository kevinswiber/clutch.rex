-- Shared setup for the `force=true` suites (tests/force*_spec.lua): installing a plugin, patching
-- a function for one test, failing a forced discard at a chosen step, and checking that an
-- interrupted one is held back and finished by the next forced run.

local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Process = require("clutch.core.process")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")

local M = {}

---@param T table the suite from `helpers.build`
---@return table
function M.new(T)
  local F = {}

  --- Install a plugin `name` whose repo also tracks `extra` (path -> content) and return its
  --- repo, dir, and main file.
  function F.installed(name, extra)
    local repo = T.make_repo(name, name)
    local paths = {}
    for rel in pairs(extra or {}) do
      paths[#paths + 1] = rel
    end
    table.sort(paths)
    for _, rel in ipairs(paths) do
      repo.commit(rel, extra[rel])
    end
    local opts = T.options(Util.join(T.tmp, name))
    T.load({ { url = repo.url, name = name, opts = {} } }, opts, { name })
    T.assert_eq(#clutch.install().failed, 0)
    local dir = Config.plugins[name].dir
    return repo, dir, Util.join(dir, "lua", name, "init.lua")
  end

  local function refs(dir)
    return TestGit.run(dir, { "for-each-ref", "--format=%(refname) %(objectname) %(symref)" })
  end

  --- A failed preflight must leave the checkout, refs, pin and build state alone.
  function F.refused_switch(p, old, file, force)
    local eq = T.assert_eq
    if force then
      assert(Fs.write_file(file, "local edit\n"))
    end
    local before = refs(p.dir)
    local contents = assert(Fs.read_file(file))
    local lock = assert(Fs.read_file(Config.options.lockfile))
    local built = false
    p.build = function()
      built = true
    end
    local result = clutch.update({ plugins = p.name, force = force })
    eq(#result.failed, 1, Util.inspect(result))
    eq(Fs.read_file(file), contents, "a refused switch must leave the working tree alone")
    eq(TestGit.run(p.dir, { "rev-parse", "HEAD" }), old.head())
    eq(refs(p.dir), before, "branches, tags, tracking, snapshots and private refs")
    eq(Git.get_origin(p.dir), old.url)
    eq(Fs.read_file(Config.options.lockfile), lock)
    eq(Git.incomplete_reason(p), nil)
    eq(Git.discard_pending(p.dir), nil)
    eq(#result.updated, 0)
    eq(built, false)
    return result.failed[1].error
  end

  --- Commit a symlink `rel` -> `to` in `repo`.
  function F.commit_link(repo, rel, to)
    TestGit.stage_link(repo.work, rel, to)
    TestGit.run(repo.work, { "commit", "-q", "-m", "link " .. rel })
    return repo.head()
  end

  --- Read the checked-out link target, including Git for Windows' plain-file representation.
  function F.readlink(path)
    if require("clutch.core.platform").windows and not Fs.is_symlink(path) then
      return Fs.read_file(path)
    end
    local res = Process.exec({ assert(require("helpers.host").tool("readlink")), path })
    if not res or not res.ok then
      return nil
    end
    return (res.stdout:gsub("\n$", ""))
  end

  --- Run `body` with `tbl[key]` replaced by `fn(original)`, restoring it whatever happens.
  function F.patched(tbl, key, fn, body)
    local original = tbl[key]
    tbl[key] = fn(original)
    local ok, err = pcall(body)
    tbl[key] = original
    if not ok then
      error(err, 0)
    end
  end

  --- Whether `path` is the index in one of the forced discard's private git dirs in `dir`.
  function F.private_index(dir, path)
    local prefix = Util.join(dir, ".git", Git.DISCARD_DIR .. "-")
    return path:sub(1, #prefix) == prefix and path:match("/index$") ~= nil
  end

  --- Assert that no forced discard left its private git dir or the index lock in `dir`.
  function F.assert_cleaned_up(dir)
    for _, entry in ipairs(Fs.list_dir(Util.join(dir, ".git"))) do
      local private = entry.type == "directory"
        and (entry.name == Git.DISCARD_DIR or entry.name:sub(1, #Git.DISCARD_DIR + 1) == Git.DISCARD_DIR .. "-")
      T.assert_true(not private, "left behind: " .. entry.name)
    end
    T.assert_true(not Fs.exists(Util.join(dir, ".git", "index.lock")), "index lock released")
  end

  --- Run a forced update that stops after its private checkout wrote the files, before the new
  --- index is published (as if the run died there).
  function F.interrupted_update(dir)
    local res
    F.patched(os, "rename", function(rename)
      return function(from, to)
        if F.private_index(dir, from) then
          return nil, "injected failure"
        end
        return rename(from, to)
      end
    end, function()
      res = clutch.update({ force = true })
    end)
    T.assert_eq(#res.failed, 1, Util.inspect(res))
    T.assert_true(res.failed[1].error:find("injected failure", 1, true), res.failed[1].error)
    F.assert_cleaned_up(dir)
    return res
  end

  --- After an interrupted forced update: held back, an update without force fails and changes
  --- nothing, then a forced update puts the plugin at `target` with nothing left over, and the
  --- user's edit to the main file is still in the discard ref's history, and HEAD is on the
  --- plugin's branch again. `at` is where the interrupted run left HEAD (`before` by default).
  function F.assert_recovers(dir, before, target, name, at)
    local plugin = Config.plugins[name]
    before = at or before
    T.assert_eq(Git.head_commit(dir), before, "where the interrupted run left HEAD")
    T.assert_eq(Git.incomplete_reason(plugin), Git.DISCARD_INCOMPLETE, "held back")
    local record = Fs.read_file(Util.join(dir, ".git", Git.DISCARD_RECORD))
    local res = clutch.update()
    T.assert_eq(#res.failed, 1, "an update without force doesn't finish it: " .. Util.inspect(res))
    T.assert_true(res.failed[1].error:find("force=true", 1, true), res.failed[1].error)
    T.assert_eq(Git.head_commit(dir), before, "an update without force doesn't move HEAD")
    T.assert_eq(Fs.read_file(Util.join(dir, ".git", Git.DISCARD_RECORD)), record, "record kept")
    res = clutch.update({ force = true })
    T.assert_eq(#res.failed, 0, Util.inspect(res.failed))
    T.assert_eq(Git.head_commit(dir), target)
    T.assert_eq(TestGit.run(dir, { "symbolic-ref", "--short", "HEAD" }), "main", "on the branch")
    T.assert_eq(Util.trim(TestGit.run(dir, { "status", "--porcelain", "--untracked-files=all" })), "")
    T.assert_eq(Git.incomplete_reason(plugin), nil, "no longer held back")
    T.assert_true(not Fs.exists(Util.join(dir, ".git", Git.DISCARD_RECORD)), "record removed")
    F.assert_cleaned_up(dir)
    local kept = false
    for sha in TestGit.run(dir, { "log", "-g", "--format=%H", Git.DISCARDED_REF }):gmatch("%x+") do
      local ok, content = pcall(TestGit.run, dir, { "show", sha .. ":lua/" .. name .. "/init.lua" })
      kept = kept or (ok and content == "return 'edit'")
    end
    T.assert_true(kept, "edit kept in " .. Git.DISCARDED_REF)
  end

  --- A forced update after an interrupted one whose files at `rels` (a path or a list) aren't the
  --- recorded blobs (converted, edited, half written): it fails with nothing changed and names
  --- them, they stay as they are, and the plugin stays held back. Then the user moves them out.
  function F.assert_left(dir, name, rels)
    rels = type(rels) == "table" and rels or { rels }
    local content = {}
    for _, rel in ipairs(rels) do
      content[rel] = Fs.read_file(Util.join(dir, rel))
    end
    local record = Fs.read_file(Util.join(dir, ".git", Git.DISCARD_RECORD))
    local head = Git.head_commit(dir)
    local res = clutch.update({ force = true })
    T.assert_eq(#res.failed, 1, Util.inspect(res))
    local err = res.failed[1].error
    T.assert_true(err:find("nothing changed", 1, true), err)
    for _, rel in ipairs(rels) do
      T.assert_true(err:find(rel, 1, true), err)
      T.assert_eq(Fs.read_file(Util.join(dir, rel)), content[rel], "left as it is")
    end
    T.assert_eq(Git.head_commit(dir), head)
    T.assert_eq(Fs.read_file(Util.join(dir, ".git", Git.DISCARD_RECORD)), record, "record kept")
    T.assert_eq(Git.incomplete_reason(Config.plugins[name]), Git.DISCARD_INCOMPLETE, "held back")
    F.assert_cleaned_up(dir)
    for _, rel in ipairs(rels) do
      assert(os.remove(Util.join(dir, rel)))
    end
  end

  --- Install `name` (tracking `extra` too), let `change(repo)` commit upstream, edit the main
  --- file, and interrupt a forced update to that commit after its checkout (`interrupt(dir)`,
  --- `F.interrupted_update` by default). The failed run must report a change, so the background
  --- run reloads. `written(dir)` checks the files the checkout wrote. With `move_on(repo)`,
  --- upstream then commits again. Then the plugin must recover to upstream's latest commit.
  --- `ignorecase` sets the checkout's `core.ignorecase` (git's checks differ with it).
  function F.crash_case(name, opts)
    local repo, dir, file = F.installed(name, opts.extra)
    if opts.ignorecase ~= nil then
      TestGit.run(dir, { "config", "core.ignorecase", tostring(opts.ignorecase) })
    end
    local before = Git.head_commit(dir)
    local target = opts.change(repo)
    Fs.write_file(file, "return 'edit'\n")
    local res = (opts.interrupt or F.interrupted_update)(dir)
    T.assert_true(require("clutch.script").changed("update", res), "reports a change: " .. Util.inspect(res))
    T.assert_true(res.updated[1].discard_incomplete, Util.inspect(res.updated))
    opts.written(dir)
    if opts.move_on then
      target = opts.move_on(repo)
    end
    F.assert_recovers(dir, before, target, name)
    return dir
  end

  return F
end

return M
