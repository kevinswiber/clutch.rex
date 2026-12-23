--- Block plugins (experimental, Rex 1.1). A plugin's spec may name a program in its checkout
--- (`block`), and the config load declares it to Rex with `rex.plugin`, which runs it as a block
--- plugin. Only the user's spec declares one: plugin metadata can't. The program runs in place,
--- under the name `clutch.<the plugin's name in lower case>`, and only while the plugin itself may
--- load and clutch.rex ran its build for the commit it is on (docs/decisions.md 46).
---
--- Nothing calls `rex.plugin.restart`. The program's environment holds a stamp that changes with
--- the commit and with every recorded build, so the reload a run ends in changes the entry, and
--- Rex restarts the program. An entry that is left out stops the program at that reload.
local Approval = require("clutch.manage.approval")
local Builds = require("clutch.manage.builds")
local Config = require("clutch.core.config")
local Git = require("clutch.manage.git")
local Platform = require("clutch.core.platform")
local Source = require("clutch.core.source")
local Spec = require("clutch.core.spec")
local Strict = require("clutch.core.strict")
local Util = require("clutch.core.util")

--- What the last config load did with a plugin's block, kept in `plugin._.block`.
---@class ClutchBlockState
---@field name string the name Rex knows it by
---@field program? string its path inside the plugin, as the spec gives it
---@field declared? boolean `rex.plugin` took it
---@field reason? string why it wasn't declared
---@field problem? boolean the block itself is at fault, not the plugin's state
---@field invalid? boolean the spec or the name is wrong
---@field unsupported? boolean this system or this Rex has no block plugins

--- The build records that one declaration pass judges by, read from disk once, when a plugin
--- first needs them: `records`, or `err` when builds.json couldn't be read.
---@class ClutchBlockBuilds
---@field read? boolean
---@field records? table<string, ClutchBuildRecord>
---@field err? string

---@class ClutchBlockCheck
---@field program string
---@field args string[]
---@field env table<string, string>
---@field settings? table

---@class ClutchCoreBlock
local M = {}

--- The variable that holds a block program's stamp: the build record's commit, time and build
--- count (`<commit>.<time>.<seq>`, or `<commit>.<time>` for a record from before builds were
--- counted), or the checked-out commit for a plugin without a tracked build. A checkout whose
--- commit `.git`'s files don't give (Git's reftable format) has no stamp then.
M.STAMP = "CLUTCH_BLOCK_STAMP"

--- Stands in for `rex.plugin` when set: tests put a recorder here, or false for a Rex that has
--- no block plugins.
---@type RexPlugin|fun(spec: RexPluginSpec)|false|nil
M._declare = nil

--- The names declared in this config load, each with the state its declaration left. Kept
--- across a second `setup()` in the same load, so that it doesn't declare a name again (Rex keeps
--- the first entry with a name) and its plugin still says what Rex has.
---@type table<string, ClutchBlockState>
M._declared = {}

--- Whether this config load warned already that no block starts here (Windows, or a Rex without
--- `rex.plugin`). Kept like `M._declared`.
M._warned = false

--- The main chunk of the config load that `M._declared` belongs to. Every load compiles its own,
--- and a second `setup()` in the same load has the same one.
---@type function?
M._chunk = nil

--- Forget the names declared so far, as a new config load does. For tests.
function M.reset()
  M._declared = {}
  M._warned = false
  M._chunk = nil
end

--- What declares a block: `M._declare`, else Rex's `rex.plugin` (Rex 1.1 and later), else nil.
--- Found by what Rex has, never by its version.
---@return (RexPlugin|fun(spec: RexPluginSpec))?
function M.api()
  if M._declare ~= nil then
    return M._declare or nil
  end
  if type(rex) == "table" then
    local api = rex.plugin
    if type(api) == "table" or type(api) == "function" then
      return api
    end
  end
  return nil
end

--- The longest block name Rex takes, in bytes. Rex ignores an entry with a longer one, with only a
--- warning. With `clutch.` in front, that leaves 57 bytes for the plugin's name.
local MAX_NAME = 64

--- The name Rex knows `plugin`'s block by: `clutch.` and the plugin's name in lower case. Plugin
--- names are one name in any letter case, so no two plugins share one. The second result says
--- why Rex would refuse the name, when it would.
---@param plugin table
---@return string name
---@return string? reason
function M.name(plugin)
  local name = "clutch." .. Spec.fold_name(plugin.name)
  if not name:match("^[a-z0-9][a-z0-9._-]*[a-z0-9]$") then
    return name,
      ("Rex doesn't take the name `%s`. Give the plugin a name that ends in a letter or a digit with `name = ...`"):format(
        name
      )
  end
  if #name > MAX_NAME then
    return name,
      ("Rex takes a block name of at most %d bytes, and `%s` has %d. Give the plugin a shorter name with `name = ...`"):format(
        MAX_NAME,
        name,
        #name
      )
  end
  return name, nil
end

local FIELDS = { program = true, args = true, env = true, settings = true }
local MAX_PROGRAM, MAX_ARGS, MAX_ARG = 255, 64, 4096

--- Whether every number in `value`, a copy `Spec.sanitize_plain_data` made, is finite, as a key
--- and as a value. Rex refuses NaN and infinities in settings and ignores the whole entry.
---@param value any
---@return boolean
local function finite(value)
  if type(value) == "number" then
    return value == value and value ~= math.huge and value ~= -math.huge
  end
  if type(value) == "table" then
    for k, v in pairs(value) do
      if not finite(k) or not finite(v) then
        return false
      end
    end
  end
  return true
end

--- `text` for a message, with each control character as `?`.
---@param text any
---@return string
local function shown(text)
  return (tostring(text):gsub("%c", "?"))
end

--- `block` in one shape, or nil and why it can't be declared. Reads nothing on disk.
---@param block any `plugin.block`, neither nil nor false
---@return ClutchBlockCheck?
---@return string? reason for the user's own screen: it can quote the spec
---@return string? at which part is wrong, in words that quote nothing from the spec
local function check(block)
  if block == true then
    return nil,
      "`block = true` is reserved for a later version. Give the program's path",
      "It should be a path or a table"
  end
  if type(block) == "string" then
    block = { program = block }
  elseif type(block) ~= "table" then
    return nil, "`block` should be a string or a table, not a " .. type(block), "It should be a path or a table"
  elseif getmetatable(block) ~= nil or (type(block.args) == "table" and getmetatable(block.args) ~= nil) then
    -- A metatable can give another program at every read, and what a review shows, what it approves
    -- and what Rex gets are separate reads.
    return nil, "`block` and `block.args` should be plain tables, without a metatable", "It should be a plain table"
  end
  local unknown = {}
  for k in pairs(block) do
    if not FIELDS[k] then
      unknown[#unknown + 1] = shown(k)
    end
  end
  if #unknown > 0 then
    table.sort(unknown)
    return nil, "unknown block field `" .. unknown[1] .. "`", "It has a field clutch.rex doesn't know"
  end

  local program = block.program
  if type(program) ~= "string" or program == "" then
    return nil,
      "`block.program` should be the program's path inside the plugin, such as `bin/name`",
      "Check `block.program`"
  end
  if #program > MAX_PROGRAM then
    return nil, ("the program's path is longer than %d bytes"):format(MAX_PROGRAM), "Check `block.program`"
  end
  -- `Util.norm` catches `//` and a closing `/`. Nothing else here refuses `.`.
  local plain = Spec.is_safe_rel_path(program) and Util.norm(program) == program
  for seg in program:gmatch("[^/]+") do
    if seg == "." or seg:lower() == ".git" then
      plain = false
    end
  end
  if not plain then
    return nil,
      ("`%s` isn't a plain relative path inside the plugin. Leave out a leading `/`, `~`, `.`, `..`, `.git` and backslashes"):format(
        shown(program)
      ),
      "Check `block.program`"
  end

  local args = {}
  if block.args ~= nil then
    if not Util.is_list(block.args) then
      return nil, "`block.args` should be a list of strings", "Check `block.args`"
    end
    -- `Util.is_list` compares the number of keys with `#`, which a table with holes can pass. Count
    -- the keys and look up every index up to that count.
    local count = 0
    for _ in pairs(block.args) do
      count = count + 1
    end
    if count > MAX_ARGS then
      return nil, ("`block.args` has more than %d arguments"):format(MAX_ARGS), "Check `block.args`"
    end
    for i = 1, count do
      local value = block.args[i]
      if value == nil then
        return nil, "`block.args` should be a list of strings", "Check `block.args`"
      end
      if type(value) ~= "string" or #value > MAX_ARG or value:find("\0", 1, true) then
        return nil,
          ("argument %d of `block.args` should be a string of at most %d bytes with no NUL"):format(i, MAX_ARG),
          "Check `block.args`"
      end
      args[i] = value
    end
  end

  local env = {}
  if block.env ~= nil then
    if type(block.env) ~= "table" then
      return nil, "`block.env` should be a table of names and strings", "Check `block.env`"
    end
    local names = {}
    for k in pairs(block.env) do
      names[#names + 1] = k
    end
    table.sort(names, function(a, b)
      return tostring(a) < tostring(b)
    end)
    for _, k in ipairs(names) do
      local value = block.env[k]
      if type(k) ~= "string" or not k:match("^[A-Za-z_][A-Za-z0-9_]*$") then
        return nil, ("`block.env` has a name Rex can't pass on: `%s`"):format(shown(k)), "Check `block.env`"
      end
      if type(value) ~= "string" or value:find("\0", 1, true) then
        return nil, ("`block.env.%s` should be a string with no NUL"):format(k), "Check `block.env`"
      end
      env[k] = value
    end
  end

  local settings
  if block.settings ~= nil then
    local clean = type(block.settings) == "table" and Spec.sanitize_plain_data(block.settings) or nil
    if not clean or not finite(clean) then
      return nil,
        "`block.settings` should be a table of plain data: tables, strings, finite numbers and booleans",
        "Check `block.settings`"
    end
    if next(clean) ~= nil then
      settings = clean
    end
  end
  return { program = program, args = args, env = env, settings = settings }, nil
end

--- The block a spec asks for, for someone who decides about a revision of its plugin.
---@class ClutchNamedBlock
---@field name? string the name Rex would know it by
---@field program? string its path inside the plugin
---@field arguments? boolean it gets arguments
---@field reason? string what is wrong with it, when it can't be declared; then the rest is missing
---@field change? string what the revision does to the program (`Preview.review` adds it)
---@field link? boolean the program is a symbolic link in the revision (`Preview.review` adds it)

--- The block that `plugin`'s spec asks for, or nil without one. Reads nothing on disk, and says
--- nothing about whether the block starts now. A review is saved in a job record, so nothing from
--- the arguments, the environment, the settings, or a program path that isn't valid goes in it.
---@param plugin table
---@return ClutchNamedBlock?
function M.named(plugin)
  if plugin.block == nil or plugin.block == false then
    return nil
  end
  local spec, _, at = check(plugin.block)
  if not spec then
    return { reason = at }
  end
  local name, bad_name = M.name(plugin)
  if bad_name then
    return { reason = bad_name }
  end
  return { name = name, program = spec.program, arguments = #spec.args > 0 or nil }
end

---@param spec ClutchBlockCheck
---@return string[]
local function command_of(spec)
  return { spec.program, unpack(spec.args) }
end

--- The command that revision approval asks about: the program, as the spec gives its path, and its
--- arguments. Nil when no block of `plugin` could start: without one, when it isn't valid, and on
--- Windows. A Rex without `rex.plugin` still gives it, since the `rex` that runs an operation and
--- the server can be different versions, and the server can get Rex 1.1 after the approval.
---@param plugin table
---@return string[]?
function M.command(plugin)
  if Platform.windows or plugin.block == nil or plugin.block == false then
    return nil
  end
  local spec = check(plugin.block)
  if not spec or select(2, M.name(plugin)) then
    return nil
  end
  return command_of(spec)
end

--- Judge the records on disk at declaration, shared by the blocks in this pass.
--- A block requires a build clutch.rex ran itself. Activation also accepts an adopted one.
---@param plugin table
---@param builds ClutchBlockBuilds
---@return ClutchBuildRecord? record
---@return string? reason
---@return boolean? problem
local function check_build(plugin, builds)
  if not builds.read then
    builds.records, builds.err = Builds.read_disk()
    builds.read = true
  end
  local records = builds.records
  if not records then
    return nil, tostring(builds.err), true
  end
  -- `.git`'s files give the commit without a process. Strict and approval mode have it already.
  local commit = Git.head_commit(plugin.dir) or plugin._.lock_verified
  local needs = Builds.needs_build(plugin, commit, records, true)
  if needs then
    return nil, needs
  end
  local rec = records[plugin.name]
  if type(rec) ~= "table" or rec.ok ~= true or rec.pending or rec.adopted then
    return nil, "clutch.rex hasn't run its build on this machine. Rebuild it once from Manage a Plugin…", true
  end
  return rec
end

--- What this config load does with `plugin`'s block: the entry for `rex.plugin` and the state to
--- keep, or no entry and the state that says why. Nil for a plugin without one (`block` missing
--- or false). A name this config load declared already keeps the state of that declaration, since
--- Rex keeps the first entry with a name, also when a later `setup()` gives the plugin another
--- block or none. The name comes from the plugin's name in lower case, and plugin names are one
--- name in any letter case, so that is always the same plugin.
--- Otherwise the checks go in this order: the spec, the system, Rex, the plugin's state
--- (installed, `cond`, held back, the lockfile), its approval, its build, the program on disk, and
--- the name.
--- Only `strict_lockfile` and revision approval start processes here, to check a plugin the load
--- hasn't loaded.
---@param plugin table
---@param loader table `clutch.core.loader`, or a stand-in that has its `held_back_now`
---@param builds? ClutchBlockBuilds the build records of this pass; read from disk when left out
---@return RexPluginSpec? entry
---@return ClutchBlockState? state
function M.plan(plugin, loader, builds)
  local name, bad_name = M.name(plugin)
  -- Before the spec is looked at: a later `setup()` that changes the block or leaves it out
  -- doesn't change what Rex has.
  local kept = M._declared[name]
  if kept then
    local state = {}
    for k, v in pairs(kept) do
      state[k] = v
    end
    return nil, state
  end
  if plugin.block == nil or plugin.block == false then
    return nil, nil
  end
  local spec, invalid = check(plugin.block)
  if not spec then
    return nil, { name = name, reason = invalid, problem = true, invalid = true }
  end
  local function refuse(reason, problem)
    return nil, { name = name, program = spec.program, reason = reason, problem = problem }
  end
  if Platform.windows then
    local _, state = refuse("clutch.rex doesn't start block plugins on Windows yet", true)
    state.unsupported = true
    return nil, state
  end
  if not M.api() then
    local _, state = refuse("needs Rex 1.1 or later, which has `rex.plugin`", true)
    state.unsupported = true
    return nil, state
  end
  if plugin.virtual then
    return refuse("a virtual plugin has no directory to run a program from", true)
  end
  if not plugin._.installed then
    return refuse("the plugin isn't installed")
  end
  if plugin._.cond == false then
    return refuse("`cond` is false")
  end
  if loader.held_back_now(plugin) then
    return refuse("the plugin is held back: " .. tostring(plugin._.held_back or "see Plugins: Status"))
  end
  -- `strict_lockfile` alone doesn't hold a rejected plugin back (`rejected` in the loader).
  if plugin._.lock_rejected then
    return refuse(plugin._.lock_rejected)
  end
  -- The check activation makes (`Loader.load`), for a plugin this load hasn't loaded, such as a
  -- lazy one. A metadata read may have verified it earlier in the load, and the checkout may have
  -- changed since. A plugin that loaded was checked at its load. A lazy one costs what an eager
  -- one does (decision 24).
  if (Strict.enabled() or Approval.required(plugin)) and not plugin._.is_local and not plugin._.loaded then
    local ok, err = Strict.check(plugin)
    if not ok then
      return refuse(err)
    end
  end
  -- The user decides about the block along with the revision, and it has a grant of its own. The
  -- strict check set the commit, also for a plugin that this load loaded. No approval covers a
  -- block whose name Rex would refuse, and the end of this function says what is wrong with it.
  if not bad_name then
    local allowed, unapproved =
      Config.time_checkout(Approval.check_block, plugin, plugin._.revision_verified, nil, command_of(spec))
    if not allowed then
      return refuse(unapproved, true)
    end
  end
  local rec
  if plugin.build and not Builds.exempt(plugin) then
    local reason, problem
    rec, reason, problem = Config.time_checkout(check_build, plugin, builds or {})
    if not rec then
      return refuse(reason, problem)
    end
  end
  local path = Util.join(plugin.dir, spec.program)
  if not Platform.is_abs(path) then
    return refuse("the plugin's directory isn't an absolute path", true)
  end
  local kind = Platform.kind(path)
  if kind == nil then
    return refuse(("program `%s` is missing. Does it need a build?"):format(spec.program), true)
  elseif kind ~= "file" then
    return refuse(("program `%s` is a directory"):format(spec.program), true)
  end
  if bad_name then
    local _, state = refuse(bad_name, true)
    state.invalid = true
    return nil, state
  end

  local stamp
  if rec then
    local time = tonumber(rec.time)
    local at = time and ("%d"):format(math.floor(time)) or "0"
    stamp = tostring(rec.commit) .. "." .. at
    -- The build count tells two builds of one commit in the same second apart. A record from
    -- before builds were counted keeps the stamp it had.
    local seq = Builds.seq(rec)
    if seq then
      stamp = stamp .. "." .. ("%d"):format(seq)
    end
  else
    stamp = Git.head_commit(plugin.dir)
  end
  -- Set after the user's own variables, so that they can't stand in for it.
  spec.env[M.STAMP] = stamp
  local command = { path }
  for _, value in ipairs(spec.args) do
    command[#command + 1] = value
  end
  local entry = { name = name, command = command }
  if next(spec.env) ~= nil then
    entry.env = spec.env
  end
  entry.settings = spec.settings
  return entry, { name = name, program = spec.program }
end

--- Declare the block of each plugin that may have one at this config load, in the order of their
--- names, and keep what happened in `plugin._.block`. Only while the config loads: Rex reads
--- declarations then. A `rex do` script, an action, a lazy load, and a coroutine declare nothing.
---@param loader table `clutch.core.loader`, or a stand-in that has its `in_config_load` and `held_back_now`
function M.declare_all(loader)
  -- Rex reads declarations from the config chunk, which runs on the main thread. The loader
  -- records no config chunk in a coroutine (decision 24). This asks again, so the pass never
  -- rests on that alone. On the main thread Rex and LuaJIT return nil. A LuaJIT built with Lua
  -- 5.2 compatibility returns the thread and true.
  local co, main = coroutine.running()
  if co and not main then
    return
  end
  if not loader.in_config_load() then
    return
  end
  -- A new config load starts with no names declared. A second `setup()` in this one keeps them.
  if loader._config_chunk ~= M._chunk then
    M._declared = {}
    M._warned = false
    M._chunk = loader._config_chunk
  end
  local plugins = Util.tbl_values(Config.plugins)
  table.sort(plugins, function(a, b)
    return a.name < b.name
  end)
  local api = M.api()
  local unsupported = {}
  local builds = {}
  for _, plugin in ipairs(plugins) do
    local entry, state = M.plan(plugin, loader, builds)
    if entry and state and api then
      -- `rex.plugin` is a table that can be called, which `pcall` takes but its annotation doesn't.
      local ok, err = pcall(function()
        api(entry)
      end)
      if ok then
        -- The record holds what the plugin's state decided: the name and the program. No path,
        -- stamp, arguments, environment or settings: the arguments alone could make the record
        -- too large to hash within the load's five seconds.
        Source.did("block", plugin.name, entry.name, state.program)
        state.declared = true
        M._declared[entry.name] = state
      else
        state.reason = "Rex refused it: " .. tostring(err)
        state.problem = true
      end
    end
    if state and state.unsupported then
      unsupported[#unsupported + 1] = plugin.name
    elseif state and state.problem then
      Util.log(
        state.invalid and "error" or "warn",
        ("Not declaring the block of `%s`: %s"):format(plugin.name, state.reason)
      )
    end
    plugin._.block = state
  end
  -- Once per config load, also across a second `setup()` in it.
  if #unsupported > 0 and not M._warned then
    M._warned = true
    local why = Platform.windows and "clutch.rex doesn't start block plugins on Windows yet"
      or "this Rex has no block plugins (`rex.plugin`, Rex 1.1 or later)"
    Util.log(
      "warn",
      ("Not starting the blocks of %s: %s. Their Lua loads as usual."):format(table.concat(unsupported, ", "), why)
    )
  end
end

--- What Rex answered about the blocks it runs: `server.status`'s `plugins`, or why it can't be
--- told and how much that matters.
---@class ClutchBlockAnswer
---@field plugins? any[] as Rex gave them, unchecked
---@field reason? string
---@field level? "info"|"warn"

--- Ask Rex which blocks it runs. Only an action can (`ctx`, its context): the server that runs it
--- is the one whose config load declared the blocks. Not when `ctx.server` is set, though. Then
--- `rex.call` goes to another machine, whose blocks aren't these (decision 46).
---@param ctx? ClutchContext
---@param status? table this server's `server.status`, when the caller got it for this same request
---@return ClutchBlockAnswer
function M.ask(ctx, status)
  if type(ctx) ~= "table" then
    return {
      reason = "only the server that loaded the config knows. Run `rex do clutch_health --json` on it",
      level = "info",
    }
  elseif ctx.server ~= nil then
    return {
      reason = "this session is on another Rex server. Run Health Check from a session on this machine",
      level = "info",
    }
  end
  if not status then
    local ok, reply, err = pcall(rex.call, "server.status")
    if not ok or type(reply) ~= "table" then
      return {
        reason = "`server.status` failed: " .. shown(not ok and reply or err or "no answer"),
        level = "warn",
      }
    end
    status = reply
  end
  -- Rex leaves the member out when it has no block plugin. So does a Rex that knows of none.
  if type(status.plugins) ~= "table" then
    return {
      reason = "`server.status` listed no block plugins. Rex may have left this one out. "
        .. "`rex config check` and the server's log may say why",
      level = "warn",
    }
  end
  return { plugins = status.plugins }
end

--- Reasons Rex gives while a program is on its way up. They pass within seconds.
local PASSING = { plugin_starting = "starting", plugin_restarting = "restarting" }

--- `n` as "once" or "N times", or nil when it isn't a positive number.
---@param n any
---@return string?
local function times(n)
  if type(n) ~= "number" or n < 1 then
    return nil
  end
  return n == 1 and "once" or ("%d times"):format(n)
end

--- What Health says about a declared block, from what `M.ask` returned. Rex starts a program again
--- after a crash, with growing pauses, so every line speaks of the moment Rex was asked. Only a
--- block that Rex lists with a process and with nothing in its way is "ok".
---@param name string the name the block was declared under
---@param answer ClutchBlockAnswer
---@return "ok"|"info"|"warn" level
---@return string text
function M.live(name, answer)
  if not answer.plugins then
    return answer.level or "warn", "can't tell whether Rex runs the block: " .. tostring(answer.reason)
  end
  local entry
  for _, item in ipairs(answer.plugins) do
    if type(item) == "table" and item.name == name then
      entry = item
      break
    end
  end
  if not entry then
    return "warn",
      ("Rex didn't list the block `%s` when it was asked. The config declared it. `rex config check` and the server's log may say why"):format(
        name
      )
  end

  local last = type(entry.last_error) == "table" and entry.last_error or nil
  local problem = last and type(last.message) == "string" and shown(last.message) or nil
  if last and problem and type(last.plugin_message) == "string" and last.plugin_message ~= "" then
    problem = problem .. " (the program said: " .. shown(last.plugin_message) .. ")"
  end
  local again = times(entry.restarts)
  local state = entry.availability
  if state == nil then
    if type(entry.pid) ~= "number" then
      return "warn", "can't tell whether Rex runs the block: Rex listed it without a process or a reason"
    end
    local text = ("block running when Rex was asked (pid %d)"):format(entry.pid)
    if not problem then
      return "ok", text
    end
    -- Rex keeps the last problem after the program runs again. A program that dies every few
    -- seconds is up in between, so say when it was.
    local at = type(last) == "table" and type(last.at) == "string" and shown(last.at):gsub("%.%d+", "") or nil
    return "info",
      text
        .. (again and (". Rex has started it again " .. again) or "")
        .. ". The last problem was"
        .. (at and (" at " .. at) or "")
        .. ": "
        .. problem
  end

  local why = type(state) == "table" and state.reason or nil
  local said = type(state) == "table" and (state.message or why) or nil
  if PASSING[why] then
    return "info", "block " .. PASSING[why] .. " when Rex was asked. Check again in a moment"
  elseif type(state) == "table" and state.state == "starting" then
    return "info",
      "block starting when Rex was asked: " .. shown(said or "Rex gives no reason") .. ". Check again in a moment"
  end
  if why == "plugin_failed" then
    return "warn",
      "block not running when Rex was asked, and Rex gave up on it: "
        .. (problem or "it failed too many times")
        .. ". Rex tries again when the config reloads or the program's file changes"
  end
  if why == "plugin_crashed" then
    return "warn",
      "block not running when Rex was asked: "
        .. (problem or "the plugin crashed")
        .. ". Rex tries again by itself"
        .. (again and (", and has " .. again .. " so far") or "")
        .. ", so this can change"
  end
  local text = "block not running when Rex was asked: " .. shown(said or "Rex gives no reason")
  if why == "plugin_disabled" then
    -- clutch.rex never declares one that is off, and Rex keeps the first entry with a name.
    text = text .. (". Look for another `rex.plugin` entry named `%s` in your config"):format(name)
  end
  return "warn", text
end

return M
