-- Shared cases for the force evidence suites (tests/force_evidence_spec.lua,
-- tests/force_written_spec.lua): a plugin whose checkout converts what it writes (a smudge
-- filter, line endings), and the ways a forced update to it is interrupted.

local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")

local M = {}

---@param T table the suite from `helpers.build`
---@param F table `helpers.force` for that suite
---@return table
function M.new(T, F)
  local E = {}
  -- Each case: attributes committed before install, config before the interrupted run, the file
  -- upstream adds, what the run writes, and the user's edit plus a settings change after which
  -- the recorded blob renders as that edit.
  E.cases = {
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

  function E.configure(dir, list)
    for _, kv in ipairs(list) do
      TestGit.run(dir, { "config", kv[1], kv[2] })
    end
  end

  --- Install, add `b.txt` upstream, and interrupt a forced update to it (`interrupt(dir)`).
  function E.interrupted(name, case, interrupt)
    local repo, dir, file = F.installed(name, { [".gitattributes"] = case.attributes })
    E.configure(dir, case.config)
    local before = Git.head_commit(dir)
    repo.commit("b.txt", case.content)
    Fs.write_file(file, "return 'edit'\n")
    interrupt(dir)
    local path = Util.join(dir, "b.txt")
    T.assert_eq(Fs.read_file(path), case.written, "what the checkout wrote")
    return repo, dir, path, before
  end

  --- A forced update whose private checkout is killed after writing the files, before it wrote
  --- its index.
  function E.killed_in_checkout(dir)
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
  return E
end

return M
