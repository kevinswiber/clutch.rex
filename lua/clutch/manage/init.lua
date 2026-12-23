local Approval = require("clutch.manage.approval")
local Block = require("clutch.core.block")
local Builds = require("clutch.manage.builds")
local Config = require("clutch.core.config")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Loader = require("clutch.core.loader")
local Lock = require("clutch.manage.lock")
local Me = require("clutch.manage.me")
local Native = require("clutch.core.native")
local Oplock = require("clutch.manage.oplock")
local Platform = require("clutch.core.platform")
local Process = require("clutch.core.process")
local Progress = require("clutch.manage.progress")
local Revision = require("clutch.manage.revision")
local Runner = require("clutch.manage.runner")
local Shell = require("clutch.manage.shell")
local Spec = require("clutch.core.spec")
local State = require("clutch.manage.state")
local Strict = require("clutch.core.strict")
local Util = require("clutch.core.util")
local Win = require("clutch.core.win")

---@class ClutchManage
local M = {}

local GIT_ENV = {
  GIT_TERMINAL_PROMPT = "0",
}

--- The reload rule (decision 19, invariant 4): a run reloads the config when anything a config
--- load reads may have changed on disk, whether the operation returned or raised and whether or
--- not the step succeeded. Two parts, so the decision doesn't depend on every path remembering:
---  1. State (plugin directories, `.git` kind and HEAD, hold-back state, builds.json, and under
---     `strict_lockfile` the lockfile pins) is compared, not noted: `locked` reads a snapshot
---     from disk (`clutch.manage.state`) when the operation takes the lock and another when it
---     ends, on return and on raise, and every difference is a change.
---  2. File contents (modules, `clutch.lua`) can change while that state doesn't. Each step that
---     can write them notes "attempted" before it starts (`attempt`): a checkout or discard in a
---     plugin's directory, submodule setup, a build command (local plugins too), removing a
---     plugin directory, moving a new checkout into place, and clutch.rex's swap. A step that was
---     attempted counts as a change whether or not it succeeded. The notes made after a step
---     succeeds ("installed", "updated", ...) only feed the status text.
--- Notes and differences live on the operation lock's acquisition (`Oplock.current().changes`),
--- never in a module-wide counter: Sync's nested steps re-enter the outer acquisition and add to
--- its list, each new acquisition starts empty, and an operation Rex stopped without unwinding
--- takes its list with it when the next acquisition retires its hold (review 9). The outermost
--- operation hands the list on: in its summary (`summary.changes`) when it returns, attached to
--- the error (`Git.partial_error`) when it raises; `M.changes()` returns the latest one too.

--- Notes made with no hold (none should be): kept so nothing is lost.
local loose_changes = {}
--- The list of the latest acquisition an operation took (see `M.changes`).
local last_changes = loose_changes

--- Record that `name`'s checkout in `dir`, or something else a config load reads about it,
--- changed. `list` says what: "attempted" (see `attempt`), "state" (a snapshot difference, see
--- `locked`), "installed", "updated", "restored", "removed", "built" (the
--- checkout or its build record, as the summary lists them), "held_back" (a pending build record
--- was saved: the next load holds the plugin back until its build succeeds), "marked" (a
--- refused checkout couldn't remove the submodule mark it wrote: held back, no file changed),
--- "approval" (consent changed), or "pinned" (its pin changed with `strict_lockfile`). `partial` when its
--- files may be half changed (it is held back until a forced run finishes). Called at once
--- after each change, before the next call that can fail, raise, or lose the lock.
---@param name string
---@param dir string
---@param list string
---@param partial? boolean
---@param what? string what was attempted or what differed ("attempted" and "state" entries)
local function note_change(name, dir, list, partial, what)
  local hold = Oplock.current()
  local into = hold and hold.changes or loose_changes
  into[#into + 1] = { name = name, dir = dir, list = list, partial = partial == true, what = what }
end

--- Note, before it starts, a step that can write files a config load reads (see the top of this
--- file): from here on the run reloads, whether the step succeeds, fails, or raises.
---@param name string
---@param dir string
---@param what string
local function attempt(name, dir, what)
  note_change(name, dir, "attempted", true, what)
  -- This run keeps the spec it parsed before the write. A checkout or build may
  -- introduce a previously unknown dependency even if the operation then fails.
  local spec = Config.spec
  local plugin = Config.plugins[name]
  if plugin and plugin._.pkg_unavailable then
    plugin._.retry_shell = true
  end
  if spec and spec.guard_metadata and plugin and not spec.incomplete_metadata then
    spec.incomplete_metadata = "Reload to read the dependencies of " .. name .. " after " .. what .. "."
  end
end

--- Report a write attempt once Git has finished its read-only preflight.
local function checkout_in_place(plugin, target, force)
  return Git.checkout(plugin, target, {
    force = force,
    before_write = function()
      attempt(plugin.name, plugin.dir, "checkout")
    end,
  })
end

--- The changes the latest operation recorded (see `note_change`): while one runs, its own so far.
---@return {name: string, dir: string, list: string, partial: boolean}[]
function M.changes()
  local hold = Oplock.current()
  return Util.tbl_deep_extend("force", {}, hold and hold.changes or last_changes)
end

--- Save a pending build record for `plugin` at `commit` (see `Builds.pending`) and note it: for
--- an installed plugin that is a change the next config load reads (it holds the plugin back,
--- even one whose last build succeeded). A plugin that isn't in place yet (Install, before the
--- promote) isn't read by a load; its promote is noted instead.
---@param plugin table
---@param commit? string
---@return boolean ok
---@return string? err
local function save_pending(plugin, commit)
  local ok, err = Builds.pending(plugin, commit)
  -- File opens only: is there a checkout in place (Install calls this before its promote)?
  if ok and plugin.dir and Git.git_kind(plugin.dir) ~= "none" then
    note_change(plugin.name, plugin.dir, "held_back")
  end
  return ok, err
end

-- Resolve the complete filter before any part of an operation runs. In
-- particular a failed selection must never reach Sync's root-wide Clean.
-- Only explicitly named entries can repair rejected lockfile pins.
---@param opts? ClutchPluginSelection
---@return {plugins: table[], me?: table, named: table<string,boolean>, failed: table[]}
local function select_plugins(opts)
  local names = opts and opts.plugins
  local me = Me.get()
  local named, failed, list = {}, {}, {}
  if names ~= nil then
    if type(names) == "string" then
      names = { names }
    end
    if not Util.is_list(names) or #names == 0 then
      failed[1] = { name = "selection", error = "Expected one or more plugin names" }
    else
      local index = {}
      for name in pairs(Config.plugins) do
        index[Spec.fold_name(name)] = name
      end
      if me then
        index[Spec.fold_name(me.name)] = me.name
      end
      for i = 1, #names do
        local name = names[i]
        local canonical = type(name) == "string" and index[Spec.fold_name(name)]
        if canonical then
          named[canonical] = true
        elseif type(name) == "string" and name:match("^[%w%._%-]+$") then
          failed[#failed + 1] = { name = name, error = "Unknown plugin" }
        else
          failed[#failed + 1] = { name = "selection", error = "Invalid plugin name at position " .. i }
        end
      end
    end
    if #failed > 0 then
      return { plugins = {}, named = {}, failed = failed }
    end
    if me and not named[me.name] then
      me = nil
    end
  end
  for _, plugin in pairs(Config.plugins) do
    if names == nil or named[plugin.name] then
      list[#list + 1] = plugin
    end
  end
  table.sort(list, function(a, b)
    return a.name < b.name
  end)
  return { plugins = list, me = me, named = named, failed = failed }
end

--- Why a build command failed: its stderr, else its stdout, else its exit status.
---@param res table?
---@param err string?
---@param step integer
---@return string
local function command_error(res, err, step)
  if err then
    return err
  end
  local out = res and Util.trim(res.stderr ~= "" and res.stderr or (res.stdout or "")) or ""
  if out ~= "" then
    return out
  end
  -- This error reaches both the report and builds.json. Keep the configured command out of it.
  return ("Build command failed: step %d (exit status %s)"):format(step, tostring(res and res.code or "?"))
end

-- A build consumes the actual checkout, including when it is named directly
-- or retried at the same commit. Check both sides of a command that can edit it.
local function approved_build(plugin, expected)
  local ok, err, grant, head = Approval.current(plugin)
  if not ok then
    return nil, err
  end
  if (expected and head ~= expected) or not Git.origin_matches(plugin) then
    return nil, "Cannot build: the checkout or origin changed. Review the current revision"
  end
  local clean, why = Strict.clean(plugin)
  if not clean then
    return nil, tostring(why) .. ". Move generated Lua aside and repair tracked files before retrying Build"
  end
  return grant, nil, head
end

--- Run `plugin.build` hook(s) if declared.
---@param plugin table
---@return boolean ok
---@return string? err
local function build_steps(plugin, commit)
  local build = plugin.build
  if not build or build == false then
    return true, nil
  end

  local steps = Builds.steps(build)

  local env = {
    REX_PLUGIN_DIR = plugin.dir or "",
    REX_CONFIG_DIR = Config.options.config_dir,
    REX_DATA_DIR = Util.dirname(Config.options.root),
    REX_STATE_DIR = Config.options.state_dir,
  }

  for i, step in ipairs(steps) do
    if i > 1 and Approval.required(plugin) then
      Oplock.ensure()
      local grant, why = approved_build(plugin, commit)
      if not grant then
        return false, why
      end
    end
    if type(step) == "function" then
      local ok, err = pcall(step, plugin)
      if not ok then
        return false, "Build function failed for `" .. plugin.name .. "`: " .. tostring(err)
      end
    elseif type(step) == "string" then
      -- A string is a POSIX shell command on every system. On Windows Git's own `sh` runs it,
      -- with that shell's directory first on PATH so it finds `ls` and `cp` (`Git.shell`).
      local sh, path_dir = Git.shell()
      if not sh then
        return false,
          "Build for `"
            .. plugin.name
            .. "` is a shell command, and no `sh` was found (Git for Windows ships one). "
            .. 'A build can name its own program as a list instead: { "pwsh", "-File", "build.ps1" }'
      end
      local step_env = env
      if path_dir then
        step_env = Util.tbl_deep_extend("force", {}, env)
        step_env.PATH = path_dir .. ";" .. (os.getenv("PATH") or "")
      end
      local res, err = Process.exec({ sh, "-c", step }, {
        cwd = plugin.dir,
        env = step_env,
        timeout = Config.options.git.timeout or 120,
      })
      if not res or not res.ok then
        return false, command_error(res, err, i)
      end
    elseif type(step) == "table" and type(step[1]) == "string" then
      local res, err = Process.exec(step, {
        cwd = plugin.dir,
        env = env,
        timeout = Config.options.git.timeout or 120,
      })
      if not res or not res.ok then
        return false, command_error(res, err, i)
      end
    end
  end

  return true, nil
end

-- Low-level helper for local builds. A managed approved build needs the lock
-- and a pending record even when a caller reaches for this helper directly.
function M.build_plugin(plugin)
  if Approval.required(plugin) then
    return false, "Use Build to run the approved revision"
  end
  return build_steps(plugin)
end

--- Run `plugin.build` and record the result for the commit it ran at. A pending record goes
--- first, so a build interrupted halfway leaves the plugin unbuilt even when an older record
--- says this commit was built; when that record can't be saved, the build doesn't run. Nor does
--- it run while the plugin's submodules aren't set up (`Git.submodules_incomplete`): the
--- build would see an incomplete checkout, and its record would let the plugin load.
---@param plugin table
---@param commit? string the checked-out commit, when the caller knows it
---@return boolean ok
---@return string? err
local function run_build(plugin, commit)
  local incomplete = Git.incomplete_reason(plugin)
  if incomplete then
    return false, "Not building: " .. incomplete .. " (run Plugins: Update or Plugins: Restore)"
  end
  local grant
  if Approval.required(plugin) then
    local why
    grant, why, commit = approved_build(plugin, commit)
    if not grant then
      return false, why
    end
  end
  commit = commit or Git.current_commit(plugin.dir)
  local pok, perr = save_pending(plugin, commit)
  if not pok then
    return false, perr
  end
  Oplock.ensure()
  -- The build command may write into the plugin's files (a local plugin's too), whatever it
  -- returns: a change from here on.
  attempt(plugin.name, plugin.dir, "build")
  Progress.emit("building", plugin.name)
  local ok, err = build_steps(plugin, commit)
  if grant then
    local verified, why = approved_build(plugin, commit)
    if verified ~= grant then
      ok, err = false, why or "The build changed its approved inputs"
    end
  end
  local sok, serr = Builds.record(plugin, commit, ok, err, grant)
  if ok and sok then
    note_change(plugin.name, plugin.dir, "built")
  end
  if not sok then
    ---@cast serr string
    -- The pending record stays, so the plugin is held back: report that, not a success.
    return false,
      ok and ("The build succeeded, but " .. serr:sub(1, 1):lower() .. serr:sub(2))
        or (tostring(err) .. " (and " .. serr:sub(1, 1):lower() .. serr:sub(2) .. ")")
  end
  return ok, err
end

local function should_verify_signature(plugin)
  if plugin.verify_signature ~= nil then
    return plugin.verify_signature == true
  end
  return Config.options.security and Config.options.security.verify_signature == true or false
end

--- A copy of `plugin` that clones into a private staging directory under the plugin root.
--- Staging names start with `.`, which no plugin name may, so they never collide with plugins.
---@param plugin table
---@return table
local function stage(plugin)
  local staged = {}
  for k, v in pairs(plugin) do
    staged[k] = v
  end
  staged.dir =
    Util.join(Config.options.root, (".staging-%s-%d-%d"):format(plugin.name, os.time(), math.random(100000, 999999)))
  return staged
end

--- Remove staging directories left by an interrupted install or update, and put clutch.rex
--- back if an update stopped halfway through swapping it (see `Me.recover`). Call only while
--- holding the lock.
local function sweep_staging()
  Oplock.ensure()
  local entries = Fs.list_dir(Config.options.root)
  for _, entry in ipairs(entries) do
    if entry.type == "directory" and entry.name:sub(1, 9) == ".staging-" then
      Oplock.ensure()
      Fs.rm_rf(entry.path)
    elseif entry.type == "directory" and (entry.name == ".lock" or entry.name:sub(1, 6) == ".lock-") then
      -- The directory lock of earlier versions (`.lock`) and what its takeovers left behind
      -- (`.lock-new-*`, `.lock-dead-*`, `.lock-stale-*`). The lock is `.oplock` now.
      Oplock.ensure()
      Fs.rm_rf(entry.path)
    end
  end
  Me.recover(entries, function(live)
    note_change(Me.NAME, live, "updated")
  end)
end

--- The error of a failed `Lock.update()`, for an operation summary's `lock_error`.
---@param ok boolean
---@param err? string
---@return string?
local function lock_error(ok, err)
  if ok then
    return nil
  end
  return "could not write " .. tostring(Config.options.lockfile) .. ": " .. tostring(err or "unknown error")
end

--- Rewrite the lockfile (`Lock.update(opts)`) and note the pins it changed. A config load reads
--- the lockfile only under `security.strict_lockfile`, where a plugin whose HEAD doesn't match
--- its pin is refused: then a changed pin of a configured plugin changes what the next load
--- admits, even when no checkout moved (an Update that found HEAD at the target and rewrote a
--- stale pin, review 9). Without `strict_lockfile` no load reads it, so nothing is noted.
---@param opts? table
---@return string? lock_error
local function update_lockfile(opts)
  local ok, err, changed = Lock.update(opts)
  if ok and Config.options.security and Config.options.security.strict_lockfile == true then
    for _, name in ipairs(changed or {}) do
      local plugin = Config.plugins[name]
      if plugin and not plugin._.is_local and not plugin.virtual then
        note_change(name, plugin.dir, "pinned")
      end
    end
  end
  return lock_error(ok, err)
end

--- Move a finished staging checkout to the plugin's directory. Never replaces or deletes anything
--- already at `to` (see `Fs.rename_noreplace`); on failure the staging checkout is removed.
---
--- With `unknown` it isn't known whether the checkout moved, so both paths are left as they are,
--- and the operation ends without recording what is at `to` (`unsettled`). The next one finds it
--- installed, or sweeps the staging directory and installs it again.
---@param from string
---@param to string
---@return boolean ok
---@return string? err
---@return boolean? unknown
local function promote(from, to, name)
  Oplock.ensure()
  attempt(name or Util.basename(to), to, "move into place")
  local ok, err, unknown = Fs.rename_noreplace(from, to, Oplock.ensure)
  if unknown then
    return false, tostring(err) .. ". Run Plugins: Sync to finish the install", true
  end
  if not ok then
    Fs.rm_rf(from)
    return false, err
  end
  if name then
    note_change(name, to, "installed")
  end
  Oplock.ensure()
  os.remove(to .. ".cloning")
  return true, nil
end

--- Whether an install left a plugin whose checkout may have moved or not (see `promote`). What is
--- at the plugin's directory may not be what was checked out and verified, so nothing that
--- follows may act on it or record it.
---@param summary table
---@return boolean
local function unsettled(summary)
  for _, item in ipairs(summary.failed) do
    if item.unknown then
      return true
    end
  end
  return false
end

--- Install missing remote plugins (in parallel), checkout locked/configured refs, run build hooks, update lockfile.
---
--- `restore` (used by restore) always installs at the locked commit when the lockfile has one,
--- whatever `security.lockfile_install` says and even when the lockfile's URL differs from the
--- spec's; a locked commit the clone doesn't have fails that plugin rather than installing
--- another revision.
---@param opts? {plugins?: string[]|string, lockfile?: boolean, locked?: boolean, restore?: boolean}
---@return {installed: table[], skipped: string[], failed: table[], built: string[]}
local function install_unlocked(opts, selection)
  opts = opts or {}
  Spec.update_state()
  Fs.mkdir_p(Config.options.root)
  sweep_staging()

  local use_lock = opts.restore == true
    or ((opts.locked ~= false) and (not Config.options.security or Config.options.security.lockfile_install ~= false))
  local lock = use_lock and Lock.load() or {}

  local summary = { installed = {}, skipped = {}, failed = {}, built = {} }
  local jobs = {}
  local to_install = {}

  for _, plugin in ipairs(selection.plugins) do
    if plugin._.is_local or plugin.virtual then
      summary.skipped[#summary.skipped + 1] = plugin.name
    elseif plugin._.installed then
      summary.skipped[#summary.skipped + 1] = plugin.name
    else
      local ok_url, uerr = Git.validate_url(plugin.url)
      local ok_entry, eerr = true, nil
      if lock[plugin.name] ~= nil then
        ok_entry, eerr = Lock.check_entry(plugin.name, lock[plugin.name])
      end
      if not ok_url then
        summary.failed[#summary.failed + 1] = {
          name = plugin.name,
          error = uerr or "Invalid git URL",
        }
      elseif not ok_entry then
        summary.failed[#summary.failed + 1] = { name = plugin.name, error = eerr }
      else
        local staged = stage(plugin)
        to_install[#to_install + 1] = { plugin = plugin, staged = staged }
        jobs[#jobs + 1] = {
          name = plugin.name,
          argv = Git.clone_argv(staged, Approval.required(plugin)),
          env = GIT_ENV,
          timeout = Config.options.git.timeout or 120,
          on_after = function(_, res)
            if not (res and res.ok) then
              Fs.rm_rf(staged.dir)
            end
          end,
        }
      end
    end
  end

  local results = Runner.run_parallel(jobs, { verb = "cloning" })

  for _, item in ipairs(to_install) do
    local plugin, staged = item.plugin, item.staged
    local r = results[plugin.name]
    if not r or not r.ok then
      summary.failed[#summary.failed + 1] = {
        name = plugin.name,
        error = r and r.error or "Clone failed",
      }
    else
      -- Without this and the check for a commit below, a clone could be installed with no pin.
      local ok_ref, ref_err = Git.readable(staged.dir)
      ref_err = ref_err and "Git can't read the new checkout: " .. ref_err
      local target_tag = nil
      ---@type ClutchLockEntry?
      local locked_entry = lock[plugin.name]
      if
        not Approval.required(plugin)
        and not opts.restore
        and locked_entry
        and locked_entry.url
        and plugin.url
        and locked_entry.url ~= plugin.url
      then
        Util.log(
          "warn",
          ("Ignoring locked commit for %s: lockfile URL %s differs from spec URL %s"):format(
            plugin.name,
            locked_entry.url,
            plugin.url
          )
        )
        locked_entry = nil
      end
      -- Every entry here passed `Lock.check_entry` before the clone.
      if ok_ref and Approval.required(plugin) then
        local target, reason = Revision.install_target(staged, locked_entry, opts.restore)
        if not target then
          ok_ref, ref_err = false, reason
        else
          ok_ref, ref_err = Approval.check(plugin, target.commit)
          if ok_ref then
            ok_ref, ref_err = Approval.check_block(plugin, target.commit, opts.restore and "restore" or "install")
          end
          if ok_ref then
            target_tag = target.tag
            Progress.emit("checking out", plugin.name)
            ok_ref, ref_err = Git.checkout(staged, target, { fresh = true })
            if ok_ref and Git.current_commit(staged.dir) ~= target.commit then
              ok_ref, ref_err = false, "The checkout does not match its approved commit"
            end
          end
        end
      elseif ok_ref and locked_entry then
        local sha = Git.rev_parse(staged.dir, locked_entry.commit)
        if not sha then
          Git.fetch(staged)
          sha = Git.rev_parse(staged.dir, locked_entry.commit)
        end
        if not sha then
          ok_ref, ref_err = false, "Locked commit not found in repo: " .. locked_entry.commit
          if locked_entry.url and plugin.url and locked_entry.url ~= plugin.url then
            ref_err = ref_err
              .. (" (the lockfile has it from %s, the spec says %s)"):format(locked_entry.url, plugin.url)
          end
        else
          ok_ref, ref_err = Git.checkout(staged, { kind = "commit", ref = sha, commit = sha }, { fresh = true })
          if ok_ref and Git.rev_parse(staged.dir, "HEAD") ~= sha then
            ok_ref, ref_err = false, "HEAD does not match locked commit " .. sha .. " after checkout"
          end
        end
      elseif ok_ref and (plugin.commit or plugin.tag or (plugin.version and plugin.version ~= false)) then
        local target, terr = Git.resolve_target(staged)
        if not target then
          ok_ref, ref_err = false, terr
        else
          target_tag = target.tag
          ok_ref, ref_err = Git.checkout(staged, target, { fresh = true })
        end
      end
      if ok_ref and not Git.current_commit(staged.dir) then
        ok_ref = false
        ref_err = "The clone has no commit checked out. The remote is empty, or its default branch is gone. "
          .. "Set `branch`, `tag`, `version`, or `commit` for this plugin"
      end

      if ok_ref and should_verify_signature(plugin) then
        local sok, serr = Git.verify_signature(staged.dir, target_tag or "HEAD", target_tag ~= nil)
        if not sok then
          ok_ref, ref_err = false, "Signature verification failed: " .. tostring(serr)
        end
      end

      -- Only a clone that checked out and verified cleanly moves into place. A plugin with a
      -- `build` gets a pending build record first, so if this run dies between the move and the
      -- build, the next run sees an unbuilt checkout rather than adopting it as built.
      local pending = false
      if ok_ref and plugin.build then
        ok_ref, ref_err = Builds.pending(plugin, Git.rev_parse(staged.dir, "HEAD"))
        pending = ok_ref
      end
      local unknown
      if ok_ref then
        ok_ref, ref_err, unknown = promote(staged.dir, plugin.dir, plugin.name)
        if not ok_ref and pending and not unknown then
          Builds.forget({ plugin.name })
        end
      else
        Oplock.ensure()
        Fs.rm_rf(staged.dir)
      end

      if not ok_ref then
        summary.failed[#summary.failed + 1] = {
          name = plugin.name,
          error = ref_err or "Checkout failed",
          unknown = unknown,
        }
      else
        local info = Git.info(plugin.dir) or {}
        if plugin.build then
          local bok, berr = run_build(plugin, info.commit)
          if bok then
            summary.built[#summary.built + 1] = plugin.name
          else
            summary.failed[#summary.failed + 1] = {
              name = plugin.name,
              error = berr,
            }
            ok_ref = false
          end
        end
        if ok_ref then
          summary.installed[#summary.installed + 1] = {
            name = plugin.name,
            commit = info.short_commit or info.commit,
            branch = info.branch,
            tag = info.tag,
          }
        end
      end
    end
  end

  Spec.update_state()
  if unsettled(summary) then
    return summary
  end
  if opts.lockfile ~= false then
    summary.lock_error = update_lockfile()
  end
  Spec.refresh_shell()
  local shell_st = Shell.sync_loaders()
  summary.shell_pending = shell_st.pending
  summary.shell_changed = shell_st.changed
  summary.shell_error = shell_st.error
  return summary
end

--- Finish a checkout whose submodules a previous run failed to set up (see
--- `Git.submodules_incomplete`), then build the plugin if it has a `build`: no build ran while
--- the submodules were missing, and one recorded before (by an older clutch.rex) saw them
--- missing. Failures go to `summary.failed`, builds to `summary.built`.
---@param plugin table
---@param summary table
---@return boolean? reconciled nil when there was nothing to do
local function finish_submodules(plugin, summary, list)
  if not Git.submodules_incomplete(plugin) then
    return nil
  end
  local ok, err = true, nil
  if plugin.build and not Builds.exempt(plugin) then
    -- The build must run once the mark is gone: record that first, so an older success record
    -- for this commit can't let the plugin load if this run stops in between.
    ok, err = save_pending(plugin, Git.current_commit(plugin.dir))
  end
  if ok then
    attempt(plugin.name, plugin.dir, "submodule setup")
    Progress.emit("setting up submodules of", plugin.name)
    ok, err = Git.update_submodules(plugin)
    if ok then
      -- The mark is gone: the next config load admits the plugin.
      note_change(plugin.name, plugin.dir, list)
    end
  end
  if not ok then
    summary.failed[#summary.failed + 1] = { name = plugin.name, error = err or "git submodule update failed" }
    return false
  end
  if plugin.build then
    local bok, berr = run_build(plugin)
    if bok then
      summary.built[#summary.built + 1] = plugin.name
    else
      summary.failed[#summary.failed + 1] = { name = plugin.name, error = berr }
    end
  end
  return true
end

local function check_job(plugin, ns, extra)
  return {
    name = plugin.name,
    argv = Git.check_fetch_argv(plugin, ns, extra),
    cwd = plugin.dir,
    env = { GIT_TERMINAL_PROMPT = "0", GIT_NO_REPLACE_OBJECTS = "1" },
    timeout = Config.options.git.timeout or 120,
  }
end

-- Infer the branch from the same checkout as Check, before fetching can
-- change its tracking refs. Its tip must come from this fetch's private
-- refs even when a custom mapping puts another branch at origin/<branch>.
local function update_refs(plugin, origin_dir)
  local refs = { ns = Git.check_ns() }
  if not plugin.commit and (not plugin.tag or plugin.tag == "") then
    refs.branch = Git.get_branch(plugin)
  end
  -- A source switch publishes the tracking refs only after checkout.
  if origin_dir then
    local ordinary, err = Git.ordinary_refspecs(origin_dir, refs.ns)
    if not ordinary then
      return nil, err
    end
    refs.ordinary = ordinary
    refs.refspecs = ordinary.fetch
    refs.separate = #ordinary.exclusions > 0
  else
    local source, err = Git.source_refspecs(plugin.dir, refs.ns)
    if not source then
      return nil, err
    end
    refs.source = source
  end
  return refs
end

-- Keep the fetched refs through signature verification and any change of
-- source. The staged self-update only needs the resolved target back.
local function with_update_target(plugin, refs, apply, fetched, err)
  local function resolve()
    if not fetched then
      -- A conflict in the private mirror names the configured destination
      -- after this fetch's temporary prefix.
      if refs.ordinary and refs.ordinary.verify_prefix and type(err) == "string" then
        local prefix = refs.ordinary.verify_prefix:gsub("([^%w])", "%%%1")
        err = err:gsub(prefix, "")
      end
      return nil, err or "Fetch failed"
    end
    if refs.separate then
      local results = Runner.run_parallel(
        { check_job(plugin, refs.ns, refs.ordinary and refs.ordinary.extra) },
        { verb = "fetching" }
      )
      local result = results[plugin.name]
      if not result or not result.ok then
        return nil, result and result.error or "Could not fetch the source's branches and tags"
      end
    end
    if refs.ordinary then
      local ok, why = Git.publish_ordinary(plugin, refs.ordinary)
      if not ok then
        return nil, why
      end
    end
    local target, reason = Git.resolve_target(plugin, refs)
    if target and target.kind == "branch" then
      target.ref = "origin/" .. target.branch
    end
    if target and apply then
      apply(target)
    end
    return target, reason
  end
  -- Even a failed fetch can leave refs. Preserve an interrupted checkout's
  -- original error if cleanup is also refused because we lost the lock.
  local ok, target, reason = pcall(resolve)
  local done, removed, problem = pcall(Git.check_cleanup, plugin.dir, refs.ns)
  if not ok then
    error(target, 0)
  end
  if not done then
    error(removed, 0)
  end
  if not removed then
    return nil, problem or "Could not remove temporary update refs"
  end
  return target, reason
end

--- Check out `plugin`'s update target after a successful fetch, and record the result.
---
--- Nothing changes before the target's signature is verified (when required), also when only
--- a forced reset at the current commit is needed. A checkout that moved HEAD counts as an
--- update even when its submodules or build then fail, so the run reloads; so does a forced
--- discard that failed after it started changing files. A plugin with an unfinished forced
--- discard fails unless `force` is set.
---@param plugin table
---@param target ClutchGitTarget
---@param summary table
---@param force? boolean
local function apply_update(plugin, target, summary, force)
  local function fail(err)
    summary.failed[#summary.failed + 1] = { name = plugin.name, error = err }
  end
  ---@type string[]|boolean|nil
  local pending, perr = Git.discard_pending(plugin.dir)
  pending = pending ~= nil
  if pending and not force then
    return fail("Held back: " .. Git.DISCARD_INCOMPLETE .. (perr and ("; can't read the record: " .. perr) or ""))
  end
  local allowed, why = Approval.check(plugin, target.commit)
  if not allowed then
    return fail(why)
  end
  local before = Git.info(plugin.dir) or {}
  local same = before.commit and target.commit and before.commit == target.commit
  -- Only for a move: with nothing to change, a block without its approval doesn't fail the run.
  if not same then
    allowed, why = Approval.check_block(plugin, target.commit, "update")
    if not allowed then
      return fail(why)
    end
  end
  -- A forced checkout detaches HEAD at the target before it puts the branch there (see
  -- Git.checkout); after a run that stopped in between, only the checkout puts it back.
  if same and pending and target.kind == "branch" then
    same = false
  end
  local discard = force and (before.dirty or pending)
  local incomplete = Git.submodules_incomplete(plugin)
  -- A source change is checked against its private refs before the URL or
  -- tracking branches change. On a move, Git.checkout also checks local edits.
  if (target.source or not same or discard or incomplete) and should_verify_signature(plugin) then
    local tag = target.tag_oid or target.tag
    local sig_ok, sig_err = Git.verify_signature(plugin.dir, tag or target.commit, tag ~= nil)
    if not sig_ok then
      return fail("Signature verification failed (refusing update): " .. tostring(sig_err))
    end
  end
  if target.source then
    if target.kind == "branch" then
      local available, err = Git.branch_available(plugin.dir, target.branch or Git.get_branch(plugin))
      if not available then
        return fail(err)
      end
    end
    local changing_files = not same or discard
    if changing_files then
      Progress.emit("preparing checkout for", plugin.name)
      local ok, err = Git.fetch_checkout_objects(plugin, target.commit)
      if not ok then
        return fail(err)
      end
    end
    -- Even at the same commit, check both imports before publishing any
    -- tags. Otherwise a tracking conflict could leave the new tags behind.
    local ok, err = Git.adopt_source(plugin, target.source, true)
    if ok and not changing_files then
      ok, err = Git.adopt_source(plugin, target.source)
    end
    if not ok then
      return fail(err)
    end
  end
  -- A checkout that stopped between `checkout -B` and setting up tracking left the branch at
  -- the target without its upstream: set it up now (only git config changes). Only when it has
  -- none: an upstream the user set stays (decision 19).
  if same and target.kind == "branch" and before.branch == target.branch then
    local uok, uerr = Git.ensure_upstream(plugin.dir, target.branch, target.ref, true)
    if not uok then
      return fail(uerr)
    end
  end
  if same and not discard and not incomplete then
    summary.up_to_date[#summary.up_to_date + 1] = plugin.name
    return
  end

  --- Report a checkout that may have changed files before it could move HEAD.
  local function partly_changed()
    local forced = Git.discard_pending(plugin.dir) ~= nil
    note_change(plugin.name, plugin.dir, "updated", true)
    summary.updated[#summary.updated + 1] = {
      name = plugin.name,
      from = before.short_commit or before.commit,
      to = before.short_commit or before.commit,
      branch = before.branch,
      tag = before.tag,
      subject = before.subject,
      discard_incomplete = forced or nil,
      checkout_incomplete = not forced or nil,
      checkout_retry = not forced and (Git.at_commit(plugin.dir, target.commit) and "plain" or "force") or nil,
    }
  end

  if same then
    if discard then
      attempt(plugin.name, plugin.dir, "forced discard")
      local dok, derr, dchanged = Git.discard_changes(plugin.dir, nil, {
        source_url = target.source and plugin.url or nil,
      })
      if dok and target.source then
        dok, derr = Git.adopt_source(plugin, target.source)
      end
      if not dok then
        if dchanged then
          partly_changed()
        end
        return fail(derr)
      end
    end
    if discard then
      note_change(plugin.name, plugin.dir, "updated")
    end
    local reconciled = finish_submodules(plugin, summary, "updated")
    if discard or reconciled then
      summary.updated[#summary.updated + 1] = {
        name = plugin.name,
        from = before.short_commit,
        to = before.short_commit,
        branch = before.branch,
        tag = before.tag,
        subject = before.subject,
        discarded = discard or nil,
        submodules = reconciled or nil,
      }
    end
    return
  end

  Progress.emit("checking out", plugin.name)
  local cok, cerr, moved, changed, mark_only = checkout_in_place(plugin, target, force)
  if cok or moved then
    note_change(plugin.name, plugin.dir, "updated", not cok)
  end
  if not cok and not moved then
    if mark_only then
      -- No file changed, but the submodule mark stayed: the next load holds it back.
      note_change(plugin.name, plugin.dir, "marked")
    elseif changed then
      partly_changed()
    end
    return fail(cerr or "Checkout failed")
  end
  -- The checkout moved, so this is an update whether or not the rest succeeds: the caller must
  -- reload so a missing build holds the plugin back (see Builds.hold_back).
  local after = Git.info(plugin.dir) or {}
  local item = {
    name = plugin.name,
    from = before.short_commit or before.commit,
    to = after.short_commit or after.commit,
    branch = after.branch,
    tag = after.tag,
    subject = after.subject,
    discarded = discard or nil,
  }
  summary.updated[#summary.updated + 1] = item
  if not cok then
    -- HEAD can move before the new source, tracking or submodules are ready.
    local reason = Git.incomplete_reason(plugin)
    if reason == Git.DISCARD_INCOMPLETE then
      item.discard_incomplete = true
    elseif reason == Git.CHECKOUT_INCOMPLETE then
      item.checkout_incomplete = true
      item.checkout_retry = Git.at_commit(plugin.dir, target.commit) and "plain" or "force"
    else
      item.submodules_failed = true
    end
    return fail(cerr or "Checkout failed")
  end
  if plugin.build then
    local bok, berr = run_build(plugin, after.commit)
    if bok then
      summary.built[#summary.built + 1] = plugin.name
    else
      item.build_failed = true
      fail(berr)
    end
  end
end

--- Prepare a new clutch.rex checkout in a staging directory, leaving the live one untouched:
--- a local clone of it (sharing its objects) with its git config, `me.url` as origin, checked
--- out at the target `pick` returns and signature-checked. `pick(staged)` may fetch. If the
--- target is the commit `unchanged`, nothing is staged and `staged` is nil with no error.
--- On any failure the staging directory is removed.
---@param me table
---@param pick fun(staged: table): table?, string?
---@param unchanged? string
---@return table? staged
---@return table? target
---@return string? err
local function stage_me(me, pick, unchanged)
  local staged = stage(me)
  local function fail(err)
    Fs.rm_rf(staged.dir)
    return nil, nil, err
  end
  local ok, err = Git.clone_local(me.dir, staged.dir)
  if not ok then
    return fail(err)
  end
  -- Keep the live repo's settings: remotes, branch tracking, and for a partial clone (as the
  -- bootstrap makes) the promisor settings that let git fetch blobs it doesn't have yet.
  local cfg = Fs.read_file(Util.join(me.dir, ".git", "config"))
  if cfg then
    -- Never creates the directory: if the staging clone was removed (another process took
    -- the lock and swept it), this fails instead of recreating it (review 9).
    local wok, werr = Fs.write_in_dir(Util.join(staged.dir, ".git", "config"), cfg)
    if not wok then
      return fail("Could not copy git config: " .. tostring(werr))
    end
  end
  local _, oerr = Git.sync_origin(staged)
  if oerr then
    return fail(oerr)
  end
  local target, terr = pick(staged)
  if not target then
    return fail(terr or "Could not resolve update target")
  end
  if unchanged and target.commit == unchanged then
    Fs.rm_rf(staged.dir)
    return nil, target, nil
  end
  if should_verify_signature(me) then
    local sok, serr = Git.verify_signature(staged.dir, target.tag_oid or target.tag or target.commit, target.tag ~= nil)
    if not sok then
      return fail("Signature verification failed (refusing update): " .. tostring(serr))
    end
  end
  -- The clone has no index or files yet, so this is a plain first checkout.
  local cok, cerr = Git.checkout(staged, target, { fresh = true })
  if not cok then
    return fail(cerr or "Checkout failed")
  end
  local head = Git.rev_parse(staged.dir, "HEAD")
  if not head or head ~= target.commit then
    return fail("HEAD (" .. tostring(head) .. ") does not match " .. tostring(target.commit) .. " after checkout")
  end
  return staged, target, nil
end

--- Swap a staged checkout in for the live clutch.rex. The live one is renamed aside first and
--- renamed back if the swap fails; `Me.recover` handles a run that dies between the renames.
--- A staged version that needs a newer Rex than this server (`Me.check_requirement`) is removed
--- instead, and nothing else changes.
---@param me table
---@param staged table
---@param list "updated"|"restored"
---@return boolean ok
---@return string? err
local function swap_me(me, staged, list)
  -- Update and Restore both stop here, after staging and before the swap, when the new version
  -- needs a newer Rex: it is read from the staged commit's objects, none of which run
  -- (decision 44).
  local rok, rerr = Me.check_requirement(staged.dir, list == "restored" and "restore" or "update")
  if not rok then
    -- Fenced like the removal after a failed swap: a run that lost the lock stops here.
    Oplock.ensure()
    local removed, rmerr = Fs.rm_rf(staged.dir)
    if not removed then
      -- An old Rex holds back every Update, and each one stages a clone. The next run's sweep
      -- tries this one again, but a removal that keeps failing leaves one more each time, so
      -- the summary says it.
      rerr = ("%s (the staged copy %s could not be removed: %s)"):format(
        tostring(rerr),
        staged.dir,
        tostring(rmerr or "no reason given")
      )
    end
    return false, rerr
  end
  -- Every module is in memory before the files change, so this run never mixes versions.
  Me.preload()
  -- Fenced before each rename and the removal: an owner that lost the lock halfway leaves the
  -- backup for the new owner's `Me.recover` (review 5). Noted as soon as the new checkout is
  -- in place, before the fence that guards removing the backup.
  attempt(me.name, me.dir, "swap")
  local ok, err = Fs.swap_dir(staged.dir, me.dir, Me.aside_path(), Oplock.ensure, function()
    note_change(me.name, me.dir, list)
  end)
  if not ok then
    Oplock.ensure()
    Fs.rm_rf(staged.dir)
  end
  return ok, err
end

--- When `name`'s lockfile entry is rejected and this update may not replace it, fail it in
--- `summary` (nothing fetched or checked out, the entry left as is) and return true. Moving the
--- checkout while keeping the bad pin would leave the two disagreeing, and silently rewriting
--- the pin would hide a broken or tampered entry behind a routine update.
---
--- An update may replace it only when it names the plugin and the plugin isn't pinned: a pinned
--- plugin is never updated, so naming it can't repair the entry either. Callers check this
--- before skipping a pinned plugin (or a clutch.rex with local changes), so an update never
--- reports success for a plugin whose entry it can't repair (review 6). The failed item carries
--- `rejected_pin = true`, which Sync's build step reads to leave the checkout alone.
---@param name string
---@param named table<string, boolean>
---@param summary table
---@param pinned? boolean
---@return boolean
local function refuse_rejected_pin(name, named, summary, pinned)
  if named[name] and not pinned then
    return false
  end
  local why = Lock.rejected(name)
  if not why then
    return false
  end
  local fix
  if pinned then
    fix = ("%s is pinned (`pin = true`), so no update changes it: edit or remove the entry in %s, or unpin it and update it by name"):format(
      name,
      Config.options.lockfile
    )
  else
    fix = ("Update it by name (`cmd=%s`, or from its picker) to pin the commit it lands on, or edit or remove the entry in %s"):format(
      name == Me.NAME and "self-update" or ("update plugin=" .. name),
      Config.options.lockfile
    )
  end
  summary.failed[#summary.failed + 1] = {
    name = name,
    error = ("%s; not updating %s. %s"):format(why, name, fix),
    rejected_pin = true,
  }
  return true
end

--- Update clutch.rex's own checkout, when that is safe (see `Me.manageable`). The new version is
--- prepared in a staging directory and swapped in only once it is checked out and verified.
---@param me table
---@param summary table
---@param named table<string, boolean> the plugins this update names (see `select_plugins`)
local function update_me(me, summary, named)
  local ok, reason, kind = Me.manageable(me)
  -- A checkout outside the plugin root (or not one clutch.rex can read) isn't managed here, and
  -- its lockfile entry isn't written from it: skip it whatever the entry says. A managed one
  -- reports a rejected entry before the pinned and local-changes skips (review 6).
  if not ok and kind == "location" then
    ---@cast reason string
    Me.skip(summary, reason)
    return
  end
  if refuse_rejected_pin(me.name, named, summary, me.pin) then
    return
  end
  if not ok then
    ---@cast reason string
    Me.skip(summary, reason)
    return
  end
  if me.pin then
    summary.pinned[#summary.pinned + 1] = me.name
    return
  end
  Me.preload()
  local before = Git.info(me.dir) or {}
  Progress.emit("fetching", me.name)
  local staged, _, err = stage_me(me, function(st)
    local refs, ref_err = update_refs(me, st.dir)
    if not refs then
      return nil, ref_err
    end
    return with_update_target(st, refs, nil, Git.fetch(st, refs.refspecs, refs.ordinary ~= nil))
  end, before.commit)
  if err then
    summary.failed[#summary.failed + 1] = { name = me.name, error = err }
    return
  end
  if not staged then
    summary.up_to_date[#summary.up_to_date + 1] = me.name
    return
  end
  local sok, serr = swap_me(me, staged, "updated")
  if not sok then
    summary.failed[#summary.failed + 1] = { name = me.name, error = serr }
    return
  end
  local after = Git.info(me.dir) or {}
  summary.updated[#summary.updated + 1] = {
    name = me.name,
    from = before.short_commit or before.commit,
    to = after.short_commit or after.commit,
    branch = after.branch,
    tag = after.tag,
    subject = after.subject,
  }
end

--- The plugins an update brought to their latest commit (or found there) without failing: their
--- lockfile entries may be rewritten even when the file's entry is one `Lock.check_entry` rejects.
---@param summary table
---@return table<string, boolean>
local function updated_cleanly(summary)
  local names = {}
  for _, item in ipairs(summary.updated) do
    names[item.name] = true
  end
  for _, name in ipairs(summary.up_to_date) do
    names[name] = true
  end
  for _, item in ipairs(summary.failed) do
    names[item.name] = nil
  end
  return names
end

--- Update installed remote plugins (skipping pinned and local plugins).
---@param opts? {plugins?: string[]|string, lockfile?: boolean, force?: boolean}
---@return {updated: table[], up_to_date: string[], pinned: string[], skipped: string[], failed: table[], built: string[]}
local function update_unlocked(opts, selection)
  opts = opts or {}
  sweep_staging()
  Spec.update_state()

  local summary = {
    updated = {},
    up_to_date = {},
    pinned = {},
    skipped = {},
    failed = {},
    built = {},
  }

  local jobs = {}
  local candidates = {}
  local me = selection.me
  local named = selection.named

  for _, plugin in ipairs(selection.plugins) do
    -- Local, dev and virtual plugins have no lockfile entry to keep (Lock.update drops theirs),
    -- and a plugin that isn't installed is Install's business (it refuses a rejected entry).
    if plugin._.is_local or plugin.virtual or not plugin._.installed or not Git.is_repo(plugin.dir) then
      summary.skipped[#summary.skipped + 1] = plugin.name
    elseif refuse_rejected_pin(plugin.name, named, summary, plugin.pin) then
      -- Its lockfile entry is invalid and this update may not replace it: nothing changes. This
      -- comes before the pinned skip, so a pinned plugin's bad entry is reported too.
    elseif plugin.pin then
      summary.pinned[#summary.pinned + 1] = plugin.name
    else
      local valid, err = Git.validate_url(plugin.url)
      local refs
      if valid then
        refs, err = update_refs(plugin, Git.origin_matches(plugin) and plugin.dir or nil)
      end
      if not refs then
        summary.failed[#summary.failed + 1] = { name = plugin.name, error = err }
      else
        candidates[#candidates + 1] = { plugin = plugin, refs = refs }
        jobs[#jobs + 1] = refs.source and check_job(plugin, refs.ns, refs.source.extra)
          or {
            name = plugin.name,
            argv = Git.fetch_argv(plugin, refs.refspecs, refs.ordinary ~= nil),
            cwd = plugin.dir,
            env = GIT_ENV,
            timeout = Config.options.git.timeout or 120,
          }
      end
    end
  end

  local results = Runner.run_parallel(jobs, { verb = "fetching" })

  for _, candidate in ipairs(candidates) do
    local plugin = candidate.plugin
    local r = results[plugin.name]
    local target, err = with_update_target(plugin, candidate.refs, function(proposed)
      proposed.source = candidate.refs.source
      apply_update(plugin, proposed, summary, opts.force)
    end, r and r.ok, r and r.error)
    if not target then
      summary.failed[#summary.failed + 1] = {
        name = plugin.name,
        error = err or "Could not resolve update target",
      }
    end
  end

  -- clutch.rex last: it is staged and swapped in after every plugin is done (see update_me).
  if me then
    update_me(me, summary, named)
  end

  Spec.update_state()
  if opts.lockfile ~= false then
    local repair = {}
    for name in pairs(updated_cleanly(summary)) do
      repair[name] = named[name]
    end
    summary.lock_error = update_lockfile({ repair = repair })
  end
  Spec.refresh_shell()
  local shell_st = Shell.sync_loaders()
  summary.shell_pending = shell_st.pending
  summary.shell_changed = shell_st.changed
  summary.shell_error = shell_st.error
  return summary
end

--- Remove unmanaged plugin directories from `Config.options.root`.
---@param opts? {dry_run?: boolean, lockfile?: boolean}
---@return {removed: string[], failed: table[], dry_run: boolean, deferred?: string}
local function clean_unlocked(opts)
  opts = opts or {}
  Spec.check_metadata()
  Spec.update_state()
  local root_prefix = Config.options.root .. "/"
  local summary = {
    removed = {},
    failed = {},
    dry_run = opts.dry_run == true,
    deferred = Config.spec and Config.spec.incomplete_metadata or nil,
  }
  if summary.deferred then
    return summary
  end

  for _, item in ipairs(Config.to_clean or {}) do
    -- Extra guard: ONLY delete paths strictly inside Config.options.root.
    if item.dir:sub(1, #root_prefix) ~= root_prefix then
      summary.failed[#summary.failed + 1] = {
        name = item.name,
        error = "Refusing to clean path outside plugin root: " .. item.dir,
      }
    elseif opts.dry_run then
      summary.removed[#summary.removed + 1] = item.name
    else
      Oplock.ensure()
      attempt(item.name, item.dir, "removal")
      Progress.emit("removing", item.name)
      local ok, err = Fs.rm_rf(item.dir)
      -- Gone, or partly gone: either way the next config load must see it, also when this
      -- returns a failed summary rather than raising (review 9).
      note_change(item.name, item.dir, "removed", not ok)
      if ok then
        summary.removed[#summary.removed + 1] = item.name
      else
        summary.failed[#summary.failed + 1] = {
          name = item.name,
          error = (err or "Failed to remove directory") .. " (the directory may be partly removed)",
          partly_removed = true,
        }
      end
    end
  end

  Spec.update_state()
  if not opts.dry_run then
    Builds.forget(summary.removed)
  end
  if not opts.dry_run and opts.lockfile ~= false then
    summary.lock_error = update_lockfile()
  end
  if not opts.dry_run then
    Spec.refresh_shell()
    local shell_st = Shell.sync_loaders()
    summary.shell_error = shell_st.error
  end
  return summary
end

--- Put clutch.rex at its locked commit by staging that commit and swapping it in.
---@param me table
---@param entry {commit: string}
---@param summary table
local function restore_me(me, entry, summary)
  local info = Git.info(me.dir) or {}
  if info.commit == entry.commit then
    summary.unchanged[#summary.unchanged + 1] = me.name
    return
  end
  Me.preload()
  Progress.emit("restoring", me.name)
  local staged, target, err = stage_me(me, function(st)
    local sha = Git.rev_parse(st.dir, entry.commit)
    if not sha then
      Git.fetch(st)
      sha = Git.rev_parse(st.dir, entry.commit)
    end
    if not sha then
      return nil, "Locked commit not found: " .. entry.commit
    end
    return { kind = "commit", ref = sha, commit = sha }
  end)
  if not err and staged then
    local sok, serr = swap_me(me, staged, "restored")
    if not sok then
      err = serr
    end
  end
  if err or not staged then
    summary.failed[#summary.failed + 1] = { name = me.name, error = err or "Restore failed" }
    return
  end
  -- `stage_me` returns a staged checkout only with its target.
  ---@cast target -?
  summary.restored[#summary.restored + 1] = {
    name = me.name,
    from = info.short_commit,
    to = target.commit:sub(1, 7),
  }
end

--- Put one installed plugin at its locked commit. Nothing changes before the commit is found
--- and, when required, its signature verified, also when only a forced reset at the locked
--- commit (or finishing its submodules) is needed. A plugin with an unfinished forced discard
--- fails unless `force` is set; a forced discard that fails after it started changing files is
--- reported as restored too (see apply_update).
---@param plugin table
---@param entry ClutchLockEntry
---@param summary table
---@param force? boolean
local function restore_plugin(plugin, entry, summary, force)
  local function fail(err)
    summary.failed[#summary.failed + 1] = { name = plugin.name, error = err }
  end
  ---@type string[]|boolean|nil
  local pending, perr = Git.discard_pending(plugin.dir)
  pending = pending ~= nil
  if pending and not force then
    return fail("Held back: " .. Git.DISCARD_INCOMPLETE .. (perr and ("; can't read the record: " .. perr) or ""))
  end
  if Approval.required(plugin) then
    if (entry.url and entry.url ~= plugin.url) or not Git.origin_matches(plugin) then
      return fail("Restore requires the approved source to match the checkout and the lockfile")
    end
    local allowed, reason = Approval.check(plugin, entry.commit)
    if not allowed then
      return fail(reason)
    end
  end
  local info = Git.info(plugin.dir) or {}
  local same = info.commit == entry.commit
  if not same then
    local allowed, reason = Approval.check_block(plugin, entry.commit, "restore")
    if not allowed then
      return fail(reason)
    end
  end
  local discard = force and (info.dirty or pending)
  local incomplete = Git.submodules_incomplete(plugin)
  if same and not discard and not incomplete then
    summary.unchanged[#summary.unchanged + 1] = plugin.name
    return
  end
  Progress.emit("restoring", plugin.name)
  local sha = same and info.commit or Git.rev_parse(plugin.dir, entry.commit)
  if not sha then
    Git.fetch(plugin)
    sha = Git.rev_parse(plugin.dir, entry.commit)
  end
  if not sha then
    return fail("Locked commit not found: " .. entry.commit)
  end
  if should_verify_signature(plugin) then
    local sig_ok, sig_err = Git.verify_signature(plugin.dir, sha, false)
    if not sig_ok then
      return fail("Signature verification failed (refusing restore): " .. tostring(sig_err))
    end
  end
  --- See `partly_changed` in apply_update.
  local function partly_changed()
    local forced = Git.discard_pending(plugin.dir) ~= nil
    note_change(plugin.name, plugin.dir, "restored", true)
    summary.restored[#summary.restored + 1] = {
      name = plugin.name,
      from = info.short_commit,
      to = info.short_commit,
      discard_incomplete = forced or nil,
      checkout_incomplete = not forced or nil,
      checkout_retry = not forced and (Git.at_commit(plugin.dir, sha) and "plain" or "force") or nil,
    }
  end
  if same then
    if discard then
      attempt(plugin.name, plugin.dir, "forced discard")
      local dok, derr, dchanged = Git.discard_changes(plugin.dir)
      if not dok then
        if dchanged then
          partly_changed()
        end
        return fail(derr)
      end
    end
    if discard then
      note_change(plugin.name, plugin.dir, "restored")
    end
    local reconciled = finish_submodules(plugin, summary, "restored")
    if discard or reconciled then
      summary.restored[#summary.restored + 1] = {
        name = plugin.name,
        from = info.short_commit,
        to = info.short_commit,
        discarded = discard or nil,
        submodules = reconciled or nil,
      }
    end
    return
  end
  local cok, cerr, moved, changed, mark_only =
    checkout_in_place(plugin, { kind = "commit", ref = sha, commit = sha }, force)
  if cok or moved then
    note_change(plugin.name, plugin.dir, "restored", not cok)
  end
  if not cok and not moved then
    if mark_only then
      note_change(plugin.name, plugin.dir, "marked")
    elseif changed then
      partly_changed()
    end
    return fail(cerr or "Restore checkout failed")
  end
  local item = {
    name = plugin.name,
    from = info.short_commit,
    to = sha:sub(1, 7),
    discarded = discard or nil,
  }
  summary.restored[#summary.restored + 1] = item
  if not cok then
    item.submodules_failed = true
    return fail(cerr or "git submodule update failed")
  end
  if plugin.build then
    local bok, berr = run_build(plugin, sha)
    if bok then
      summary.built[#summary.built + 1] = plugin.name
    else
      item.build_failed = true
      fail(berr)
    end
  end
end

--- Restore plugins to exact commits recorded in `clutch-lock.json`.
---@param opts? {plugins?: string[]|string, force?: boolean}
---@return {restored: table[], installed: table[], unchanged: string[], skipped: string[], failed: table[], built: string[]}
local function restore_unlocked(opts, selection)
  opts = opts or {}
  Lock.reset()
  local lock = Lock.load()
  local summary = { restored = {}, installed = {}, unchanged = {}, skipped = {}, failed = {}, built = {} }

  -- First install any missing plugins that are in the spec (at their locked commits), and
  -- report what that did: a new checkout is a change, a failed clone is a failure.
  local inst = M.install({ plugins = opts.plugins, lockfile = false, restore = true })
  local fresh = {}
  for _, item in ipairs(inst.installed or {}) do
    summary.installed[#summary.installed + 1] = item
    fresh[item.name] = true
  end
  for _, item in ipairs(inst.failed or {}) do
    summary.failed[#summary.failed + 1] = item
    fresh[item.name] = true
  end
  for _, name in ipairs(inst.built or {}) do
    summary.built[#summary.built + 1] = name
  end
  Spec.update_state()

  for _, plugin in ipairs(selection.plugins) do
    local entry = lock[plugin.name]
    if fresh[plugin.name] then
      -- Reported above.
    elseif plugin._.is_local or plugin.virtual or not plugin._.installed or entry == nil then
      summary.skipped[#summary.skipped + 1] = plugin.name
    else
      local ok_entry, eerr = Lock.check_entry(plugin.name, entry)
      if ok_entry then
        restore_plugin(plugin, entry, summary, opts.force)
      else
        summary.failed[#summary.failed + 1] = { name = plugin.name, error = eerr }
      end
    end
  end

  -- clutch.rex last, staged and swapped like an update, and only when it may change itself.
  local me = selection.me
  if me then
    local entry = lock[me.name]
    local ok, reason = Me.manageable(me)
    if entry == nil then
      Me.skip(summary, "the lockfile has no entry for " .. me.name)
    elseif not ok then
      ---@cast reason string
      Me.skip(summary, reason)
    else
      local ok_entry, eerr = Lock.check_entry(me.name, entry)
      if ok_entry then
        restore_me(me, entry, summary)
      else
        summary.failed[#summary.failed + 1] = { name = me.name, error = eerr }
      end
    end
  end

  if unsettled(inst) then
    return summary
  end
  Spec.refresh_shell()
  local shell_st = Shell.sync_loaders()
  summary.shell_pending = shell_st.pending
  summary.shell_changed = shell_st.changed
  summary.shell_error = shell_st.error
  return summary
end

-- A preview selects one plugin before Check can expand an empty selection to
-- everything. Don't include Git diagnostics or old build errors in this report.
local function preview_update(names, summary)
  local function fail(reason)
    summary.failed[#summary.failed + 1] = { name = "preview", error = reason }
  end
  local name = type(names) == "string" and names or Util.is_list(names) and #names == 1 and names[1]
  if not Spec.validate_name(name) then
    return fail("Choose one installed plugin for Preview Update")
  end
  local plugin
  for configured, entry in pairs(Config.plugins) do
    if Spec.fold_name(configured) == Spec.fold_name(name) then
      plugin = entry
      break
    end
  end
  if not plugin or plugin.pin or Builds.exempt(plugin) or not plugin._.installed or not Git.is_repo(plugin.dir) then
    return fail("Preview Update needs one installed, unpinned Git plugin")
  end
  if not Git.validate_url(plugin.url) then
    return fail("Invalid source for " .. plugin.name)
  end

  local ns = Git.check_ns()
  local ok, preview, reason = pcall(function()
    local results = Runner.run_parallel({ check_job(plugin, ns) }, { verb = "checking" })
    if not results[plugin.name] or not results[plugin.name].ok then
      return nil, "Could not fetch " .. plugin.name
    end
    return require("clutch.manage.preview").compare(plugin, ns)
  end)
  -- Even an interrupted comparison or a failed fetch may have written refs.
  local cleaned, removed = pcall(Git.check_cleanup, plugin.dir, ns)
  if not cleaned or not removed then
    fail("Could not remove temporary check refs for " .. plugin.name)
  end
  if not ok or not preview then
    return fail(ok and reason or "Could not preview " .. plugin.name)
  end
  summary.preview = preview
  if preview.current == preview.target then
    summary.up_to_date[1] = plugin.name
  else
    summary.updates[1] = { name = plugin.name, current = preview.current, target = preview.target }
  end
  -- Some reasons quote the on-disk record (or a read error). Do not copy
  -- anything from those files to the preview, even on a broken installation.
  local needed = Builds.needs_build(plugin, preview.current)
  if needed then
    local changed = needed == Builds.STEP_CHANGED
    summary.needs_build[1] = { name = plugin.name, reason = changed and needed or "current checkout needs a build" }
  end
end

---@class ClutchCheckOptions: ClutchPluginSelection
---@field preview? boolean Show the committed changes for a single installed plugin

--- Check for available updates without modifying any plugin working trees. Runs without the
--- operation lock, so it changes nothing an operation relies on: it fetches each spec URL into
--- a ref namespace of this run's own (`Git.check_ns`, `Git.check_fetch_argv`), removes it when
--- done (`Git.check_cleanup`), and leaves origin, its remote-tracking branches, tags,
--- FETCH_HEAD, and the git config alone.
---@param opts? ClutchCheckOptions
---@return {updates: table[], up_to_date: string[], pinned: string[], skipped: string[], failed: table[], needs_build: table[], self_skipped?: string, preview?: table}
function M.check(opts)
  opts = opts or {}
  Spec.update_state()

  local summary = { updates = {}, up_to_date = {}, pinned = {}, skipped = {}, failed = {}, needs_build = {} }
  Builds.reset()
  if opts.preview then
    preview_update(opts.plugins, summary)
    return summary
  end
  local jobs = {}
  local candidates = {}
  local selection = select_plugins(opts)
  if #selection.failed > 0 then
    summary.failed = selection.failed
    summary.invalid_selection = true
    return summary
  end
  local plugins = selection.plugins
  local ns = Git.check_ns()

  for _, plugin in ipairs(plugins) do
    local commit = plugin.build and plugin._.installed and not Builds.exempt(plugin) and Git.current_commit(plugin.dir)
    local reason, rec = Builds.needs_build(plugin, commit or nil)
    if reason then
      summary.needs_build[#summary.needs_build + 1] = {
        name = plugin.name,
        reason = reason,
        error = rec and rec.error or nil,
      }
    end
  end

  -- clutch.rex is checked like any plugin, but only when it may update itself.
  local me = selection.me
  if me then
    local ok, reason = Me.manageable(me)
    if not ok then
      ---@cast reason string
      Me.skip(summary, reason)
    else
      plugins[#plugins + 1] = me
    end
  end

  for _, plugin in ipairs(plugins) do
    if not plugin._.is_local and not plugin.virtual and plugin._.installed and Git.is_repo(plugin.dir) then
      if plugin.pin then
        summary.pinned[#summary.pinned + 1] = plugin.name
      else
        local ok_url, uerr = Git.validate_url(plugin.url)
        if not ok_url then
          summary.failed[#summary.failed + 1] = { name = plugin.name, error = uerr }
        else
          candidates[#candidates + 1] = plugin
          jobs[#jobs + 1] = check_job(plugin, ns)
        end
      end
    end
  end

  local results = Runner.run_parallel(jobs, { verb = "checking" })

  for _, plugin in ipairs(candidates) do
    local r = results[plugin.name]
    if not r or not r.ok then
      summary.failed[#summary.failed + 1] = {
        name = plugin.name,
        error = r and r.error or "Fetch failed",
      }
    else
      local info = Git.info(plugin.dir) or {}
      local target, terr = Git.resolve_target(plugin, { ns = ns })
      if not target then
        summary.failed[#summary.failed + 1] = {
          name = plugin.name,
          error = terr or "Could not resolve target",
        }
      elseif info.commit and target.commit and info.commit ~= target.commit then
        local behind = Git.count_between(plugin.dir, info.commit, target.commit)
        summary.updates[#summary.updates + 1] = {
          name = plugin.name,
          current = info.short_commit,
          target = target.commit:sub(1, 7),
          ref = target.ref,
          behind = behind,
        }
      else
        summary.up_to_date[#summary.up_to_date + 1] = plugin.name
      end
    end
    -- Also after a failed fetch, which may have written some refs.
    local cok, cerr = Git.check_cleanup(plugin.dir, ns)
    if not cok then
      Util.log("warn", ("Could not remove check refs from %s: %s"):format(plugin.dir, tostring(cerr)))
    end
  end

  return summary
end

local INSTALL_FIELDS = { "installed", "skipped", "failed", "built" }
local UPDATE_FIELDS = { "updated", "up_to_date", "pinned", "skipped", "failed", "built" }
local CLEAN_FIELDS = { "removed", "failed" }
local BUILD_FIELDS = { "built", "up_to_date", "skipped", "failed" }

--- The summary of an operation that did nothing.
---@param fields string[]
---@return table
local function empty(fields)
  local summary = {}
  for _, f in ipairs(fields) do
    summary[f] = {}
  end
  return summary
end

local function stopped_sync(inst)
  return {
    install = inst,
    clean = empty(CLEAN_FIELDS),
    update = empty(UPDATE_FIELDS),
    build = empty(BUILD_FIELDS),
  }
end

--- Run `install`, `clean`, and `update` in sequence (mirrors `:Lazy sync`), then build the
--- plugins that still need a build (a failed or changed build the other steps didn't retry).
---@param opts? {plugins?: string[]|string, force?: boolean}
---@return {install: table, clean: table, update: table, build: table}
local function sync_unlocked(opts)
  opts = opts or {}
  Builds.begin()
  local inst = M.install({ plugins = opts.plugins, lockfile = false })
  if unsettled(inst) then
    return stopped_sync(inst)
  end
  -- An update can introduce new requests after Sync's cleanup step. Always
  -- leave removal to a separate Clean in this mode, even with discovery off.
  if Config.spec and (Config.options.security.explicit_dependencies or Approval.enabled()) then
    Config.spec.incomplete_metadata = Config.spec.incomplete_metadata
      or (
        Approval.enabled() and "Revision approval is enabled. Run Clean Unused separately after reloading."
        or "Explicit dependencies are enabled. Run Clean Unused separately after reloading."
      )
  end
  local cln = M.clean({ lockfile = false })
  -- A Sync of everything names no plugin, so a rejected lockfile entry stops that plugin. A Sync
  -- that names plugins names them for the update step too, like an update that names them.
  local upd = M.update({ plugins = opts.plugins, lockfile = true, force = opts.force })
  -- A plugin whose submodules are missing isn't built; when install or update already reported
  -- it as failed, the build skips it instead of reporting it again. Nor is one the update left
  -- alone for a rejected lockfile entry: its checkout stays as it is until the entry is fixed.
  local reported, refused = {}, {}
  for _, step in ipairs({ inst, upd }) do
    for _, item in ipairs(step.failed or {}) do
      reported[item.name] = true
      if item.rejected_pin then
        refused[item.name] = true
      end
    end
  end
  local bld = M.build({
    plugins = opts.plugins,
    needed = true,
    skip_attempted = true,
    reported = reported,
    refused = refused,
  })
  return {
    install = inst,
    clean = cln,
    update = upd,
    build = bld,
  }
end

--- Run build hooks. By default only for plugins that need a build (see `Builds.needs_build`).
--- `force` rebuilds every installed plugin with a `build`; so does naming plugins, unless
--- `needed` is set.
--- A plugin whose submodules aren't set up isn't built (see `run_build`): it fails, or is
--- skipped when `reported` (a set of names) says an earlier step already reported it. Plugins in
--- `refused` (Sync's update left them alone for a rejected lockfile entry) are skipped too.
---@param opts? {plugins?: string[]|string, force?: boolean, needed?: boolean, skip_attempted?: boolean, reported?: table<string, boolean>, refused?: table<string, boolean>}
---@return {built: string[], up_to_date: string[], skipped: string[], failed: table[]}
local function build_unlocked(opts, selection)
  opts = opts or {}
  Builds.reset()
  local all = opts.force == true or (opts.plugins ~= nil and not opts.needed)
  local summary = { built = {}, up_to_date = {}, skipped = {}, failed = {}, skip_reasons = {} }
  for _, plugin in ipairs(selection.plugins) do
    if not plugin._.installed or not plugin.build then
      summary.skipped[#summary.skipped + 1] = plugin.name
      summary.skip_reasons[plugin.name] = plugin._.installed and "no build step" or "not installed"
    elseif opts.skip_attempted and Builds.attempted(plugin.name) then
      summary.skipped[#summary.skipped + 1] = plugin.name
    elseif opts.refused and opts.refused[plugin.name] then
      summary.skipped[#summary.skipped + 1] = plugin.name
    elseif opts.reported and opts.reported[plugin.name] and Git.submodules_incomplete(plugin) then
      summary.skipped[#summary.skipped + 1] = plugin.name
    elseif not all and not Builds.needs_build(plugin, Git.current_commit(plugin.dir)) then
      summary.up_to_date[#summary.up_to_date + 1] = plugin.name
    else
      local ok, err = run_build(plugin)
      if ok then
        summary.built[#summary.built + 1] = plugin.name
      else
        summary.failed[#summary.failed + 1] = {
          name = plugin.name,
          error = err,
        }
      end
    end
  end
  return summary
end

--- A decision changes the grant record, offline hint and shell loaders. The
--- optional build runs separately under a new hold of the operation lock.
local function revision_unlocked(opts)
  local result = Revision.run(opts or {}, stage, check_job, run_build)
  if result.saved and result.action ~= "skip" then
    local plugin = Config.plugins[result.name]
    note_change(plugin.name, plugin.dir, "approval")
    if result.action == "approve" and result.target ~= "current" then
      Revision.remember(plugin, result.target, result.current, result.commit)
    end
    local shell = Shell.sync_loaders()
    result.shell_error = shell.error
  end
  return result
end

--- Summaries returned when another process holds the operation lock.
local function busy(fields)
  return function(err)
    local summary = empty(fields)
    summary.busy, summary.failed = err, { { name = "clutch.rex", error = err } }
    return summary
  end
end

---@param fn function
---@param fields string[]
---@param on_busy? fun(err: string): table
local function locked(fn, fields, on_busy)
  on_busy = on_busy or busy(fields)
  return function(opts)
    if
      fn ~= revision_unlocked
      and opts
      and (opts.token ~= nil or opts.action ~= nil or opts.target ~= nil or opts.site ~= nil or opts.grant ~= nil)
    then
      error("Revision decisions require clutch.revision", 0)
    end
    if opts and (opts.preview or opts.show_build) then
      error("Preview Update requires clutch.check with preview = true", 0)
    end
    return Oplock.with_lock(function(hold)
      -- This call took the lock (it isn't one of Sync's steps re-entering it): it owns the
      -- acquisition's change list and hands it on. Tied to the hold, not to a counter.
      local outermost = hold.depth == 1
      if outermost then
        last_changes = hold.changes
        Builds.reset()
        Lock.reset()
      end
      -- Rejected names start no operation. Even an unreadable snapshot must
      -- not cause a reload (and possibly an automatic install) in that case.
      local selection
      if fn ~= clean_unlocked and fn ~= revision_unlocked then
        selection = select_plugins(opts)
        -- Restore and Sync include clutch.rex only in the steps that
        -- manage it. It cannot be installed or built on its own.
        if outermost and selection.named[Me.NAME] and (fn == install_unlocked or fn == build_unlocked) then
          selection.failed[1] = { name = Me.NAME, error = "Use Update clutch.rex to manage this checkout" }
        end
        if #selection.failed > 0 then
          local result = empty(fields)
          result.failed = selection.failed
          if fn == sync_unlocked then
            result = stopped_sync(result)
          end
          result.invalid_selection = true
          if outermost then
            result.changes = {}
          end
          return result
        end
      end
      -- Only a build from the review can change checkout files. It gets
      -- the usual before/after comparison, including on failure.
      local compare_state = fn ~= revision_unlocked or (opts and opts.action == "build")
      local before_ok, before
      if outermost and compare_state then
        before_ok, before = pcall(State.snapshot)
      end
      --- Add what differs on disk now from the first snapshot to the acquisition's list. Runs on
      --- both exits, after a lost lock too (a difference the new owner made costs one reload).
      local function compare(operation_error)
        local after_ok, after = pcall(State.snapshot)
        if before_ok and after_ok then
          for _, c in ipairs(State.diff(before, after)) do
            hold.changes[#hold.changes + 1] = c
          end
        else
          -- Unknown counts as changed.
          local why = tostring(before_ok and after or before)
          -- If the operation raised the same diagnostic, keep the reload note but
          -- let the failure carry the message once.
          local detail
          if why ~= operation_error then
            detail = "could not read the state: " .. why
          end
          note_change(Me.NAME, Config.options.root, "state", false, detail)
        end
      end
      local ok, res = pcall(function()
        if fn == revision_unlocked then
          return fn(opts)
        end
        -- Plugins installed before build tracking get a record before anything changes them,
        -- and plugins this operation installed without a `build` get one afterwards. (Each
        -- operation refreshes `plugin._.installed` itself.)
        Builds.adopt()
        local r = fn(opts, selection)
        Builds.adopt()
        return r
      end)
      if outermost and compare_state then
        compare(not ok and tostring(res) or nil)
      end
      if not ok then
        -- Whatever raised, what changed before it stays reported (see `note_change`).
        if outermost then
          for _, c in ipairs(hold.changes) do
            res = Git.partial_error(res, c.dir, c.name, { partial = c.partial, list = c.list, what = c.what })
          end
        end
        error(res, 0)
      end
      if outermost and type(res) == "table" then
        -- A returned summary carries them too: a failed step may have changed things.
        res.changes = Util.tbl_deep_extend("force", {}, hold.changes)
      end
      return res
    end, on_busy)
  end
end

--- Install missing remote plugins. See `install_unlocked`.
M.install = locked(install_unlocked, INSTALL_FIELDS)
--- Update installed remote plugins. See `update_unlocked`.
M.update = locked(update_unlocked, UPDATE_FIELDS)
--- Remove unmanaged plugin directories. See `clean_unlocked`.
M.clean = locked(clean_unlocked, CLEAN_FIELDS)
--- Restore plugins to locked commits. See `restore_unlocked`.
M.restore = locked(restore_unlocked, { "restored", "installed", "unchanged", "skipped", "failed", "built" })
--- Install, clean, update, and build. See `sync_unlocked`.
M.sync = locked(sync_unlocked, INSTALL_FIELDS, function(err)
  return {
    busy = err,
    install = busy(INSTALL_FIELDS)(err),
    clean = busy(CLEAN_FIELDS)(err),
    update = busy(UPDATE_FIELDS)(err),
    build = busy(BUILD_FIELDS)(err),
  }
end)
--- Run build hooks that need to run. See `build_unlocked`.
M.build = locked(build_unlocked, BUILD_FIELDS)

--- Review, approve, skip or revoke one plugin's revision and build.
M.revision = locked(revision_unlocked, {})

--- Select checkouts in the server, which owns the loaded spec, even when the pane runs Git.
---@param opts? ClutchPluginSelection
---@return {name: string, dir: string}[]
function M.log_repos(opts)
  local selection = select_plugins(opts)
  local out = {}
  for _, plugin in ipairs(selection.plugins) do
    if plugin.dir and not plugin.virtual and plugin._.installed and Git.is_repo(plugin.dir) then
      out[#out + 1] = { name = plugin.name, dir = plugin.dir }
    end
  end
  local me = selection.me
  if me and me.dir and Git.is_repo(me.dir) then
    out[#out + 1] = { name = me.name, dir = me.dir }
  end
  return out
end

--- Fetch git log entries for one or all installed git plugins.
---@param opts? {plugins?: string[]|string, limit?: integer}
---@return table<string, table[]>
function M.log(opts)
  return (Git.logs(M.log_repos(opts), opts and opts.limit))
end

-- Only a completed startup can tell us what the runtime did. A worker
-- stops at spec capture. A disk rescan can never tell us which code ran.
local function activation(plugin)
  local state = plugin._
  if not Loader._started then
    return "unknown"
  elseif state.held_back or state.explicit_dependency_hold then
    return "held"
  elseif state.error then
    return "failed"
  elseif state.loaded or state.me then
    return "active"
  elseif state.cond == false then
    return "disabled"
  elseif state.on_demand then
    return "on_demand"
  end
  return "unknown"
end

-- Read the decision again for each report. The running server may still
-- remember an earlier refusal, or have loaded before permission was revoked.
local function revision_hold(plugin)
  if not Approval.required(plugin) then
    return nil
  end
  if not plugin._.installed then
    return "Not installed. Review and approve the target if needed, then run Install or Restore"
  end
  local ok, reason, grant, head = Approval.current(plugin)
  if not ok then
    return reason
  end
  if not Git.origin_matches(plugin) then
    return "The checkout's origin differs from the approved source"
  end
  local _, dirty = Strict.clean(plugin)
  return dirty, grant, head
end

--- Return structured status for all configured, disabled, and cleanable plugins.
---@return table
function M.status()
  Spec.update_state()
  -- Another worker or the user may have changed the proposed Restore pin.
  -- A status read inside a build must preserve the worker's in-memory pins.
  if not Oplock.current() then
    Lock.reset()
  end
  Lock.load()
  Builds.reset()
  local plugins = {}
  for _, plugin in ipairs(select_plugins().plugins) do
    local git_info = (plugin.dir and not plugin.virtual and plugin._.installed and Git.is_repo(plugin.dir))
        and Git.info(plugin.dir)
      or nil
    local lock_entry = Lock.get(plugin)
    local needs_build, build_rec = Builds.needs_build(plugin, git_info and git_info.commit or nil)
    local revision_reason, revision_grant, revision_head = revision_hold(plugin)
    if revision_head and git_info and git_info.commit and git_info.commit ~= revision_head then
      -- A run moved it between the two reads, so the rows below would be about two commits.
      revision_reason, revision_grant = "The checkout moved while its status was read. Check Status again", nil
    end
    -- Why the checkout isn't complete (see `Git.incomplete_reason`), or nil.
    local incomplete = plugin._.installed and Git.incomplete_reason(plugin) or nil
    local proposal = not incomplete and Revision.proposal(plugin, git_info and git_info.commit) or nil
    if proposal and not plugin._.installed then
      revision_reason = "Not installed"
    end
    -- Why the block may not start from this checkout although the plugin may load. Read from disk,
    -- so it can differ from what the last config load decided (`block` below).
    local block_reason
    if revision_grant and not revision_reason then
      block_reason = select(2, Approval.check_block(plugin, revision_head))
    end
    plugins[#plugins + 1] = {
      name = plugin.name,
      dir = plugin.dir,
      url = plugin.url,
      installed = plugin._.installed == true,
      -- Why the plugin's directory is unusable (a dangling symlink), or nil.
      broken = plugin._.broken,
      -- Keep the legacy booleans. The commit below was verified by this
      -- runtime and can differ from the checkout after a failed reload.
      activation = activation(plugin),
      runtime_commit = Loader._started and (plugin._.loaded or plugin._.on_demand) and plugin._.revision_verified
        or nil,
      loaded = plugin._.loaded ~= nil,
      load_time_ms = plugin._.loaded and plugin._.loaded.time or nil,
      load_reason = plugin._.loaded and plugin._.loaded.reason or nil,
      lazy = plugin.lazy == true,
      local_plugin = plugin._.is_local == true,
      dev = plugin.dev == true,
      virtual = plugin.virtual == true,
      pin = plugin.pin == true,
      cond = plugin._.cond ~= false,
      branch = git_info and git_info.branch or plugin.branch,
      commit = git_info and git_info.short_commit or nil,
      full_commit = git_info and git_info.commit or nil,
      tag = git_info and git_info.tag or nil,
      dirty = git_info and git_info.dirty or false,
      locked_commit = lock_entry and lock_entry.commit and lock_entry.commit:sub(1, 7) or nil,
      dependencies = plugin.dependencies or {},
      error = plugin._.error,
      revision = Approval.required(plugin) or nil,
      revision_hold = revision_reason,
      needs_approval = Approval.missing(revision_reason) or nil,
      revision_grant = revision_grant,
      block_approval = block_reason,
      -- A review can settle it. A command that is too long to approve needs a change in the spec.
      needs_block_approval = Approval.missing_block(block_reason) or nil,
      approved_proposal = proposal,
      has_build = not not plugin.build,
      -- Why the plugin's build has to run (nil when it doesn't), and whether that kept it from
      -- loading when the config last loaded.
      needs_build = not revision_reason and needs_build or nil,
      held_back = plugin._.held_back ~= nil,
      -- Why it was held back, as the loader recorded it. It stays until the config loads
      -- again, also once `needs_build` and `incomplete` (read from disk just now) are clear.
      held_back_reason = plugin._.held_back,
      dependency_hold = plugin._.explicit_dependency_hold,
      dependency_notes = plugin._.dependency_notes,
      -- The checkout's submodules aren't set up, a forced discard didn't finish, or an ordinary
      -- checkout stopped partway. `incomplete` is the reason as text, whichever it is
      -- (unreadable git metadata included), so no held-back plugin is listed without one.
      submodules_incomplete = incomplete == Git.SUBMODULES_INCOMPLETE or nil,
      discard_incomplete = incomplete == Git.DISCARD_INCOMPLETE or nil,
      checkout_incomplete = incomplete == Git.CHECKOUT_INCOMPLETE or nil,
      incomplete = incomplete or nil,
      build = plugin.build and build_rec and {
        commit = build_rec.commit and build_rec.commit:sub(1, 7) or nil,
        ok = build_rec.ok ~= false,
        time = build_rec.time,
        error = build_rec.error,
        adopted = build_rec.adopted,
      } or nil,
      -- What the last config load did with its block program (`clutch.core.block`), or nil.
      block = plugin._.block,
    }
  end

  -- clutch.rex itself: always loaded, never lazy; `managed` says whether it updates itself.
  local me = Me.get()
  if me then
    local git_info = Git.is_repo(me.dir) and Git.info(me.dir) or nil
    local managed, reason = Me.manageable(me)
    local lock_entry = Lock.get(me)
    plugins[#plugins + 1] = {
      name = me.name,
      dir = me.dir,
      url = me.url,
      installed = me._.installed == true,
      activation = activation(me),
      loaded = true,
      lazy = false,
      local_plugin = false,
      dev = false,
      virtual = false,
      pin = me.pin == true,
      cond = true,
      me = true,
      managed = managed,
      skip_reason = reason,
      branch = git_info and git_info.branch or me.branch,
      commit = git_info and git_info.short_commit or nil,
      full_commit = git_info and git_info.commit or nil,
      tag = git_info and git_info.tag or nil,
      dirty = git_info and git_info.dirty or false,
      locked_commit = lock_entry and lock_entry.commit and lock_entry.commit:sub(1, 7) or nil,
      dependencies = {},
    }
  end

  local disabled = Util.tbl_keys(Config.disabled or {})
  table.sort(disabled)

  local to_clean = {}
  for _, item in ipairs(Config.to_clean or {}) do
    to_clean[#to_clean + 1] = { name = item.name, dir = item.dir }
  end

  return {
    version = Config.version,
    status_source = Loader._started and "runtime" or "spec",
    runtime_observed = Loader._started,
    review_site = Approval.enabled() and Approval.site() or nil,
    root = Config.options.root,
    lockfile = Config.options.lockfile,
    setup_ms = Config.stats.setup_ms,
    plugins = plugins,
    disabled = disabled,
    to_clean = to_clean,
  }
end

--- Verify integrity of all remote plugins against clutch-lock.json, URL policy, working tree, and optional signatures.
---@param opts? ClutchPluginSelection
---@return {ok: boolean, verified: table[], issues: table[], skipped: {name: string, reason: string}[]}
function M.verify(opts)
  Spec.update_state()
  Lock.reset()
  Builds.reset()
  local lock = Lock.load()
  local verified = {}
  local issues = {}
  local skipped = {}

  -- clutch.rex is verified like a plugin when it lives in the plugin root. A development
  -- checkout elsewhere is yours to manage, so it is listed as skipped instead.
  local selection = select_plugins(opts)
  for _, failure in ipairs(selection.failed) do
    issues[#issues + 1] = { name = failure.name, problems = { failure.error } }
  end
  local plugins = selection.plugins
  local me = selection.me
  if me then
    local ok, reason = Me.in_place(me)
    if ok then
      plugins[#plugins + 1] = me
    else
      skipped[#skipped + 1] = { name = me.name, reason = reason }
    end
  end

  for _, plugin in ipairs(plugins) do
    if not plugin._.is_local and not plugin.virtual then
      local plugin_issues = {}
      local commit
      local revision_reason = revision_hold(plugin)
      if revision_reason then
        plugin_issues[#plugin_issues + 1] = revision_reason
      end
      local ok_url, uerr = Git.validate_url(plugin.url)
      if not ok_url then
        plugin_issues[#plugin_issues + 1] = uerr
      end
      if not plugin._.installed then
        plugin_issues[#plugin_issues + 1] = "not installed"
      elseif not Git.is_repo(plugin.dir) then
        plugin_issues[#plugin_issues + 1] = "not a git repository"
      else
        local info = Git.info(plugin.dir) or {}
        commit = info.commit
        local origin = Git.get_origin(plugin.dir)
        if plugin.url and origin and origin ~= plugin.url then
          plugin_issues[#plugin_issues + 1] = "origin URL mismatch (" .. origin .. " ~= " .. plugin.url .. ")"
        end
        if info.dirty then
          plugin_issues[#plugin_issues + 1] = "working tree has uncommitted modifications"
        end
        local pin = lock[plugin.name]
        if not pin or not Git.is_full_sha(pin.commit) then
          plugin_issues[#plugin_issues + 1] = "missing or invalid full commit SHA in clutch-lock.json"
        elseif pin.url and plugin.url and pin.url ~= plugin.url then
          plugin_issues[#plugin_issues + 1] = "lockfile URL ("
            .. pin.url
            .. ") differs from spec URL ("
            .. plugin.url
            .. ")"
        elseif info.commit ~= pin.commit then
          plugin_issues[#plugin_issues + 1] = "HEAD ("
            .. tostring(info.short_commit or info.commit)
            .. ") does not match lockfile ("
            .. pin.commit:sub(1, 7)
            .. ")"
        end
        if should_verify_signature(plugin) then
          local sok, serr = Git.verify_signature(plugin.dir, "HEAD", false)
          if not sok then
            plugin_issues[#plugin_issues + 1] = "commit signature verification failed: " .. tostring(serr)
          end
        end
      end
      local needs_build, rec = Builds.needs_build(plugin, commit)
      if needs_build then
        plugin_issues[#plugin_issues + 1] = "needs build: "
          .. needs_build
          .. (rec and rec.error and (" (" .. rec.error .. ")") or "")
      end

      if #plugin_issues == 0 then
        local info = Git.info(plugin.dir) or {}
        verified[#verified + 1] = {
          name = plugin.name,
          commit = info.commit,
          short_commit = info.short_commit,
        }
      else
        issues[#issues + 1] = {
          name = plugin.name,
          problems = plugin_issues,
        }
      end
    end
  end

  return {
    ok = #issues == 0,
    invalid_selection = #selection.failed > 0 or nil,
    verified = verified,
    issues = issues,
    skipped = skipped,
  }
end

--- Run a diagnostic health check. An action passes its context as `ctx`, so that Health can ask
--- its server which blocks run. Without it Health says that it can't tell. `status` is that
--- server's `server.status`, when the caller has it already.
---@param opts? {ctx?: ClutchContext, status?: table}
---@return {ok: boolean, git?: string, root: string, lockfile: string, checks: table[], checkout_checks_ms?: number}
function M.health(opts)
  local checks = {}
  local all_ok = true
  local function record(level, label, detail)
    if level == "error" then
      all_ok = false
    end
    checks[#checks + 1] = { level = level, label = label, detail = detail }
  end

  local elapsed = Config.stats.checkout_checks_ms
  if elapsed then
    record(
      "info",
      "checkout checks",
      ("%.2fms of %.2fms in the last completed clutch.setup(). Rex allows 5s for the whole config."):format(
        elapsed,
        Config.stats.setup_ms
      )
    )
  end

  local git_ver, git_raw = Git.version()
  if not git_ver then
    record("error", "git", "git executable not found")
  else
    record("ok", "git", git_raw)
    if git_ver < require("clutch.manage.semver").version("2.19.0") and Config.options.git.filter ~= false then
      record("warn", "git filter", "git < 2.19.0 does not support --filter=blob:none; set git.filter = false")
    end
  end

  local rex_cli = Process.find_rex_cli()
  if rex_cli then
    record("ok", "rex CLI", rex_cli)
  else
    record("warn", "rex CLI", "rex CLI not found (in-app config reload unavailable)")
  end

  local native = Native.status()
  if native and native.problem then
    record("warn", "native helper", "not in use, Lua does its work: " .. native.problem)
  elseif native then
    record("ok", "native helper", ("%s (%s)"):format(native.path, native.version or "?"))
  end

  if Fs.is_dir(Config.options.root) then
    record("ok", "plugin root", Config.options.root)
  else
    record("info", "plugin root", Config.options.root .. " (will be created on first install)")
  end

  if Config.spec then
    for _, n in ipairs(Config.spec.notifs or {}) do
      record(n.level, "spec", n.msg)
    end
  end

  Spec.update_state()
  Lock.reset()
  Builds.reset()
  local lock = Lock.load()
  -- Asked at most once, and only when there is a block to ask about.
  ---@type ClutchBlockAnswer?
  local answer
  for _, plugin in ipairs(select_plugins().plugins) do
    if plugin._.broken then
      record("error", plugin.name, plugin._.broken)
    elseif not plugin._.installed then
      record("warn", plugin.name, "not installed (run clutch_install or clutch_sync)")
    elseif plugin._.error then
      record("error", plugin.name, plugin._.error)
    elseif plugin.dir and not plugin.virtual and not plugin._.is_local and Git.is_repo(plugin.dir) then
      local info = Git.info(plugin.dir)
      if info and info.dirty then
        record("warn", plugin.name, "working tree has uncommitted changes")
      end
      local incomplete = Git.incomplete_reason(plugin)
      if incomplete == Git.DISCARD_INCOMPLETE then
        record("warn", plugin.name, incomplete .. " (not loaded)")
      elseif incomplete then
        record("warn", plugin.name, incomplete .. " (not loaded; run clutch_update or clutch_restore)")
      end
      local origin = Git.get_origin(plugin.dir)
      if plugin.url and origin and origin ~= plugin.url then
        record(
          "warn",
          plugin.name,
          "origin (" .. origin .. ") differs from spec url (" .. plugin.url .. "); run clutch_update to sync"
        )
      end
      local pin = lock[plugin.name]
      local locked_ok, locked_err = true, nil
      if pin then
        locked_ok, locked_err = Lock.check_entry(plugin.name, pin)
      end
      if not locked_ok then
        record("warn", plugin.name, locked_err)
      elseif pin and info and info.commit and pin.commit ~= info.commit then
        record(
          "info",
          plugin.name,
          "HEAD (" .. info.short_commit .. ") differs from lockfile (" .. pin.commit:sub(1, 7) .. ")"
        )
      end
      local needs_build, rec = Builds.needs_build(plugin, info and info.commit or nil)
      if needs_build then
        record(
          "warn",
          plugin.name,
          "needs build: "
            .. needs_build
            .. (rec and rec.error and (" (" .. rec.error .. ")") or "")
            .. (plugin._.needs_build and "; not loaded" or "")
            .. "; run Plugins: Sync or Plugins: Build"
        )
      end
    end
    -- Only what is wrong with the block itself: the plugin's own state is reported above.
    local block = plugin._.block
    if block and block.problem then
      record(block.unsupported and "info" or "warn", plugin.name, "block not declared: " .. tostring(block.reason))
    elseif block and block.declared then
      answer = answer or Block.ask(opts and opts.ctx, opts and opts.status)
      local level, text = Block.live(block.name, answer)
      record(level, plugin.name, text)
    elseif not block and plugin.block then
      -- This Lua isn't the server's, so it doesn't know what the server's config load decided. A
      -- `rex do` run is one: the server it reaches may have another config.
      local level, text = Block.live("", Block.ask())
      record(level, plugin.name, text)
    end
  end

  local me = Me.get()
  if me then
    local ok, reason, kind = Me.manageable(me)
    if not ok then
      record(kind == "dirty" and "warn" or "info", me.name, "does not update itself: " .. tostring(reason))
    else
      local info = Git.info(me.dir)
      local origin = Git.get_origin(me.dir)
      if me.url and origin and origin ~= me.url then
        record("info", me.name, "origin (" .. origin .. ") differs from " .. me.url .. "; the next update switches it")
      end
      local pin = lock[me.name]
      local locked_ok, locked_err = true, nil
      if pin then
        locked_ok, locked_err = Lock.check_entry(me.name, pin)
      end
      if not locked_ok then
        record("warn", me.name, locked_err)
      elseif pin and info and info.commit and pin.commit ~= info.commit then
        record(
          "info",
          me.name,
          "HEAD (" .. info.short_commit .. ") differs from lockfile (" .. pin.commit:sub(1, 7) .. ")"
        )
      end
    end
  end

  if #(Config.to_clean or {}) > 0 then
    local names = {}
    for _, c in ipairs(Config.to_clean) do
      names[#names + 1] = c.name
    end
    record("info", "unmanaged plugins", "run clutch_clean to remove: " .. table.concat(names, ", "))
  end

  local shell_st = Shell.status()
  for _, item in ipairs(shell_st.changed or {}) do
    record(
      "warn",
      item.name,
      "shell hooks modified since approval (" .. table.concat(item.shells, ", ") .. "); review in Plugins: Shell Hooks"
    )
  end
  for _, item in ipairs(shell_st.pending or {}) do
    record(
      "warn",
      item.name,
      "shell hooks pending approval (" .. table.concat(item.shells, ", ") .. "); run Plugins: Shell Hooks"
    )
  end
  for _, item in ipairs(shell_st.errors or {}) do
    record("error", item.name, "shell hook " .. item.rel .. " (" .. item.shell .. "): " .. item.error)
  end

  return {
    ok = all_ok,
    git = git_raw,
    root = Config.options.root,
    lockfile = Config.options.lockfile,
    checks = checks,
    checkout_checks_ms = elapsed,
  }
end

--- Return startup & per-plugin load timings.
---@return {setup_ms: number, checkout_checks_ms?: number, plugins: {name: string, time_ms: number, reason: table}[]}
function M.profile()
  local items = {}
  for _, plugin in pairs(Config.plugins) do
    if plugin._.loaded then
      items[#items + 1] = {
        name = plugin.name,
        time_ms = plugin._.loaded.time or 0,
        reason = plugin._.loaded.reason or {},
      }
    end
  end
  table.sort(items, function(a, b)
    if a.time_ms ~= b.time_ms then
      return a.time_ms > b.time_ms
    end
    return a.name < b.name
  end)
  return {
    setup_ms = Config.stats.setup_ms,
    checkout_checks_ms = Config.stats.checkout_checks_ms,
    plugins = items,
  }
end

--- Trigger `rex config reload` on the local Rex server.
--- Runs detached after a brief delay by default so the calling Rex action exits
--- cleanly before the server cancels in-flight Lua actions during reload.
---@param opts? {delay?: number, sync?: boolean, check?: boolean, server?: string}
---@return {reloaded: boolean, scheduled?: boolean, output?: string, error?: string}
function M.reload_config(opts)
  opts = opts or {}
  local cli = Process.find_rex_cli()
  if not cli then
    return { reloaded = false, error = "Could not locate the `rex` CLI executable" }
  end

  local env = opts.server and { REX_SERVER = opts.server } or nil
  if opts.check ~= false then
    local chk, cerr = Process.exec({ cli, "--autostart=false", "config", "check" }, { timeout = 15, env = env })
    if not chk or not chk.ok then
      return {
        reloaded = false,
        error = cerr or (chk and Util.trim(chk.stderr ~= "" and chk.stderr or chk.stdout)) or "rex config check failed",
      }
    end
  end

  if opts.sync then
    local res, err = Process.exec({ cli, "--autostart=false", "config", "reload" }, { timeout = 15, env = env })
    if not res or not res.ok then
      return {
        reloaded = false,
        error = err or (res and Util.trim(res.stderr ~= "" and res.stderr or res.stdout)) or "rex config reload failed",
      }
    end
    return {
      reloaded = true,
      output = Util.trim(res.stdout),
    }
  end

  local delay = opts.delay or 0.15
  local handle, err
  local later = Platform.windows
    and Native.command(
      "run",
      "--delay-ms",
      ("%d"):format(math.ceil(delay * 1000)),
      "--",
      cli,
      "--autostart=false",
      "config",
      "reload"
    )
  if later then
    -- `run` writes to the files these name: a background run's own, when one asked for this.
    local values = { CLUTCH_JOB_LOG = false, CLUTCH_JOB_PID = false, CLUTCH_JOB_EXIT = false }
    ---@cast values table<string, string|false>
    values.REX_SERVER = opts.server
    handle, err = Process.start(later, { detach = true, stdout = false, stderr = false, env = values })
  elseif Platform.windows then
    -- Whole seconds there: `ping` is the clock (`Win.later`).
    local argv, values = Win.later({ cli, "--autostart=false", "config", "reload" }, math.max(1, math.ceil(delay)))
    if argv then
      ---@cast values table<string, string>
      values.REX_SERVER = opts.server
      handle, err = Process.start(argv, { detach = true, stdout = false, stderr = false, env = values })
    else
      err = tostring(values)
    end
  else
    handle, err = Process.start({
      "/bin/sh",
      "-c",
      'sleep "$1"; exec "$2" --autostart=false config reload',
      "sh",
      tostring(delay),
      cli,
    }, { detach = true, stdout = false, stderr = false, env = env })
  end
  if not handle then
    return { reloaded = false, error = err or "Failed to schedule rex config reload" }
  end
  return {
    reloaded = true,
    scheduled = true,
    output = "Scheduled `rex config reload`",
  }
end

M.shell_status = Shell.status
M.shell_review = Shell.review
M.shell_approve = Shell.approve
M.shell_revoke = Shell.revoke
M.shell_sync = Shell.sync_loaders

return M
