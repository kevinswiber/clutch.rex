-- The spec's `block` has an approval of its own, next to the revision's (docs/decisions.md 43 and
-- 46). Without it the block doesn't start and no other commit is put in place, and the plugin
-- keeps loading. tests/revision_block_spec.lua has what a review says about the program.
local script_path = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = script_path:match("^(.*)/tests/[^/]+$") or "."
package.path = root_dir
  .. "/lua/?.lua;"
  .. root_dir
  .. "/lua/?/init.lua;"
  .. root_dir
  .. "/tests/?.lua;"
  .. package.path

local Approval = require("clutch.manage.approval")
local Block = require("clutch.core.block")
local Fs = require("clutch.core.fs")
local Git = require("clutch.manage.git")
local Platform = require("clutch.core.platform")
local Review = require("clutch.review")
local Script = require("clutch.script")
local TestGit = require("helpers.git")
local Util = require("clutch.core.util")
local clutch = require("clutch")
local T = require("helpers.revision").new("rev_grant")
local eq, check = T.assert_eq, T.assert_true

local SECRET = "BLOCK_SECRET"
local INSTALLED = "Block approval required. Review the installed revision on this host, or set `block = false`"
local UPDATE = "Block approval required. Review the update on this host, or set `block = false`"
local TOO_LONG = "The block's command is too long to approve (over 16 KiB)"

Block._declare = function() end

--- What a config load would do with the block of `p`: the entry, or nil and the state.
local function plan(p)
  Block.reset()
  return Block.plan(p, require("clutch.core.loader"))
end

--- The block is refused for `reason`, as its own fault, while the plugin stays loaded.
local function withheld(p, reason)
  local entry, state = plan(p)
  eq(entry, nil)
  check(state and state.problem and state.reason:find(reason, 1, true), Util.inspect(state))
  eq(p._.held_back, nil)
  check(p._.loaded)
end

local function head(p)
  return TestGit.run(p.dir, { "rev-parse", "HEAD" })
end

--- The labels of the tasks that are due for `p`.
local function due(p)
  local labels = {}
  for _, task in ipairs(Review.tasks({ T.status_of(p.name) })) do
    labels[#labels + 1] = task.label
  end
  return table.concat(labels, ", ")
end

local function grants(p)
  return select(2, assert(Fs.read_file(Approval.path(p))):gsub("\ngrant ", ""))
end

-- What Windows does is one question, so ask it on every system.
T.test("on Windows no block starts, so none needs an approval", function()
  local windows = Platform.windows
  local function asked(on)
    Platform.windows = on
    local command = select(2, Block.named({ name = "x", block = { program = "bin/p", args = { "a" } } }))
    Platform.windows = windows
    return command
  end
  eq(asked(true), nil)
  eq(table.concat(asked(false), " "), "bin/p a")
end)

if Platform.windows then
  T.test("on Windows a block added after the approval leaves everything as it was", function()
    local repo, _, reload, _, spec = T.fixture("windows")
    repo.commit("bin/p", "one\n")
    local p = reload()
    T.install(p)
    spec[1].block = "bin/p"
    p = reload()
    eq(T.status_of(p.name).block_approval, nil)
    check(T.decide(p, "review", nil, "update").preview.up_to_date)
    eq(grants(p), 1)
  end)
  T.finish()
  return
end

T.test("one approval covers the revision and the block, and only the command asks for another", function()
  local repo, _, reload, _, spec = T.fixture("command")
  repo.commit("bin/p", "one\n")
  repo.commit("bin/q", "one\n")
  spec[1].block = { program = "bin/p", args = { SECRET } }
  local p = reload()
  T.install(p)
  p = reload()
  eq(plan(p).command[2], SECRET)
  eq(grants(p), 2)
  check(not Fs.read_file(Approval.path(p)):find(SECRET, 1, true))
  eq(T.status_of(p.name).block_approval, nil)
  eq(due(p), "")

  -- The program's own configuration isn't part of the decision.
  spec[1].block = { program = "bin/p", args = { SECRET }, env = { A = "1" }, settings = { b = 2 } }
  p = reload()
  eq(plan(p).env.A, "1")

  for _, block in ipairs({
    { program = "bin/q", args = { SECRET } },
    { program = "bin/p", args = { SECRET, "more" } },
    { program = "bin/p", args = { SECRET:sub(1, 5), SECRET:sub(6) } },
    { program = "bin/p" },
  }) do
    spec[1].block = block
    p = reload()
    withheld(p, INSTALLED)
  end
  local status = T.status_of(p.name)
  eq(status.block_approval, INSTALLED)
  eq(status.needs_block_approval, true)
  eq(status.revision_hold, nil)
  eq(status.needs_approval, nil)
  eq(due(p), "Review installed")
  check(Script.format("status", clutch.status()):find("revision approved, block not approved: " .. INSTALLED, 1, true))

  -- Turning it off needs nothing. Turning it on again finds the approval it had.
  spec[1].block = false
  p = reload()
  eq(T.status_of(p.name).block_approval, nil)
  eq(select("#", plan(p)), 2)
  eq((select(2, plan(p))), nil)
  spec[1].block = { program = "bin/p", args = { SECRET } }
  p = reload()
  check(plan(p))

  spec[1].block = "bin/p"
  p = reload()
  local review = T.decide(p, "review", nil, "current")
  -- Another command between the review and the decision.
  spec[1].block = "bin/q"
  p = reload()
  check(T.denied(clutch.revision({ plugin = p.name, action = "approve", token = review.token })):find("block changed"))
  spec[1].block = "bin/p"
  p = reload()
  T.decide(p, "approve", review.token)
  check(plan(p))
  eq(grants(p), 3)
  T.decide(p, "revoke")
  eq(
    select(2, Approval.check_block(p, head(p))),
    "Revision approval required. Review this plugin on this host before continuing"
  )
end)

T.test("no operation puts another commit in place without the block's approval for it", function()
  local repo, _, reload, opts, spec = T.fixture("moves")
  local first = repo.commit("bin/p", "one\n")
  local p = reload()
  T.install(p)
  local second = repo.commit("bin/p", "two\n")
  spec[1].block = "bin/p"
  p = reload()
  T.grant(p, "update")
  eq(T.status_of(p.name).approved_proposal.commit, second)

  -- An approved update, and then another command. `rex.plugin` or not, the server can get it.
  spec[1].block = { program = "bin/p", args = { SECRET } }
  p = reload()
  eq(T.status_of(p.name).approved_proposal, nil, "the hint is about the approved command")
  Block._declare = false
  eq(T.denied(clutch.update()), UPDATE)
  Block._declare = function() end
  eq(T.denied(clutch.update({ force = true })), UPDATE)
  eq(head(p), first)
  local review = T.decide(p, "review", nil, "update")
  check(review.token and not review.preview.approved_for)
  check(not Util.inspect(review):find(SECRET, 1, true))
  T.decide(p, "approve", review.token)
  eq(T.status_of(p.name).approved_proposal.commit, second)
  check(T.decide(p, "review", nil, "update").preview.approved_for)
  eq(#clutch.update().updated, 1)
  eq(head(p), second)
  p = reload()
  check(plan(p))

  -- With nothing to change, only the block waits.
  spec[1].block = "bin/other"
  p = reload()
  withheld(p, INSTALLED)
  local same = clutch.update()
  eq(#same.failed, 0, Util.inspect(same))
  same = clutch.restore()
  eq(#same.failed, 0, Util.inspect(same))
  check(T.decide(p, "review", nil, "update").token, "a check for changes is a full review")

  -- Back to a commit that was approved before the block existed.
  local function pin(commit)
    assert(
      Fs.write_file(
        opts.lockfile,
        assert(Util.json_encode({ [p.name] = { url = p.url, commit = commit, branch = "main" } }))
      )
    )
  end
  pin(first)
  eq(T.denied(clutch.restore()), "Block approval required. Review the restore on this host, or set `block = false`")
  eq(head(p), second)
  spec[1].block = false
  p = reload()
  eq(#clutch.restore().restored, 1)
  eq(head(p), first)
end)

T.test("Install needs the block's approval as well", function()
  local repo, _, reload, _, spec = T.fixture("fresh")
  repo.commit("bin/p", "one\n")
  local p = reload()
  T.grant(p, "install") -- as before the block had an approval of its own
  check(T.status_of(p.name).approved_proposal)
  spec[1].block = "bin/p"
  p = reload()
  eq(T.status_of(p.name).approved_proposal, nil)
  eq(due(p), "Review install")
  eq(T.denied(clutch.install()), "Block approval required. Review the install on this host, or set `block = false`")
  check(not Fs.present(p.dir))
  T.install(p)
  p = reload()
  check(plan(p))
end)

T.test("Status asks about the commit that it checked the approval of", function()
  local repo, _, reload, _, spec = T.fixture("status")
  local first = repo.commit("bin/p", "one\n")
  local tip = repo.commit("bin/p", "two\n")
  spec[1].block = "bin/p"
  local p = reload()
  T.install(p)
  p = reload()
  local info = Git.info
  local function with(commit)
    Git.info = function(...)
      local found = info(...)
      found.commit = commit
      return found
    end
    local ok, status = pcall(T.status_of, p.name)
    Git.info = info
    assert(ok, status)
    return status
  end
  eq(with(tip).block_approval, nil)
  local unread = with(nil)
  eq(unread.block_approval, nil)
  check(unread.revision_grant)
  local moved = with(first)
  check(moved.revision_hold:find("The checkout moved", 1, true), moved.revision_hold)
  eq(moved.revision_grant, nil)
end)

T.test("a review binds the command it names, and the declaration asks about the one Rex gets", function()
  local repo, _, reload, _, spec = T.fixture("exact")
  repo.commit("bin/p", "one\n")
  repo.commit("bin/q", "one\n")
  spec[1].block = "bin/p"
  local p = reload()
  T.install(p)
  p = reload()
  local named = Block.named
  Block.named = function()
    return { program = "bin/p" }, { "bin/p" }
  end
  p.block = "bin/q"
  local ok, err = pcall(withheld, p, INSTALLED)
  Block.named = named
  assert(ok, err)

  -- The config's own Lua can run between what a review shows and what it saves.
  local build_id = Approval.build_id
  p.block = { program = "bin/p", args = { "new" } }
  Approval.build_id = function(...)
    p.block.program = "bin/q"
    return build_id(...)
  end
  local shown, review = pcall(T.decide, p, "review", nil, "current")
  Approval.build_id = build_id
  assert(shown, review)
  eq(review.preview.block.program, "bin/p")
  check(T.denied(clutch.revision({ plugin = p.name, action = "approve", token = review.token })):find("block changed"))
  p.block.program = "bin/p"
  T.decide(p, "approve", review.token)
  check(plan(p))
end)

T.test("a block that isn't valid needs no approval until it is repaired", function()
  local repo, _, reload, _, spec = T.fixture("repaired")
  repo.commit("bin/p", "one\n")
  spec[1].block = { program = "bin/p", args = "x" }
  local p = reload()
  local review = T.decide(p, "review", nil, "install")
  spec[1].block = "bin/p"
  p = reload()
  check(T.denied(clutch.revision({ plugin = p.name, action = "approve", token = review.token })):find("block changed"))
  spec[1].block = { program = "bin/p", args = "x" }
  p = reload()
  T.install(p)
  eq(grants(p), 1)
  p = reload()
  check(select(2, plan(p)).invalid)
  eq(T.status_of(p.name).block_approval, nil)
  spec[1].block = "bin/p"
  p = reload()
  withheld(p, INSTALLED)
end)

T.test("a plugin can need a review of its block and a build at once", function()
  local repo, _, reload, opts, spec = T.fixture("both", "true")
  repo.commit("bin/p", "one\n")
  local p = reload()
  T.install(p)
  spec[1].block = "bin/p"
  assert(os.remove(Util.join(opts.state_dir, "builds.json")))
  p = reload()
  local status = T.status_of(p.name)
  check(status.needs_build and status.needs_block_approval, Util.inspect(status))
  eq(due(p), "Review installed, Build approved revision")
  -- The block's approval leaves the revision's grant as it was, and with it the build.
  T.grant(p, "current")
  eq(due(p), "Build approved revision")
  eq(T.status_of(p.name).revision_grant, status.revision_grant)
  eq(#clutch.build({ plugins = p.name }).built, 1)
  p = reload()
  check(plan(p))
end)

T.test("a command that is too long to approve is refused until it is shorter", function()
  local repo, _, reload, _, spec = T.fixture("long")
  local first = repo.commit("bin/p", "one\n")
  -- What gets hashed: `block-v1`, the program, and each argument, each after its length and a colon.
  local function block(last)
    local full = ("x"):rep(4096)
    return { program = "bin/p", args = { full, full, full, ("y"):rep(last) } }
  end
  local rest = 16384 - #"8:block-v1" - #"5:bin/p" - 3 * #("4096:" .. ("x"):rep(4096)) - #"4059:"
  eq(rest, 4059)

  spec[1].block = block(rest)
  local p = reload()
  T.install(p)
  p = reload()
  check(plan(p))

  spec[1].block = block(rest + 1)
  p = reload()
  withheld(p, TOO_LONG)
  local status = T.status_of(p.name)
  check(status.block_approval:find(TOO_LONG, 1, true), status.block_approval)
  eq(status.needs_block_approval, nil)
  eq(due(p), "")
  for _, target in ipairs({ "current", "update" }) do
    local why = T.denied(clutch.revision({ plugin = p.name, action = "review", target = target }))
    check(why:find(TOO_LONG, 1, true), why)
  end
  repo.commit("bin/p", "two\n")
  check(T.denied(clutch.update()):find(TOO_LONG, 1, true) == nil, "the revision's own approval comes first")
  spec[1].block = false
  p = reload()
  T.grant(p, "update")
  spec[1].block = block(rest + 1)
  p = reload()
  check(T.denied(clutch.update()):find(TOO_LONG, 1, true))
  eq(head(p), first)

  spec[1].block = block(1)
  p = reload()
  T.grant(p, "update")
  eq(#clutch.update().updated, 1)
  p = reload()
  check(plan(p))
end)

T.finish()
