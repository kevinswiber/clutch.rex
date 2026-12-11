-- Shared cases for the take-back suites (tests/force_takeback_spec.lua,
-- tests/force_evidence_spec.lua, tests/force_written_spec.lua): files a checkout converts on the
-- way out (`ident`, eol, a smudge filter), so their bytes aren't the blob, and the ways a forced
-- update to them is interrupted.

local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Process = require("clutch.core.process")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")

local M = {}

---@param T table the suite from `helpers.build`
---@param F table `helpers.force` for that suite
---@return table
function M.new(T, F)
  local E = {}

  -- Each case: attributes committed before install, config set before the interrupted run, the
  -- file upstream adds, and whether what the checkout wrote is right (it differs from the blob).
  E.cases = {
    ident = {
      attributes = "*.txt ident\n",
      content = "Version $Id$\n",
      written = function(s)
        return s:find("^Version %$Id: %x+ %$\n$") ~= nil
      end,
    },
    eol = {
      attributes = "*.txt text eol=crlf\n",
      content = "one\ntwo\n",
      written = function(s)
        return s == "one\r\ntwo\r\n"
      end,
    },
    smudge = {
      attributes = "*.txt filter=day\n",
      config = {
        { "filter.day.smudge", "sed s/@/Monday/" },
        { "filter.day.clean", "sed s/Monday/@/" },
      },
      content = "Build: @\n",
      written = function(s)
        return s == "Build: Monday\n"
      end,
    },
  }

  function E.configure(dir, list)
    for _, kv in ipairs(list or {}) do
      TestGit.run(dir, { "config", kv[1], kv[2] })
    end
  end

  --- Install, add `b.txt` (`case.content`) upstream, edit the main file, and interrupt a forced
  --- update to that commit (`interrupt(dir)`). Returns the repo, the dir, b.txt's path, and the
  --- commit before.
  function E.interrupted(name, case, interrupt)
    local repo, dir = F.installed(name, case.attributes and { [".gitattributes"] = case.attributes } or nil)
    E.configure(dir, case.config)
    local before = Git.head_commit(dir)
    repo.commit("b.txt", case.content)
    Fs.write_file(Util.join(dir, "lua", name, "init.lua"), "return 'edit'\n")
    interrupt(dir)
    local path = Util.join(dir, "b.txt")
    if case.written then
      T.assert_true(case.written(Fs.read_file(path) or ""), "what the checkout wrote: " .. tostring(Fs.read_file(path)))
    end
    return repo, dir, path, before
  end

  --- A forced update whose private checkout is killed after writing the files, before it wrote
  --- its index.
  function E.killed_in_checkout(dir)
    F.patched(Git, "exec", function(exec)
      return function(args, opts)
        local env = opts and opts.env
        if args[1] == "checkout" and env and env.GIT_DIR then
          local saved = assert(Fs.read_file(env.GIT_INDEX_FILE))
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

  --- The blob at `rev:path` in `dir`, byte for byte (no conversion), or nil.
  function E.blob_at(dir, rev, path)
    local res =
      Process.exec(TestGit.argv({ "cat-file", "blob", rev .. ":" .. path }), { cwd = dir, env = TestGit.env() })
    return res and res.ok and res.stdout or nil
  end

  return E
end

return M
