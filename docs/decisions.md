# Decisions

Design decisions behind clutch.rex that we may want to revisit. Each entry says what we wanted,
what we considered, what we chose, what it costs, and what would make us look again.

Add an entry when a change makes a decision someone might later question, and update the entry
(status and "Revisit if") when a decision is reversed or its trigger happens. Entries are never
deleted: a reversed decision is marked **Superseded by N**. If this file outgrows one page per
entry, split it into `docs/decisions/NNNN-title.md` without renumbering.

Status is one of **Active**, **Superseded by N**, or **Revisited (date)**.

## 1. Long operations run in a background script

**Status:** Active (2026-12-09) · 4524779, 4766dc2, 84c8352, 3e88cd3

**Goal:** Installs, updates, and builds of any size finish, whether started from the Command
Palette, at startup, or from a terminal.

**What we measured:** Rex stops a config load (startup, `rex config reload`, `rex config check`)
after 5 seconds and keeps the previous config. It stops an action after 30 seconds regardless of
`--timeout` and kills the commands the action started. A script run with `rex do` has no limit.
`rex.exec.start(..., {detach=true})` works at config load and in actions, and the command outlives
them.

**Options considered:**
- Run operations inside actions. Rejected: a large sync or a slow build passes 30 seconds and is
  killed halfway.
- Split work into chunks across several actions or timers. Rejected: complex, and one slow clone
  or build still exceeds the limit.
- A separate CLI binary (as amber does in Go). Rejected for now: another thing to install and
  update; `rex do` already gives an unlimited Lua runtime.
- **A Lua script run with `rex do bin/clutch.lua cmd=...`**, started detached by actions.

**Decision:** Long palette actions start `bin/clutch.lua` detached and return at once. The script
finds the user's specs by running their `init.lua` until `require("clutch").setup()` and stopping
there, so it sees exactly what Rex sees, including function fields. It writes a log and
`jobs/last.json`, and reloads the config when something changed.

**Trade-offs:**
- A finished background job doesn't announce itself; a script has no notification call. Users
  check **Plugins: Last Background Run**. (Since decision 27 a run started from the palette or a
  key shows in a floating pane; a run started at config load still doesn't announce itself.)
- The palette lost its post-sync summary screen. (Decision 27 brings it back, in the pane.)
- Running the user's config up to `setup()` assumes nothing before it has side effects that matter
  in a script. Config-only calls (`rex.bind`, `rex.set`, `rex.action`) were checked and are safe.
- `rex do` arguments must be `KEY=VALUE`, hence `cmd=sync` rather than `sync`.

**Revisit if:** Rex raises or removes the action limit, adds background tasks or a notification
call for scripts, or offers a supported way to read a config's specs without running it.

## 2. `install.missing` is off by default

**Status:** Active (2026-12-09) · a98d595, 4524779 (supersedes 0bba71f, which turned it on)

**Goal:** A new machine gets its plugins without the user running anything, without ever breaking
config load.

**Options considered:**
- On, installing during config load. Rejected: any clone over 5 seconds fails the whole config load.
- On, starting a background install. Workable (see 1), but it runs git against URLs on every
  startup that finds something missing, which users may not expect.
- **Off by default; opt-in starts a background install.**

**Decision:** Off. With `install.missing = true`, config load starts a detached install and
returns; the same set of missing plugins isn't retried within 10 minutes, so a broken plugin can't
cause a reload loop.

**Trade-offs:** A fresh machine needs one **Plugins: Sync** (or `cmd=sync`) unless the user opts in.

**Revisit if:** Background installs prove reliable in daily use and users expect lazy.nvim's
install-on-start behavior.

## 3. The config load can't find a server started with a custom `--listen`

**Status:** Revisited (2026-12-11) · 4524779, 4766dc2

**Goal:** A background job started at config load (startup install, first-start bootstrap) reloads
the server that started it.

**What we measured:** At config load, `rex.call("server.status")` returns nil (with the error
"the configuration file cannot call server.status here: there is no client in scope"; under
`rex config check` it returns nil and "script API invoker is not configured" and connects to no
server, whatever `REX_SERVER` or `--server` says; rechecked 2026-12-10), `rex.server()`,
`rex.servers()` and `rex.host()` don't report the server's own address, and there's no "server
ready" event. Detached commands inherit the server process's environment, with no `REX_SERVER`
unless whoever started the server set one. Inside an action, `server.status` works.

**Options considered:**
- Read `server.status` at config load. Not possible (above).
- Defer to the first `client_connected` event and read it there. One test didn't see the handler
  run; not pursued.
- Find the server's socket from its PID with `lsof`. Rejected: fragile and platform-specific.
- **Use the primary listener from `server.status` inside actions; fall back to `$REX_SERVER`, then
  the default socket, at config load.**

**Decision:** As in the last option.

**Trade-offs:** A startup install or the bootstrap's reload goes to the wrong server when a server
runs on a custom `--listen` without `REX_SERVER` pointing at it. Servers on the defaults aren't
affected. A palette-started job is always right when its session is on the server running the
action; when the session is on another server it has the same limitation as the config load (see
Revisited).

**Revisit if:** Rex lets config-load Lua learn its own address, sets `REX_SERVER` for commands it
starts, adds a server-ready event, or gives an action a way to call the server it runs on when
its session is on another one.

**Revisited (2026-12-11):** "Inside an action, `server.status` works" held only for a session on
the server running the action. An action's API calls go to the server that owns its session (Rex
docs, "Where Lua Runs"), and Rex for Mac and Rex for Windows run every action from their bundled
server, also when the focused session is on a remote host. A job started from the palette there
was given the remote server's primary listener, an address that only means something on that
machine: a Windows server reports `npipe:////./pipe/rex-<SID>`, which the Mac CLI refuses ("named
pipe endpoints are only available on Windows"); a Linux server's socket path doesn't exist here
("no Rex server is running at ..., and autostart is disabled"); two Macs with the same username
agree by coincidence.

*What we measured* (rex 1.0.2-snapshot.3133, a scratch server; calling `client.action` with
`server` and `servers` gives the action `ctx.server` and that server in `rex.servers()`, without a
second server; not reproduced in the Mac app):
- With `ctx.server` set, `rex.exec` still runs locally, but `rex.call("server.status")` waits for
  the client to relay it to the other server. A client that relays nothing (`rex api call`) leaves
  the action blocked until the caller's timeout.
- Nothing addresses the server running the action from there. `rex.server(label)` takes only the
  names `rex.servers()` lists, which never include it (`rex.server("")` and `rex.server("local")`
  raise "no server named"). `rex.client.<method>` does go to the server running the Lua
  (`rex.client.list{}` answers there), but no `client.*` method reports the server's listeners.
- Rex sets no `REX_SERVER` for commands started with `rex.exec`; they inherit the server's. The two
  servers on the dev Mac that Rex started itself (on
  `~/Library/Application Support/rex/server.sock`, which Rex for Mac's terminals use, and on
  `~/.local/run/rex/server.sock`) both have `REX_SERVER` set to their own `--listen` address in
  their environment (`ps eww`). A server started by hand with `rex server run --listen ...` has
  one only if its shell did.
- A config reload starts a new Lua state, so nothing an earlier action learned survives it.

*Options considered:*
- Remember the address the first time an action with a local session learns it, and use it for
  later actions with a remote session. Rejected: it lives in the Lua state, which every config
  reload replaces (and background runs reload the config), so the same action would reach the
  right server only some of the time.
- Ask `server.status` only when the caller passes the context of an action whose session is on
  this server, and use the fallback for every other caller (built first, then dropped). Rejected:
  a caller that passes no context silently gets the fallback, which on a custom `--listen` is the
  wrong server even for a session on this one. Quietly managing the wrong server is worse than a
  call that blocks.
- **Keep asking by default. Skip `server.status`, and use the config-load fallback, only when the
  caller passes a context with `ctx.server` set (or says it is the config load).**

*Decision:* `Job.start` takes the action's `ctx` (`opts.ctx`) next to `at_load`. It asks
`server.status` unless `at_load` is set or `ctx.server` is; then the run gets `$REX_SERVER`, else
the CLI's default server. Every action and picker that starts a run passes its context, and
`tests/job_server_spec.lua` checks each of them: a caller in an action that passes none still
blocks, or picks up the other machine's address, when its session is on another server.

Revisited 2026-12-14 in decision 37. Choosing the session host starts the job
inside that host's own action, where `server.status` identifies its local listener.
Choosing the desktop keeps the fallback above for background jobs. Decision 38
describes how the viewer independently verifies the default desktop server.

*Remaining limitation:* a desktop job started while the session is on another server reaches the wrong
server, or none (it then shows as failed in Last Background Run), when the server running the
action was started on a custom `--listen` without `REX_SERVER` pointing at it. The servers Rex
starts itself aren't affected (above).

## 4. Installs are staged, and one operation runs at a time

**Status:** Revisited (2026-12-10), see 14 · c97d79c

**Goal:** A plugin directory is either absent or a fully checked-out, verified plugin, and two
operations never change the plugin root at once.

**Options considered:**
- Clone into the final directory and check out there (the original behavior). Rejected: a failed
  signature check or checkout left a loadable directory behind.
- A `.cloning` marker next to the final directory. Rejected: readers have to know to check it.
- **Clone into `<root>/.staging-<name>-<time>-<rand>`, check out and verify there, then move into
  place; guard operations with a `<root>/.lock` directory created by plain `mkdir`.**

**Decision:** As in the last option. Leftover staging directories are swept at the start of an
install or update. The lock is re-entrant within one Lua state, and a lock older than
max(600, 3 × `git.timeout`) seconds is taken over.

**Trade-offs:** A second operation gets "another clutch.rex operation is running" instead of
waiting. A stale-lock takeover could in theory overlap a very slow live operation.

**Revisit if:** Operations routinely run longer than the stale-lock threshold, or users want
queued operations instead of refusals.

**Revisited (2026-12-10):** a lock whose owner died before writing `started` never expired, and
two processes taking over the same stale lock could delete each other's fresh one. Takeover and
release are now ownership-aware; see 14 and 22. A live owner writes a heartbeat, so an operation
that runs longer than the stale threshold is no longer taken over (22). Since 25 the lock is an
OS file lock held for the operation's lifetime: it never goes stale and is never taken over, so
the stale-lock trade-off above no longer applies.

## 5. The lockfile records each plugin's URL

**Status:** Revisited (2026-12-10) · c97d79c, ea57c1e

**Goal:** A locked commit is never checked out from a different repository than the one it was
locked from.

**Options considered:** Commit only (the original format; a spec pointed at a fork would try the
old commit there). **Commit plus URL.**

**Decision:** Entries record `url`. Install ignores a locked commit whose URL differs from the
spec, and verify reports the mismatch.

Revisited 2026-12-10: rewriting the lockfile keeps the entry of a configured remote plugin until
it reads a replacement commit from the plugin's checkout: when the plugin isn't installed (its
clone failed, or its directory was removed) or its directory isn't a readable repository (an
empty directory counts as installed), so a retry still installs the locked commit instead of
whatever the remote has now. Only plugins removed from the spec (and not
disabled or ignored) lose their entries.

Revisited again 2026-12-10: Restore from Lockfile installs a missing plugin at its locked commit
regardless of `security.lockfile_install` and of a URL mismatch (it already ignored the URL for
installed plugins: a commit SHA names the same content in any fork). It used to run a plain
install, which with `lockfile_install = false` or a mismatched URL checked out the remote tip and
reported success. A locked commit the clone doesn't have now fails that plugin, naming both URLs.

Revisited a third time 2026-12-10 (external review): an entry with a branch but no commit made
restore install the remote tip and report success, and an entry that wasn't an object raised
after the clone and left the staging directory behind. Installed plugins with such an entry were
skipped, and clutch.rex's own restore accepted a short SHA. Every entry install or restore finds
is now checked first (`Lock.check_entry`: an object, a full commit SHA, string `branch` and
`url` when present); one that fails fails its plugin before anything is cloned or checked out,
for installed plugins and clutch.rex too. Only a missing entry is skipped. `Lock.load` turns an
entry that isn't an object into one with no commit, so status, verify, health, and
`strict_lockfile` read it without raising, and health reports it.

Revisited a fourth time 2026-12-10 (external review): both JSON decoders (Rex's and ours) read a
member whose value is `null` as an absent key, so `"name": null` lost the entry (restore then
installed the remote tip with no failure) and `"branch": null` passed the check. And `Lock.update`
rewrote an entry it kept but couldn't use in its normal shape, so a boolean `branch` became
`"main"` and the next run accepted the pin. Now `Lock.load` decodes with our own decoder and a
stand-in value for `null` (`Util.json_decode(s, { null = ... })`); an entry that is `null`
counts as not an object, and a `null` member is remembered so `check_entry` rejects it. An
entry `check_entry` rejects that `Lock.update` keeps is written back as it was read, never
normalized. The lockfile is read by our Lua decoder rather than Rex's at config load too (only
with `strict_lockfile`); it is small, so that costs little.

Revisited a fifth time 2026-12-10 (external review): our decoder turned every `\u` escape above
ASCII into `?`, so a URL with `café` no longer matched the spec and install ignored the
locked commit. And "written back as it was read" re-encoded the decoded value, which turned `[]`
into `{}` and, under LuaJIT, changed integers beyond 2^53. Now the decoder writes `\u` escapes as
UTF-8, joins surrogate pairs into one character, and decodes a lone surrogate as U+FFFD (as Go's
`encoding/json`, and so Rex's decoder, does) rather than failing the whole lockfile. It also hands
back each top-level member's text exactly as written (`Util.json_decode(s, { members = t })`,
sliced from the source by the decoder's positions), and a rejected entry is written back as that
text, whitespace included. The decoder was also rewritten to scan with `string.find` rather than
a character at a time: 1,000 pins decode in about 4.3 ms inside Rex, against 12.9 ms before.

The same review found that a rejected entry was kept only while its plugin wasn't installed: for an
installed plugin (or clutch.rex), `Lock.update` read the checkout's commit and replaced the entry,
so an unrelated Clean turned `null` into a valid pin of the current HEAD. Now an entry that is
still the one read from the file and that `check_entry` rejects is never replaced from a checkout,
for installed plugins and clutch.rex alike, except by an explicit repair:
- editing or removing the entry by hand (the next read takes the new text);
- removing the plugin from the spec (its entry goes, as before);
- an Update that names the plugin and brings it to its latest commit (or finds it there) without
  failing: `clutch.update({ plugins = { name } })`, `cmd=update plugin=NAME`, **Update NAME** in
  the plugin's picker, and for clutch.rex `cmd=self-update` (**Update clutch.rex**), which names
  `clutch.rex`. A Sync that names the plugin (`clutch.sync({ plugins = { name } })`,
  `cmd=sync plugin=NAME`) counts the same, since its update step is that named update. Naming the
  plugin is the user asking for that pin to be rewritten.

An Update of everything, and a Sync of everything, don't repair: they leave a plugin whose entry
is rejected alone (nothing fetched or checked out) and report it as
failed, saying the entry is invalid and how to fix it (update it by name, or edit or remove the
entry). Other plugins in the run update normally. A routine operation must not hide a broken or
tampered pin by overwriting it, and moving the checkout while keeping the bad pin would leave the
two disagreeing. Clean, Install, Build, Restore, and an update limited to other plugins write the
entry back unchanged; Install and Restore fail on it, as before.

Review 6 found two holes in that. With `pin = true`, Update and Sync of everything skipped the
plugin as pinned before looking at its entry, and reported success; and Sync, having reported the
plugin as failed, still ran its pending build in the checkout. Now, for each early skip in an
Update (and Sync's update step), in order:
- local, `dev`, and virtual plugins are skipped as before: they have no entry to keep
  (`Lock.update` drops theirs). Disabled plugins aren't in the run at all; their entry is kept as
  written and not reported.
- a plugin that isn't installed, or whose directory isn't a repository, is skipped as before: that
  is Install's business, and Install fails a rejected entry.
- a rejected entry is reported next, before the pinned skip. A pinned plugin is reported even when
  the update names it: a pinned plugin is never updated, so naming it can't repair the entry, and
  the message says to edit or remove the entry, or unpin the plugin and update it by name.
- clutch.rex's own entry: a checkout outside the plugin root (or one git can't read) is skipped
  first, since it isn't managed here and `Lock.update` doesn't write its entry from it. Otherwise
  the rejected entry is reported before the pinned skip (as for plugins) and before the
  local-changes skip; a self-update that names a clutch.rex with local changes still skips it for
  those, since they must go before it can update and repair the entry.
The failure carries `rejected_pin = true`, and Sync's build step skips those plugins (listed as
skipped, not failed again), as it already did for missing submodules. Sync's other steps don't
write into the checkout: Install skips installed plugins, Clean removes only unmanaged
directories, and shell snapshots and loaders are written under the state and config directories.

Review 9: `Lock.update` also returns the names whose entry its write changed. Under
`strict_lockfile` a config load refuses a plugin whose HEAD doesn't match its pin, so a pin
rewritten while HEAD stayed put (an Update repairing a stale but valid entry) changes what the
next load admits; the operation notes it (`pinned`) and the run reloads (decision 19,
invariant 4). Without `strict_lockfile` no load reads the lockfile, and a pin change alone
doesn't reload.

**Trade-offs:** Restore compares commits only, so it accepts the locked commit from a fork the
lockfile didn't name. A malformed entry blocks installing its plugin with `lockfile_install` on
until it is fixed or removed, rather than falling back to the remote tip. An installed plugin with
a malformed entry has no usable pin (Restore fails it, `strict_lockfile` refuses it) and is left
out of every Update and Sync of everything, which fail until it is fixed by hand or updated or
synced by name.

**Revisit if:** Users move plugins between forks often enough that restore should handle it.

## 6. Unknown spec fields warn; wrong types are errors

**Status:** Active (2026-12-09) · 9b2be0b

**Goal:** Catch typos like `otps` without breaking configs written for newer clutch.rex versions.

**Options considered:** Ignore unknown fields (silent typos). Error on them (breaks forward
compatibility). **Warn with a did-you-mean suggestion; error only on a known field of the wrong
type.**

**Decision:** As in the last option. Suggestions use an edit distance that counts adjacent swaps
(optimal string alignment).

**Trade-offs:** Warnings can be missed in a busy log.

**Revisit if:** Users report typos slipping through, or the field set stabilizes enough to make
unknown fields errors.

## 7. `rex/lua/` wins over `lua/` and the repo root, never mixed

**Status:** Active (2026-12-09) · d8871d3

**Goal:** Support plugins that keep their Rex code in `rex/lua/` (as amber does) alongside
`lua/` for something else.

**Options considered:** Search all three roots (a module could resolve from different trees).
**Use `rex/lua/` if it exists, otherwise `lua/` and the repo root.**

**Decision:** As in the last option, for module loading, main-module inference, and imports.

**Trade-offs:** A plugin with a `rex/lua/` directory can't also load modules from `lua/`.

**Revisit if:** A plugin needs both trees.

## 8. clutch.rex updates itself as a built-in entry

**Status:** Active (2026-12-09) · afe4eab, fbb978c, d726378

**Goal:** Keep clutch.rex current, pinned, and reproducible the same way as plugins.

**Options considered:**
- A separate self-update command only (as amber does). Rejected as the only path: clutch.rex
  wouldn't be in the lockfile, so `restore` couldn't roll it back.
- **A built-in entry, as lazy.nvim does, plus `cmd=self-update` and a palette action.**

**Decision:** clutch.rex is an entry named `clutch.rex` (`Config.me_plugin`), outside
`Config.plugins`. Update, check, restore, verify, status, health, log, and the lockfile include
it, last. A spec whose repo is named `clutch.rex` may set only `url`, `branch`, `tag`, `commit`,
`version`, `pin`, and `verify_signature`. It's only changed when it's a git checkout directly in
the plugin root with no local changes; `force=true` doesn't override that. `defaults.version`
doesn't apply to it.

**Trade-offs:**
- Every module under `lua/clutch/` must be listed in `Me.MODULES` so it's loaded before an update
  (see 13).
- An existing user's verify reports clutch.rex missing from the lockfile until the next install,
  update, or clean rewrites it.
- If a new version fails to load, Rex keeps the old config until restart; recovery is a manual
  `git checkout` (documented in the README).
- The palette action and post-update reload weren't tested in a live Rex server.

**Revisit if:** clutch.rex starts publishing release tags (then default to the latest tag), or the
update flow moves to a separate binary.

## 9. Self-updates are staged and swapped in

**Status:** Active (2026-12-09) · 2fda296, e0b19f6, 4331b42

**Goal:** An interrupted or rejected self-update never leaves a half-updated clutch.rex, and a
config reload during an update sees the old version or the new one, never a mix.

**Options considered:**
- Check out in place. Rejected: an interrupted checkout leaves mixed files.
- **Clone the live checkout locally into `.staging-clutch.rex-*`, fetch and verify there, then swap
  directories.**

**Decision:** The staging clone copies the live `.git/config` (remotes, tracking, partial-clone
settings), checks out the target, and verifies it. The swap renames the live directory to
`.old-clutch.rex-*`, renames staging into place, then removes the old one; if the second rename
fails, the old one is renamed back. Recovery at the start of each install or update renames the
newest `.old-clutch.rex-*` back if clutch.rex is missing.

**Revisited 2026-12-19 for Git ref storage.** The copied config describes
how the live checkout stores refs. A different default for new clones can
leave the staging clone unable to read its own refs. For Update and Restore
on Git 2.44 and newer, read the live format with `git rev-parse --show-ref-format`
and pass it to `git clone --ref-format`. Older Git supports only `files`
and needs neither option. Stop before cloning if the Git version is unknown
or the format check fails, returns incomplete output or reports anything
other than `files` or `reftable`.

**Trade-offs:**
- Untracked files block a self-update, since the swap would lose them.
- Local branches, stashes, reflogs, ignored files, and files written directly under `.git` don't
  survive the swap.
- For an instant between the renames clutch.rex is missing; a config load then would start the
  first-start bootstrap clone (recovery keeps the fresh clone).
- Recovery runs only when an install or update starts, not at config load.
- Every update makes a local clone and fetch even when nothing changed.

**Revisit if:** Rex's Lua gains an atomic directory exchange (like `renameat2(RENAME_EXCHANGE)`),
or the up-to-date cost becomes noticeable (check with `ls-remote` before staging).

## 10. Installs never overwrite an existing directory

**Status:** Active (2026-12-09) · 7c1d339

**Goal:** Moving a staged install into place never replaces or deletes anything already there.

**What we found:** Plain `rename(2)` silently replaces an empty directory and replaces files.
Rex's GopherLua implements `os.rename` with Go's `os.Rename`, which refuses to replace any
existing directory, even an empty one. Neither offers an atomic no-replace rename, and Lua can't
reach `renameat2(RENAME_NOREPLACE)` or `renamex_np(RENAME_EXCL)`.

**Options considered:**
- Check that the destination is absent, then rename. Rejected: racy, and still replaces files.
- Claim the name with `mkdir`, then rename over the empty claim. Works under plain Lua; fails
  every time inside Rex.
- **Claim with `mkdir`; rename; if that fails and the claim is still empty, remove it and rename
  once more.**

**Decision:** `Fs.rename_noreplace`, used by `promote`. Anything at the destination makes the
install fail with "`<dir>` already exists; not replacing it" and removes only the staging copy.

**Trade-offs:**
- Inside Rex, between removing the empty claim and the final rename, a file or symlink created at
  that exact path could still be replaced. Hitting it needs another program writing into the
  plugin root during an install while clutch.rex holds its lock.
- A directory left next to an old-style `.cloning` marker now blocks that plugin's install until
  the user removes it; it used to be deleted and replaced.

**Revisit if:** Rex's Lua exposes a no-replace rename. Consider removing `.cloning` leftovers
automatically if users hit the second trade-off.

## 11. Build tracking is per machine, and unbuilt plugins are held back

**Status:** Revisited (2026-12-10) · c4548b5, 735f232, 000772a, a8baeb3, d2ddd76

**Goal:** Know which commit each plugin's build last ran for, and never load a plugin whose build
hasn't succeeded for its current commit.

**Options considered:**
- Record builds in `clutch-lock.json`. Rejected: the lockfile is shared across machines through
  dotfiles, but build output is per machine.
- Build at config load. Rejected: the 5-second limit (see 1).
- **A machine-local `builds.json` under the state directory; hold back unbuilt plugins at load.**

**Decision:** Each record holds the commit built, a fingerprint of the `build` spec, success, time,
a count of the plugin's recorded builds, and any error. A plugin needs a build when it declares
`build` and the record is missing, failed, or for a different commit or fingerprint. At load, the
current commit is read from `.git` files without starting git. Plugins loaded from `dir`/`dev`,
symlinks, and clutch.rex itself are never held back. Existing installs with no record are adopted
as built at their current commit. `cmd=build` builds only what needs it (`force=true` for
everything); sync builds what needs it.

Revisited 2026-12-17 for Git reftable. Management operations resolve the current commit
with a bounded, offline Git read when the file reader cannot resolve it. Adoption, explicit
builds and submodule recovery retain that commit in their records. Config loading keeps
its process-free reader, so commit-only drift in reftable is detected by management operations.
Existing installations without a build record keep the same adoption policy.

Revisited 2026-12-18 for block plugins (see 46). Each record now also counts the builds recorded
for the plugin (`seq`), failed ones included. A pending record keeps the previous count, and the
build's own record raises it by one. An adopted record has none. A file with an entry that isn't
a table (a number, a string or a boolean) is invalid, like one that doesn't decode: the error is
reported, plugins that need a record are held back, and the file is never written over. Before,
such an entry stopped the config load. An entry that is `null` reads as no record, as it did
before, and an empty list still means no records.

Revisited 2026-12-10: adoption must never pick up a checkout clutch.rex itself just made. Install
now writes a `pending` record (needs a build: "the build has not run yet") before moving a new
checkout into place, so a run that dies between the move and the build leaves the plugin held
back. Update and restore change checkouts that already have a record for the old commit, so a
missed build there already holds the plugin back. An update whose build fails is still reported
as an update (and as a failure), so the run reloads and the hold-back takes effect.

Revisited again 2026-12-10: the pending record has to be on disk before the work it guards. When
it can't be saved (say, an unwritable state directory), install now fails the plugin and leaves
the checkout in staging instead of moving it into place as an untracked "legacy" install. Every
build, not only an install's, now writes a pending record first and doesn't run when that fails,
so a rebuild at the same commit that is interrupted can't leave half-written output marked built.

Revisited a third time 2026-12-10 (external review): a build that succeeded but whose result
couldn't be saved was reported as built, while the next config load read the pending record
still on disk and held the plugin back. `Builds.record` now returns whether it saved, and
`run_build` reports a failed save as a failed build ("The build succeeded, but could not save
the build record ..."), so the run's result matches what the next load will do.

Revisited a fourth time 2026-12-10 (external review): `Builds.record` changed the record in
memory before saving, so after a failed save any later save in the same run (another plugin's
build, `forget`, `adopt`) wrote the unsaved success after all. A failed save now puts the
previous record (the pending one) back in memory. A pending record written by
`finish_submodules` before it removes the submodule mark is covered by the same rule (see 21).

**Trade-offs:**
- A plugin that depends on a held-back plugin still loads without it (as with `cond = false`).
- A `build` function fingerprints as `"function"`, so editing its body doesn't trigger a rebuild.
- Adoption trusts pre-tracking checkouts, including ones whose last build failed.
- With `install.missing`, a failed build gets one background retry on the following reload.

**Revisit if:** Users hit broken dependents (then hold back dependents too), or want function
builds fingerprinted (e.g. by `string.dump` where available).

## 12. Config-load test files stay well under 5 seconds inside Rex

**Status:** Revisited (2026-12-10) · 7ad648f, 2729335, 7445640

**Goal:** Test under Rex's own GopherLua in CI, not only LuaJIT and Lua 5.4.

**Options considered:**
- `rex do` for tests (no time limit). Rejected at first: needs a running server in CI.
- **`rex config check` per test file, which is a config load and so has the 5-second limit.**

**Decision:** Each file must finish well under 5 seconds under `rex config check`; split slow
files. `git_spec.lua` timed out on GitHub's macOS runner at about 3.8 seconds locally and was
split into `git_spec.lua` and `git_ops_spec.lua`.

**Trade-offs:** More, smaller test files with duplicated setup; CI machines are slower than local
ones, so local timings need headroom (aim for under 3 seconds).

Revisited 2026-12-10: by then the budget was 2 seconds per file and 19 more files had been split
off only to fit it (2729335), some repeating their partner's install and update. Its trigger
happened: `tests/run.sh` now starts a scratch Rex server and runs every file not marked
`-- clutch-test: config-load` as a `rex do` script, with no time limit (7445640). Only the
config-load files (at the time, `strict_load`, `strict_read`, `strict_read_lazy`, `build_load`, `clutch_spec`,
`script_spec`) keep the 2-second budget and stay split for it. The rest were merged back into one
file per topic, with repeated setup run once, and should stay under about 15 seconds each so a
failed file is quick to rerun.

Revisited again 2026-12-10: the suite had grown to 56 files, and one runtime took 3.5 to 7.5 minutes on
a dev Mac and up to 11 minutes on GitHub's macOS runner, where one job running all three
runtimes hit its 15-minute timeout. CI now runs each runtime in a job of its own, and
`tests/run.sh` runs several files at a time (the number of CPUs, at most 8; `-j N` or
`CLUTCH_TEST_JOBS` sets it), which brought a runtime to 40 to 70 seconds on the same Mac. The
config-load files still run one at a time, before the others start, because Rex times them; a
file's own time (the 15 seconds above) is measured with `-j 1`. This depends on test files not
sharing state: each builds its fixtures in its own temp directory, and the scratch Rex server
only hosts the `rex do` scripts. Running the suites of two runtimes at once still loads the
machine while config-load files run (about 3.3 seconds for the slowest with three at once here).

**Revisit if:** Rex adds a way to run a Lua file without the config-load limit and without a
server, or a config-load file can't be split to fit the budget.

## 13. Modules to preload before a self-update are listed by hand

**Status:** Active (2026-12-09) · afe4eab

**Goal:** A running operation never mixes old and new clutch.rex code after a self-update swaps
the checkout.

**Options considered:** Scan `lua/clutch/` at runtime (needs a directory listing through a
subprocess under Rex). **A hand-kept list, `Me.MODULES`, enforced by a test.**

**Decision:** As in the last option. `tests/self_update_spec.lua` fails if a module under
`lua/clutch/` is missing from the list.

**Trade-offs:** Adding a module means updating the list; the test catches it.

**Revisit if:** The list becomes a frequent source of friction.

## 14. The operation lock knows its owner

**Status:** Superseded by 25 (via 22)

**Goal:** A lock left by a process that died always expires, and no process ever deletes a lock
that another live process holds.

**What we had:** `<root>/.lock` held a `started` time. A process that died between `mkdir` and
writing it left a lock with no age, which never expired. Two processes that both saw a stale lock
both ran `rm -rf`; if the first had already taken the lock again, the second deleted the
first's fresh lock. Release removed whatever lock was there.

**Constraints:** Lua has no `flock`, no `stat`, and no atomic exchange. Rex's `os.rename` (Go's
`os.Rename`) refuses to replace an existing directory (see 10); plain `rename(2)` replaces an empty
one.

**Options considered:**
- A `flock`-held file through a helper process. Rejected: the helper would have to outlive each
  `rex.exec` call, and `rex config check`/actions kill what they start.
- A single second-level "takeover" lock (`mkdir .lock/takeover`). Rejected: it needs its own
  staleness rule, and a contender dying mid-takeover blocks the lock for good. (22 uses a claim per
  lock generation and per level instead, which avoids both.)
- **A random token in `started`, and takeover by renaming the stale lock aside.**

**Decision:** Each lock carries a random token in `started` (`<time> <token>`). A lock is stale
when `started` is older than max(600, 3 × `git.timeout`) seconds, or when `started` is missing and
the directory is older than `Oplock.GRACE` (120) seconds by `find -mmin`. Release deletes `.lock`
only if its token is ours.

The first version took a stale lock over by renaming `.lock` to a unique `.lock-stale-<token>`,
compared the moved lock with what it judged stale, and renamed it back if they differed. An
external review (2026-12-10) reproduced two failures of that: a stale contender could rename
another contender's fresh replacement aside, and a third process then acquired the vacant path
while the replacement's owner's lock was stranded aside; and release could delete a replacement
created between its token check and its `rm -rf`. Both come from acting on the path `.lock`
after checking what was there, with nothing tying the action to the lock that was checked. 22
replaced the takeover and release protocol, and 25 the whole directory lock.

The rejected `flock` option above assumed the helper had to outlive each `rex.exec` call. It
doesn't: `rex.exec.start` with `stdin = true` keeps a helper running for as long as the action or
script that started it, which is exactly the operation's lifetime (25).

**Trade-offs:** Locks written by older versions (no token) are never released by a new version
that didn't write them, and an older version's release still removes any lock.

**Revisit if:** Rex's Lua gains `flock`, `stat`, or an atomic no-replace rename, or users report
stuck locks.

## 15. Shell loaders source snapshots of approved hooks

**Status:** Revisited (2026-12-10)

**Goal:** An approved shell hook runs with exactly the bytes the user approved.

**What we had:** Approval stored the hook's SHA-256, but the generated `init.{zsh,bash,fish}`
sourced the hook's path in the plugin checkout after a readability check. The hash was compared
only when the loaders were regenerated, so a hook edited after that ran under the earlier
approval until the next sync.

**Options considered:**
- Verify the hash in the loader before sourcing, in all three shells. Rejected: every shell start
  would run `shasum`/`sha256sum` per hook, and the check and the `source` read the file twice, so
  it races anyway.
- **Copy the approved bytes into a clutch-owned file named by their SHA-256 and source that.**

**Decision:** `Shell.sync_loaders` reads each approved hook once, writes it to a temp file under
`<root>/shell/hooks/`, hashes the copy, and keeps it as `<sha256>.<shell>` only if that matches the
approval; otherwise the hook is reported changed and left out. Loaders source only those copies.
Snapshots no loader uses are deleted. `shell` is a reserved plugin name, so no plugin path can
reach that directory. Hook paths with control characters are refused, and loader comment labels
are percent-encoded so nothing from plugin metadata can start a new line in a loader.

Revisited 2026-12-10 (external review): approve and revoke ran outside the operation lock, so an
update and an approve or revoke could regenerate the loaders at once. One writer could prune the
snapshot the other had just published, or publish loaders from an approval read before a revoke
that had already returned. Loader write errors were ignored, and snapshots were pruned anyway.
Now every writer holds the operation lock (22): `Shell.sync_loaders`, `approve`, and `revoke`
take it (re-entrantly, so install, update, clean, and restore, which already hold it, call
them as before), and each does its trust change and its loader regeneration under one hold.
Snapshots are pruned only after all three loaders were written; a failed write is reported
(`approve`/`revoke` return an error, operations show "loaders not updated") and the earlier
snapshots stay. A snapshot's temp copy is written inside a directory reserved with `mkdir`, so a
writer never writes into a temp path it didn't create; leftovers are removed by the next prune.

Revisited again 2026-12-10 (third review): a snapshot that couldn't be reserved, written, or
renamed into place was treated like a hook whose bytes had drifted, so approve returned success
while the regenerated loaders left the approved hook out. Now only a digest mismatch counts as a
changed hook. A read, reserve, write, or rename error makes the regeneration stop before writing
any loader or pruning any snapshot, so the previous loaders and the snapshots they source stay
published; the error is returned the same way as a failed loader write (`approve`/`revoke` fail,
operations show "loaders not updated", `sync` returns it in `error`).

Revisited again 2026-12-10 (fourth review): a snapshot or an approved hook that couldn't be
hashed (`Shell.sha256` returned nil) still counted as drift: the hook was reported changed and
the regenerated loaders left it out, so a transient hashing failure silently unpublished
approved hooks. Now only two digests that were both computed and differ establish drift. A
failed hash of the snapshot copy is a snapshot error (loaders and snapshots left as they were,
error returned); a failed hash of an approved hook gives it state `error` in `status()` (listed in
`errors`, not `changed`, and reported by health), and regeneration treats it the same way.

The fourth review also found that operations only displayed a failed regeneration: the run's
result stayed successful, so `bin/clutch.lua` could exit 0 and Last Background Run show success
with loaders that hadn't changed (clean dropped the error entirely). Install, update, restore, and
clean now fail when their loaders weren't written ("shell loaders not updated"), and install,
update, and clean also when the lockfile wasn't (`lock_error`, "lockfile not updated"). The
checkout change itself is still reported, so the config is still reloaded.

**Trade-offs:**
- Inside a hook, `$0`, `${BASH_SOURCE[0]}`, and `status filename` name the copy, so a hook can't
  find sibling files next to itself (documented for plugin authors).
- For zsh, bash and fish, `shell = true` opts into whatever the plugin ships. Those hooks
  are sourced directly from the plugin directory. PowerShell refreshes a checked copy on sync (decision 34).
- Anyone who can write to `<root>/shell/` can still change what runs, as they could edit the
  loaders before.
- Approve and revoke fail while any operation (a background sync, say) runs, instead of waiting.
  A revoke must not return before the loaders stop sourcing the hook, and only the lock holder
  can guarantee that.

**Revisit if:** Plugin authors need hooks that locate their own files (then export the plugin
directory to the hook), or users want `shell = true` hooks pinned too.

## 16. Plugin metadata keeps its provenance at every depth

**Status:** Active (2026-12-10)

**Goal:** Everything that comes from a plugin's `clutch.lua` is treated as plugin metadata,
including the dependencies it declares and their dependencies.

**What we had:** The top-level metadata spec was added with `is_pkg`, but its `dependencies` were
normalized as if the user had written them. A nested `"evil/clutch.rex"` reached clutch.rex's own
entry and could point self-updates at another repository, and nested specs were merged after the
user's, so they overrode the user's `opts` and `main` for the same plugin.

**Decision:** `Spec:normalize` takes the provenance and passes it to every fragment and nested
dependency. Metadata fragments at any depth go before the user's, are never `clutch.rex`'s own
entry (ignored with a warning), skip field checks (the sandbox already filtered them), and never
`import`. The top-level metadata fragment stays optional (it only adds to a plugin the user
declared); a dependency the metadata declares is not optional, so it is still installed as
`docs/writing-plugins.md` promises.

A metadata fragment that matches a plugin the user declared (by name, URL, or directory) merges
into that plugin but never changes its identity: a different `name` is ignored with a warning, and
the fragment's URL or path is dropped. Otherwise a fragment matching by URL could rename the
plugin before fragment precedence applied, leaving its existing checkout eligible for Clean, or
point a plugin the user declared by name alone at another repository. Fragments for plugins only
metadata declares keep the old merge rules.

**Trade-offs:** A plugin's `clutch.lua` can still add new plugins to the install set through
`dependencies`, including local directories (`"~/x"`, `"/abs/x"`), which then load as `dir`
plugins. That was already the case; restricting it is a separate decision.

**Opt-in experiment (2026-12-15, #46).** Keep the default above. With
`security.explicit_dependencies = true`, the user's enabled declarations
determine the complete set before metadata is read. This gives the user a
single place to review sources, including local paths and forks. A separate
approval store would need its own identity, expiration and recovery rules.

A single metadata record supplies defaults only to its own checkout. Ignore
list entries aimed at other plugins. A helper's name selects the user's
declared source. A unique source can identify an alias. Conflicts, ambiguous
matches and missing declarations hold the requester and its dependents, even
in cycles. Attach nested requests to the supplier in child-first order.
Ignore and report defaults for other plugins. Keep the first resolution of
user callbacks, lazy loading and eligibility. Builds the user configured and
plugin code outside Clutch's loading paths retain their existing privileges.

Use decision 24's cleanup and pin protection while discovery is incomplete.
Sync normally cleans before Update, so the new revision's dependencies are
unknown at that point. In this mode always leave removal for a separate
Clean after reloading. The option controls this rule even when discovery
is disabled or the filename list is empty. This costs an extra step and
can keep unrelated files longer.

**Migration.** A shared dependency needs one declaration. In trials a
helper's own metadata revealed a second request after the user declared
the first helper. Each newly available checkout can require another pass.
Show all known requests under their supplier. Show simple repository names
and the kind of other sources so diagnostics need no raw URLs or local
paths. Report explicit choices as information once the user supplies the
fields. Keep warnings for unresolved requests and ignored defaults that
may still require user action.

**Revisit before changing the default.** The sample configurations needed
no extra declarations because their installed plugins requested no helpers.
Try independent installations that depend on metadata for setup and loading
order. Check how often a pending request prevents useful cleanup.

**Optional data-only metadata (2026-12-15, #48).** Evaluating even an
empty-environment Lua chunk permits unbounded computation. A JSON document
can supply the same defaults without running a program. Keep Lua as the
default. Let users try JSON first during migration or disable Lua metadata
entirely. A present but rejected first choice stops selection.

In either JSON mode, try `clutch.json` first. Only `prefer_json` can fall
back to the Lua names in `pkg.files`. If no file was selected, check for
the standard Lua names even when the list is empty. A file excluded from
execution may be the only declaration of a helper. In a migration trial
that skipped this check, Sync removed the helper's checkout, local edit and
pin. With explicit dependencies, a separate Clean after reload did the
same. Treat a detected but excluded file as incomplete discovery until
the next successful parse. This can delay unrelated cleanup. It cannot
identify previously configured custom names the user has since removed.
Keep the default Lua mode and `pkg.enabled = false` behavior unchanged.

Use the existing pure Lua decoder with strict syntax and limits enabled only
for manifests. This preserves the lockfile reader's handling of nulls and raw
members. A manifest always describes its own checkout. Binding its root to
the user's name keeps defaults and hook paths with that checkout if the
user renames it. Only dependencies can select other plugins. Apply the
existing field, path and dependency rules. Check the size of a selected
strict JSON blob with one extra Git query before asking for the contents.

The 16 KiB file cap leaves room for far more than the small bundled example.
The 128 KiB aggregate cap limits decoding and the plain Lua hashing that
older Rex servers require (decision 32). In one local Rex config check on
macOS, hashing eight copies of the bundled example padded to 16 KiB each
took 0.49 s of the 0.53 s spent in `setup`. This measurement excludes Git
checks and says little about more complex JSON.

Each file can contain up to 16 nested containers, 1,024 values and 128
dependency declarations. The decoder enforces these limits as it parses.
These are experimental limits. They bound manifest work, and give no time
guarantee for a whole configuration. Supporting two formats means authors
may maintain two copies. Revisit the limits and the default once we have
measurements from larger real plugin collections.

## 17. A symlink in the plugin root is a local plugin

**Status:** Active (2026-12-10) · b95e4bb

**Goal:** Let users point a plugin at their own checkout by symlinking it into the plugin root,
without clutch.rex changing that checkout.

**What we found:** `update_state` recorded such a plugin as a symlink but classified it as
managed, so update followed the link, pointed the external checkout's `origin` at the spec URL,
and moved its HEAD. Build tracking already exempted symlinks.

**Options considered:** Check `is_symlink` in every operation. Refuse symlinks. **Classify them
as local (`is_local`), like `dir` and `dev`.**

**Decision:** As in the last option. They load, but update, restore, check, origin sync, clean,
the lockfile, verify, health's git checks, and build tracking skip them.

A symlink whose target is missing is still the user's link: `Fs.list_dir` marks it `broken` (a
second `find -L ... -type l`, run only when the plugin root has links), and `update_state`
records it as local and not installed, with `_.broken` set, which status, the plugin picker, and
health report. Install skips it, so the link is neither replaced nor followed.

**Trade-offs:** A symlink can't be used to have clutch.rex manage a checkout stored elsewhere;
use the plugin root (or `root`) for that.

**Revisit if:** Users want managed checkouts outside the plugin root.

## 18. `check` fetches into a private ref namespace

**Status:** Revisited (2026-12-10) · d2ddd76

**Goal:** Check for Updates changes nothing an operation relies on. It runs without the operation
lock, so it must not race an update or leave state a later lockfile write misreads.

**What we found:** Check called `sync_origin` and fetched `origin`. For a spec moved to a fork,
that pointed `origin` at the fork while HEAD stayed put; the next lockfile write then recorded the
old commit with the fork's URL.

**Options considered:**
- `git ls-remote`. Rejected: no objects, so "N commits behind" can't be counted, and tag peeling
  and semver matching need more code.
- Take the operation lock. Rejected: check would then fail whenever a sync runs.
- **Fetch the spec URL by URL into `refs/clutch/check/{heads,tags}/*` (`--no-tags --prune`) and
  resolve the target there.**

**Decision:** As in the last option. With no `branch` in the spec, the default branch is still
read from the local `origin/HEAD`, which is what update would use. An explicit `branch` missing
on the remote is an error (for update too), not a fallback to HEAD.

Revisited 2026-12-10: a review found that check still wrote FETCH_HEAD, and that two checks
sharing the namespace could resolve each other's fetched tips. Each run now fetches into
`refs/clutch/check/<time>-<token>/` (the token from `os.tmpname`, unique across processes) with
`--no-write-fetch-head` (git 2.29 or later; older git still writes FETCH_HEAD), and removes that
namespace when done with one local `git fetch --prune . +refs/clutch/none/*:<ns>*` (git has no
other way to delete many refs in one process without stdin). The same cleanup removes the old
shared namespace and namespaces older than an hour, which only a check that died leaves; younger
ones may belong to a check still running and are kept. We also considered a throwaway repository
per check (with the plugin's objects as alternates) and rejected it: it doesn't carry a partial
clone's promisor settings, so fetching into it could fail or download far more.

Revisited again 2026-12-10 (external review): taking a namespace's age as proof that its check
died was wrong. A check that is paused, or still working through a long list of plugins, can
resume after another check deleted the refs it fetched and then resolve the wrong target (or
fail). Cleanup now removes only the run's own namespace and the old shared one
(`refs/clutch/check/heads/*` and `tags/*`), in the same single `fetch --prune`, which also
saves the `for-each-ref` it ran before. We considered reclaiming abandoned namespaces while
holding the operation lock, but checks don't take that lock (see above), so holding it proves
nothing about them; recording each check's liveness (a heartbeat file per namespace) would cost
a write per plugin and still need a staleness guess.

Revisited for Preview Update (decision 42). A deleted release tag can
survive an ordinary fetch, and a partial clone can fetch a missing commit
from its old origin during `rev-parse`. Check resolves targets offline
after its fetch. For a commit it also checks whether a fetched branch or
tag contains it. Update captures the same private refs during its normal
fetch for every selector. A custom [fetch mapping](https://git-scm.com/docs/git-fetch#CRTB)
can put the tip of a different branch at `origin/release`. Only the fetched
`refs/heads/release` can supply the commit for `branch = "release"`.

Revisited 2026-12-17 for ordinary tag imports. An unchanged source could
publish a Unicode tag onto an equivalent local path before checking it.
Ordinary Update now stages its configured fetch mappings as well as its
selector refs. It checks the projected paths on the checkout's ref volume,
then imports from that snapshot locally. Automatic tag imports do not prune
local-only tags. Explicit mappings keep their force flags, exclusions and
pruning behavior. Empty fetch refmaps prevent Git from opportunistically
publishing tracking refs during the private fetch. This adds local Git
commands to ordinary updates and retains the existing second fetch when
exclusions would hide selector refs. It avoids an unguarded second remote
fetch between the spelling check and tag publication.

Git can resolve `release` to a tag and `release/next` to a branch. Give each
distinct exact shorthand source a numbered ref so those paths cannot collide,
including when the URL changes ([#72](https://github.com/kevinswiber/clutch.rex/issues/72)).
Reuse that ref for repeated mappings of the same source. If the local import
fails on a URL change, show the configured names in place of the numbers
in Git's message. The first fetch keeps fully qualified sources under their
original names so an exact mapping and a wildcard mapping can still agree
on the same source and destination.
The separate fetch for excluded exact sources numbers every such source.

When replaying those mappings, resolve `tags/release` as `refs/tags/release`
if it exists, even when there is also a tag named `tags/release`. Apply the
same rule to `heads/`. Git may resolve a shorthand outside those namespaces.
When its destination overlaps another mapping, give Git both mappings under
a separate private prefix in the same fetch. That lets Git reject distinct
sources even at the same commit. This can temporarily duplicate a matching
wildcard's refs. Never replay those extra refs. Only reuse a staged ref for
matching sources and objects. A tag that moves between the two fetches for
an exclusion can also report a conflict. Retry after the tag settles.

The replay keeps Git's prior distinction for `pruneTags` configuration.
The former explicit tracking fetch ignored it, while the configured-fetch
fallback honored it. Exclusions stay as patterns rather than expanding the
command line with every matching ref. Excluded custom wildcard sources stay
filtered during network fetches. An excluded exact custom source is fetched
individually for the local replay, since Git needs it present before applying
its negative refspec. This can transfer that one source's objects. Heads and
tags already have the complete selector snapshot. An excluded tag remains
available for selecting a revision. Its automatic import cannot conflict
with a branch explicitly mapped to that local tag. Git prunes an excluded
exact destination but preserves exclusions under wildcard mappings, so the
preflight models both behaviors. Unqualified wildcard destinations are refused
because Git otherwise ignores their expanded names as invalid local refs.

Choose the branch name before fetching. Without `origin/HEAD` or a local
branch, fetching a new `origin/main` can change the fallback from `master`
to `main`. Read symbolic refs by full name because importing a tag named
`origin/main` can change how Git abbreviates the branch. Self-update uses
the live checkout's default and carries `origin/HEAD` into the staging clone.

Include the configured remote-tracking mappings alongside the private
refspecs so Git still [prunes deleted branches](https://git-scm.com/docs/git-fetch#_pruning).
Otherwise an old `origin/topic` blocks a new `origin/topic/next`. Omitting
an extra mapping for pull requests could also prune `origin/pr/1` while
the pull request still exists. Negative refspecs would filter the private
refs too. For exclusions, other destinations, or a mapping list too large
to pass safely on the command line, let Git fetch as configured and then
fetch the private refs by URL in a separate command.

Only set an upstream when the mappings to that destination all name the
selected branch. Otherwise asking Git to track `origin/release` could
make a local `release` follow a different branch.

An ordinary fetch also imports tags into `refs/tags`. Given the short ID
of one commit and a tag of that name pointing elsewhere, `rev-parse` can
choose the tag. A symbolic selector such as `origin/main` can resolve
against yesterday's tracking branch in Preview and today's in Update.
Both commits may be reachable. Require hexadecimal IDs for `commit`,
leaving names to `branch` and `tag`. Enumerate [matching object
IDs](https://git-scm.com/docs/git-rev-parse) with `--disambiguate` and
require exactly one matching object, which must be a commit, before
checking reachability. A matching tree, blob or tag object also makes
a prefix ambiguous, even if only one commit matches. An explicit `tag`
still selects the tag. A fresh partial clone during Install can ask its
own source for an exact full ID outside the advertised branches and tags.
Check, Preview and Update still require reachability after their fetch.

The network fetch itself may need a missing blob to complete a thin pack.
For that command only, [Git 2.46 and later](https://raw.githubusercontent.com/git/git/v2.46.0/Documentation/config/remote.txt)
can reset the list of URLs for `origin` to the selected source. With older
Git, when the source changes, avoid advertising local history to the new
source. This can download more history but avoids relying on blobs from
the old origin.

After a repository moves, a partial clone can already have the target commit
but lack some of its files. Even `read-tree --dry-run` can ask the old origin
for those files. Before an ordinary or forced checkout from a new source,
Update lists missing objects in the target tree and requests them by ID
from the new URL. Disable Git's lazy fetches during checkout preflight,
checkout and forced discard. If the object download fails, the old source,
checkout and pin stay intact. Preview skips this step and labels missing
contents.

Checkout filters can make their own requests. During each checkout,
including a forced discard, give filters such as Git LFS the new `origin`
URL for that command only.
Before Git 2.46, this appends the URL. A filter that uses the first URL
can still contact the previous source. Configure that filter for the new
source or upgrade Git before retrying. Preview runs no checkout filters.

On a source change, Update fetches by URL and checks the target and any
required signature. Check [linked worktrees](https://git-scm.com/docs/git-worktree)
before risking local edits. A branch can become busy after that check,
and `read-tree --dry-run` cannot predict every checkout refusal. Test the
ref imports with `--dry-run`. A dry run never creates the refs, so it can
miss a tag such as `v1` blocking `v1/beta`, or a branch mapped to `origin/pr`
blocking a pull request mapped to `origin/pr/1`. Check the resulting paths
before checkout or forced discard. Respect `core.ignorecase` when comparing
paths. Keep all local tags, but count only tracking refs that survive
pruning, including symbolic, unmapped and excluded refs. This allows a
stale parent to give way to a new child or vice versa. Report a conflict
only if the import would write one of the refs. Git can already store
both `V1` and `v1` in `packed-refs` on a case-insensitive volume.

Lowercasing a ref name can miss aliases such as `τέλος` and `ΤΈΛΟΣ`.
Compare each path component so a tag also protects its path from an
incoming child. For non-ASCII names, or competing ASCII spellings when
`core.ignorecase` is false, ask Git where it stores refs. With the files
backend, create a private directory under the shared `refs` directory.
Write a marker for each distinct spelling that needs a check and read it
back by all spellings. This uses the volume's own rules even when both
paths are new. Remove the markers and directory before checkout. Stop if
the check or cleanup fails. Reftable has no loose ref paths to probe.

`git for-each-ref` skips dangling symbolic refs even on success. A
pruned branch can leave `origin/HEAD` pointing nowhere and still block
`origin/HEAD/topic`. To include those names with both files and reftable,
use [Git's replacement-ref iterator](https://github.com/git/git/blob/v2.54.0/refs.c#L1935-L1944)
which includes broken refs. Run `git replace --list --format=short` with
`GIT_REPLACE_REF_BASE=refs/` only for that listing. Keep object replacement
and network access disabled. Check that the listing includes the current
fetch's private namespace and the existing names in the normal listing.
Treat any extra tag or tracking name as occupied. This needs one extra
Git command per source switch regardless of branch count. Revisit if
Git changes which refs its replacement iterator includes.

Wait for checkout to succeed and HEAD to match the target before
publishing the refs. Import tags without pruning or forcing them, then
refresh and prune the tracking refs and set `origin`. Check both imports
even when HEAD stays at the same commit so a tracking conflict can stop
the switch before tags are added.

Use the checkout's `remote.origin.fetch` for that local import. Pruning all
of `origin/*` against just the fetched heads could delete a live pull
request and create an excluded branch. The default mapping can reuse the
private heads. For custom mappings, stage fully qualified names and wildcard
matches under `mapped/` and exact shorthand names under `short/`. Check both
sets of destinations together before checkout. Only the private heads and
tags can supply an update target. Apply the original destinations, force flags
and exclusions together in the local fetch from those refs. This limits
pruning to mapped remote-tracking refs. An existing origin with no mapping
keeps its refs. A missing origin gets Git's default mapping alongside
any mappings from the user's global Git config.

Git applies exclusions after expanding short names. Requiring full source
names with exclusions avoids turning `main` into a way past
`^refs/heads/main`. Stop before checkout if a mapping cannot be translated
or either expanded list exceeds the 8 KiB command-line budget. Falling back
to a normal fetch from `origin` here would contact the previous repository.

The checkout and source switch are separate Git operations. If a run
stops between them, HEAD may have moved while the old URL remains.
Reverting the spec then makes the URLs agree even though the files still
come from the new source. Every lockfile writer keeps the previous pin
until the checkout is complete and the configured or expanded fetch URL
matches the spec. This covers checkout and submodule markers, unfinished
forced discards, and an unreadable Git directory. Otherwise a later Clean
could pin the new commit under the old URL and Restore could build it.
Retry Update to finish the switch. Restore uses the lockfile.

Changing both the source and HEAD requires a checkout that can store the
recovery marker. A linked worktree or separate Git directory uses a
`gitdir:` file and cannot store it (decisions 19 and 21). Refuse this
combination before moving HEAD. Ordinary same-source updates still work.

**Trade-offs:** Fetched objects are no longer kept alive by refs, so each check downloads new
commits again until an update fetches them, and gc can drop them in between. Fetching a different
URL into a partial clone downloads full blobs for new commits. Without a `branch`, a spec moved to
a fork with a different default branch is still checked (and updated) against the old default's
name. A check that dies (killed, or Rex stopping an action) leaves its namespace behind for good:
a few refs per plugin, which keep the commits they point to from being garbage collected.
`git for-each-ref refs/clutch/check/` lists them and `git update-ref -d` removes them.

**Revisit if:** git offers a cheap way to count commits from `ls-remote` results, users want
the default branch re-read from the new remote (that needs a network call per plugin in update
too), or leftover check namespaces pile up enough to matter (then track liveness).

## 19. `force=true` discards tracked edits, never untracked files

**Status:** Revisited (2026-12-10) · d2ddd76

**Goal:** `force=true` on update, restore, and sync does what the README says: discard local
changes. Previously it only skipped the dirty-tree check, so a conflicting edit still failed the
checkout and a restore at the locked commit kept the edits.

**Options considered:**
- `git checkout --force`. Rejected: it also overwrites untracked files in the way.
- **`git reset --hard HEAD` when the tree is dirty, then a normal checkout.**

**Decision:** As in the last option, also when the checkout is already at the target or locked
commit (reported as updated/restored with "discarded local changes"). Untracked files are never
removed or overwritten; one where the new commit has a file fails that plugin's update. Staging
checkouts use a separate `fresh` flag. clutch.rex's own checkout is unaffected (see 8).

Revisited 2026-12-10: a review found two ways the reset still lost files. `reset --hard`
overwrites a file left untracked by a staged deletion (and deletes a file staged as new), and
`checkout` overwrites ignored files by default. Now, before anything changes, `Git.force_conflicts`
lists untracked and ignored files (`ls-files --others`, no exclude rules) and files staged as new,
file by file, and compares them with the paths HEAD and the target track (same path, a tracked
file where a parent directory is, or tracked files below the path).
Any hit fails the plugin with nothing changed, tracked edits included. Otherwise the index is
reset first (so staged new files become untracked and survive), then `reset --hard`. Every
non-staging checkout passes `--no-overwrite-ignore`, with or without `force`.

Revisited again 2026-12-10 (external review): the comparison still missed two cases, and both
lost files. On a case-insensitive file system (`core.ignorecase`), an untracked `docs/guide.txt`
didn't match HEAD's `docs/Guide.txt` after a staged deletion, and `reset --hard` wrote over it.
A file staged with `git add -N` was in neither list (`diff --cached` hides intent-to-add
entries), so `reset --hard` deleted it to put back the file HEAD has where its directory was.
Rather than make the comparison perfect, git now does the protecting. `Git.discard_changes`
works in a private git directory inside `.git` (`clutch-discard`, sharing objects and refs
through `commondir`, as a linked worktree does). Its index starts as a copy of the repo's;
files HEAD doesn't track (staged new or intent-to-add) are unstaged there, every tracked change
is staged, and the result is committed as its HEAD. A normal `checkout --no-overwrite-ignore`
from that commit to the target is then the discard: git refuses it when an untracked or ignored
file is in the way, with the same rules (and case folding) as any checkout. Only when it
succeeds does the private index replace the repo's; the real checkout that follows has nothing
left to change. On refusal the repo is as it was, index included. `reset --hard` and the path
comparison (`Git.force_conflicts`) are gone. The commit of the changes is kept in
`refs/clutch/discarded` (written before the checkout, so also when git refuses), with a reflog
for earlier ones. We considered
`read-tree -m -u` from the same commit (no private HEAD needed), but since git 2.34 it
overwrites ignored files, and moving the real HEAD to the commit first would leave the plugin
on it if the run died.

Revisited a third time 2026-12-10 (external review): the private checkout ignored the repo's
own index lock and wasn't a transaction. With a stale `.git/index.lock`, force rewrote the
files and replaced the index anyway, the real checkout then failed, and the hold-back mark was
removed. A failure at the index rename left the target's new files untracked, and the next
forced run refused to overwrite them, so "the next forced run finishes the job" was false. The
recovery ref also lost what was staged when it differed from the working tree. Now:
- The real `.git/index.lock` is created first, exclusively, as git does (a hard link with `link`,
  which refuses an existing name; plain Lua can't open a file exclusively), and held until the
  new index is renamed into place through it. A running git command, or a lock one left
  behind, fails the plugin before anything changes, and the index can't change under us.
- A record (`.git/clutch-discard-record`: the target commit, and the saved one) is written
  before any file changes. It stays after any later failure, and while it is there the plugin
  is held back like one with unfinished submodules, isn't built, and a forced update or
  restore discards again even with a clean tree. It is removed only when HEAD, the index, and
  the files agree: after the caller's checkout moves HEAD, or at the end of a same-commit
  discard. A checkout git refuses writes nothing, so after a refusal the record is removed
  again, unless `git diff` or the files at the target's new paths show the checkout got
  partway (that test was wrong; see the fourth revisit).
- The next forced run takes back what the interrupted one wrote: a file at a path a recorded
  target adds that has exactly that target's content (`hash-object`) is tracked again before
  the snapshot, so the checkout may replace it. A file with any other content is still
  untracked, and git still protects it. (Too broad: see the fourth revisit.)
- The saved commit has what was staged (a `write-tree` of the index before anything is
  unstaged) as its second parent, as `git stash` does.

We considered doing without the private directory now that git's lock is involved: save the
edits with `git stash create`, then `read-tree -m -u` or `reset --keep` in the real repo, which
take the lock themselves. `read-tree -u` overwrites ignored files (see above), and
`reset --keep` and `reset --merge` keep local changes or refuse; none both discards tracked
edits and refuses for untracked and ignored ones. We also considered rolling back
instead of rolling forward on failure, but a rollback is one more checkout that can fail the
same way; the record lets any later forced run finish from wherever the last one stopped.

Revisited a fourth time 2026-12-10 (external review): five more holes, each reproduced.
A checkout git refused was taken for a partial one when an untracked file at a new path
happened to match the target, so the record stayed, and after upstream dropped the path the
next forced run took the user's file back and deleted it. A non-forced update ran over an
unfinished discard (the tree looked clean) and removed the record, leaving the interrupted
run's file untracked; and `Git.checkout` dropped the discard's "files changed", so the run
skipped the reload that holds the plugin back. A failed snapshot of what was staged (or a
failed `write-tree`) was ignored, so the staged version was missing from the recovery ref.
An error raised by `Oplock.ensure` (the operation lock lost) inside the locked section left
`.git/index.lock` and the private directory behind, and a competing run removed the fixed
private directory before taking the lock. Recovery recognized only regular files, so an
interrupted checkout that added a symlink could never be finished.

Before patching we wrote down what the transaction must hold at every step and checked the
code against it.

*What is at stake:* the user's tracked edits (working tree and index, including what was
staged), their untracked and ignored files (including files staged as new, which become
untracked), and a merge in progress.

*Invariants:*
1. **Snapshot first.** No file and not the index changes until both the working-tree
   snapshot and the staged snapshot (its second parent) are commits and
   `refs/clutch/discarded` points at them, with a reflog entry. If either fails, nothing
   changes. Both come from a copy of the index, so the index must be read in full first and
   the copy must match it byte for byte: no index file is an empty index, but one that is
   there and can't be opened, read, or read to its full size stops the run ("can't read the
   index", nothing changed). An index with unmerged entries has no staged tree, so a forced
   discard refuses it ("unresolved conflicts", nothing changed) rather than throw the merge
   away.
2. **Untracked files are never touched.** No forced run, and no later recovery, removes or
   overwrites a file that was untracked or ignored before the run. Git refuses a checkout
   with one in the way. Recovery may track a file again only at a path the record lists as
   one an earlier checkout could create from nothing (nothing untracked or ignored at or
   below it just before that checkout), and only when what is there now is exactly the
   recorded blob: for a symlink, its target hashes to the blob; for a file, its raw bytes
   (`hash-object --no-filters`) do. The blob is the only evidence of a checkout's output
   that doesn't depend on when or how the checkout rendered it, and with it nothing can be
   lost: those exact bytes are an object git already has. A file the checkout converted
   (eol, `ident`, a smudge filter, `working-tree-encoding`) never matches, nor does a half
   written one, nor one the user edited; which bytes are the run's and which the user's only
   the user can tell, so the run fails with nothing changed, the plugin stays held back,
   and the error names the path for the user to move. The executable bit isn't content and
   isn't compared. A file taken back enters the snapshot with no conversion: its object is
   written from the raw bytes (`hash-object -w --no-filters`, which must give the recorded
   blob again, so the bytes haven't changed since the comparison and the object exists) and
   staged by id with the recorded mode (`update-index --add --cacheinfo`, batched by count
   and bytes like every path list, so no command line nears the system's argument limit),
   so no clean filter runs on it and the snapshot holds the exact bytes. The raw-byte
   guarantee ends at that second hash: a write to the file between it and the checkout that
   follows (a user editing a file of a plugin while a forced retry of that plugin runs) is
   not seen, and the checkout may replace or remove it. Holding the user's edits there
   would need git to compare raw bytes, which it doesn't; the window is a forced retry's own
   run, which the user started. Such an entry has no stat data,
   so where the next checkout must replace or remove the file, git compares its content
   through the clean conversion first: where that conversion maps those bytes to the blob
   (no filter, or one that leaves them alone), git replaces or removes it, and the bytes are
   in the snapshot; where it doesn't (a clean filter that rewrites the blob's own bytes),
   git calls the file changed and refuses, so nothing changes, the plugin stays held back,
   and the user moves the file. Whatever recovery takes back goes into the new snapshot
   before anything changes; where the new target changes a path it took back, the path is
   recorded again with the new blob, since the real index still doesn't track it.
3. **Journal before change.** The record (`.git/clutch-discard-record`, written by rename)
   lists every target, every snapshot, and each path a checkout could create from nothing
   (`new <mode> <blob> <hex path>`; a trailing raw hash, which records written by ea57b19
   carry, is ignored), and is on disk before the private checkout starts. It is written once
   per run; nothing is added to it after the checkout. It
   accumulates across interrupted runs. It goes away only when HEAD, index, and files agree
   (after the real checkout moves HEAD, or at the end of a same-commit discard), or when
   git refused the checkout and nothing changed; then the previous record, if any, is put
   back byte for byte. "Nothing changed" means: the files match the private index, the
   private index still matches the snapshot (a checkout stopped after writing its index
   fails this), and none of the paths it could create from nothing exists. A record that is
   there but can't be read (permissions, an I/O error, a directory in its place) counts as
   there: the plugin is held back with the I/O error in the reason, and a forced run stops
   with nothing changed, since it can't add to the record without losing it. The same holds
   for the submodule mark (see 21), and for a managed checkout whose `.git` is there but
   can't be read or searched, or is neither a directory nor a `gitdir:` file
   (`Git.GIT_UNREADABLE`): whether a run left it half changed can't be told. The record and
   mark live only in a `.git` directory. A checkout whose `.git` is a `gitdir:` file (a
   linked worktree, a separate git dir) has neither, since a forced discard refuses it, so
   lookups and removal treat it as having none and update it normally; a plugin with no
   `.git` at all is not a checkout clutch.rex tracks this way (local and `dev` plugins are
   exempt anyway). Telling these apart takes a few `io.open`s, no process: `.git/HEAD`
   first, since a `.git` that can be searched but not listed (mode 300) can't be opened
   itself, yet git works in it and its HEAD reads; only when HEAD can't be read is `.git`
   opened, to tell a `gitdir:` file from nothing from something unreadable (a `.git` that
   can't be searched fails both and is held back). ENOENT is errno 2 in C Lua and LuaJIT, and Rex's GopherLua gives errno 1 with
   Go's "no such file or directory"; a directory opens but fails to read with "is a
   directory"; `rex` offers no file-system API to ask instead. Nothing clutch.rex writes
   under a plugin's `.git` (the record, a record put back after a refusal, the submodule
   mark, the index-lock claim, the private directory and its files) creates a missing
   directory (`Fs.write_in_dir`, `Fs.mkdir`): an operation that lost the operation lock
   while another process cleaned the plugin away can't recreate any of it. Nor does such an
   operation remove any hold-back state: every removal of the record or the mark (a
   finished discard, a record put back or dropped after a refusal, a mark dropped after a
   refusal or once submodules are set up, the cleanup when a run raises) checks first that
   this process still holds the operation lock, and when it doesn't, leaves the file. The
   file may be the new owner's (it moved HEAD and its own submodule step failed); leaving
   one that is ours only holds the plugin back until an update or restore finishes. A
   record or mark that should have gone and is still there is named in the error
   (`Git.RECORD_LEFT`, `Git.MARK_LEFT`).
4. **Held back while unfinished.** While the record exists the plugin isn't loaded or built,
   and only a forced update or restore touches the checkout: without `force`, update and
   restore (and `Git.checkout`) fail with "run it again with force=true" before the
   clean-tree and same-commit checks. A forced run that fails after files may have changed
   returns `changed` (`Git.checkout`'s fourth result), and update and restore report the
   plugin as changed ("files partly changed") as well as failed, so the background run
   reloads and the hold-back takes effect. One that raises instead (the operation lock was
   lost) after files may have changed raises an error object (`Git.partial_error`) that
   reads as the original message plus which checkout may have changed and carries the
   checkout and plugin name; `bin/clutch.lua` reports those plugins as changed and failed,
   and reloads. An API caller gets the same error. An ordinary checkout in a plugin with a `.git` directory first runs
   `git read-tree --dry-run -u -m HEAD <target>` to detect conflicts without changing files.
   That probe permits ignored files to be overwritten. Before recording a target,
   clutch also checks additions and type changes against ignored files in the checkout.
   A known obstruction leaves the previous checkout usable. Sparse checkouts use Git's
   `sparse-checkout check-rules` to limit the probe to paths Git would write. When an older
   Git cannot report those paths, the real checkout keeps the marker on failure.
   Before dispatching the real checkout it atomically records the target in the hold-back
   marker, even when submodules are disabled. Every real checkout failure retains this
   evidence and reports a possible change. A failing filter can leave an ignored startup file
   while HEAD, index and porcelain status all look unchanged. A stale owner has no marker to
   rewrite after the command returns.

   **Change reporting (revised in reviews 9 and 10).** The rule: a run reloads when anything a
   config load reads may have changed on disk, whether the operation returned or raised, and
   whether or not the step counts as a success. Review 10 found three more writes that skipped
   their note, so the decision no longer depends on every path remembering to note. Two parts:
   1. *State is compared.* What a load reads as state (per configured remote plugin: whether
      its directory is there, its `.git` kind and HEAD, why it would be held back, from the
      discard record, the submodule mark, and builds.json as on disk, and under
      `strict_lockfile` the commit its lockfile entry pins; for clutch.rex its directory,
      `.git` kind and HEAD) is read from disk without module caches (`clutch.manage.state`,
      with a local Git fallback for HEAD when needed, including reftable). The outermost
      operation compares the state when it takes the lock with the state when it ends, on
      return and on raise. Each difference becomes a change (`state`, naming the plugin and
      what differed). A cleanup that fails, a write with no note, or a stale cache can't hide
      a change to state. After a lost lock a change by the new owner can cost one extra
      reload. If HEAD needs the Git fallback, losing the lock stops that read and the run
      requests a reload because the state is unknown. An unreadable state file makes
      the snapshot uncertain and requests a reload. An unreadable or malformed build-record
      file also blocks adoption and holds back managed plugins that declare builds. Missing
      records retain the existing adoption behavior.
   2. *File contents are noted before the step.* Modules and `clutch.lua` can change while
      that state stays the same, so each step that can write them notes `attempted` before it
      starts, and counts as a change whether it succeeds, fails, or raises.
   Both go into the same list on the operation lock's acquisition (`hold.changes`, from
   `Oplock.with_lock`/`Oplock.current()`), which is tied to `with_lock` being on the Lua
   stack, as re-entry is. There are no counters: Sync's nested steps re-enter the outer
   acquisition and add to its list, each new acquisition starts empty, and an operation Rex
   stopped at the action time limit (no Lua unwinding) takes its list with it when the next
   acquisition retires its hold. The outermost operation hands the list on in both exits: in
   its summary (`summary.changes`) when it returns, attached to the error
   (`Git.partial_error`) when it raises; `Manage.changes()` returns the latest list.
   `bin/clutch.lua` is the only place that decides to reload (the Rex actions start it; the
   UI's reload item is a manual reload): any entry in the list sets `changed` and reloads, and
   the summary lists still feed the status text. The notes made after a step succeeds
   (`installed`, `updated`, `restored`, `removed`, `built`, `marked`, `held_back`, `pinned`)
   only label the status; `attempted` and `state` entries get a "touched" or "changed" line
   for a plugin no other line names, and never put it in a success list. Review 10 also fixed
   the stale cache at its root: `Lock.update` works on a copy and publishes it only after the
   atomic write succeeded, and `Builds.pending` puts its old record back when its save fails,
   as `Builds.record` already did.

   What a config load reads, and how a change to it is caught (reader-side audit):
   - **Each plugin directory** (`Spec` scan, `_.installed`), **`.git` kind and HEAD**
     (`Git.git_kind`, `Git.head_commit`), **hold-back state** (`Git.incomplete_reason`:
     discard record, submodule mark, unreadable `.git`; `Builds.needs_build` from
     builds.json), **strict pins** (the lockfile, only under `strict_lockfile`), and
     **clutch.rex's checkout**: compared (part 1). This covers promote, Clean, the swap,
     `Me.recover`, checkouts, discards, journals and marks that stay, pending and failed
     build records, and pin writes, with or without a note. Not compared: local, `dev`, and
     virtual plugins (clutch.rex doesn't write their state; a build into one is noted), the
     entries of the plugin root that aren't configured plugins (a load lists them only for
     Clean), and builds.json bytes that don't change a hold-back reason (`adopt`, `forget`).
   - **Module files and `clutch.lua`**: noted `attempted` before each step that can write
     them (part 2): a checkout or forced discard in a plugin's directory (update and restore),
     submodule setup, a build command (local plugins included), removing a plugin directory
     (Clean), moving a new checkout into place (promote), and clutch.rex's swap. Staging
     clones aren't read by a load until promoted.
   - **Not read by a load:** fetched objects, remote refs and URL, branch tracking; job
     guards (`install.missing`, `build_needed`, which only stop a load starting the same run
     again); shell approvals, snapshots, and loaders (read by shells and the Shell Hooks
     picker).

5. **The index lock is ours alone.** `.git/index.lock` is created exclusively (`link` to a file
   holding a per-run token) before the index is copied, and holds that token until cleanup
   removes it. The new index is not published through the lock as git does (renaming the
   lock onto `index`): it is renamed straight from the private directory onto `index`, only
   after checking the lock still holds this run's token. A reader sees the old or the new
   index either way (both are one rename), and no cooperating writer gets in while the
   claim is there. So at every step, cleanup can tell the lock is this run's by its
   content: the whole locked section runs under `pcall`, and on any return or error the
   lock is removed only while it still holds this run's token, the run's own directory is
   removed, and the error is raised again. A lock someone else put there after ours was
   removed (by hand, as stale) is left alone, also when the publish fails. Between the
   check and the rename, or the check and the removal, a process that removes our lock
   without owning it can still interleave; git's own lock has the same window. Each run
   works in its own private directory (`.git/clutch-discard-<token>`). Only a run that
   holds the lock sweeps directories other runs left behind.

*Crash points (what the next run sees and may do):*
- Before the lock: nothing changed.
- Lock taken, before the record: only a stale `index.lock` if the process was killed (git
  and clutch.rex refuse until it is removed); after an error, nothing.
- Record written, checkout not started or refused by git: a refusal restores the record; a
  kill leaves it, and the next forced run finds none of the recorded paths (or only files
  it may take back by 2) and proceeds.
- Checkout partway or finished, index not published: HEAD and the real index are old, the
  files a mix. The next forced run stages every tracked change (the partial writes; the
  user's own versions are in the previous snapshot, in the reflog), takes back recorded
  paths that still hold what was written, snapshots, and checks out its target, which may
  be a newer one: everything the earlier run wrote is now tracked, so git replaces or
  removes it as the new target says, and paths the new target adds are recorded afresh.
  Files there that aren't the recorded blob (converted by the checkout, half written, or
  edited) stop it until the user moves them (2); a checkout that converts nothing is
  finished automatically even after a kill in the middle of it. Modified, deleted, and file-to-directory (or back) paths need nothing more: they were
  tracked in the snapshot, and git's own rules apply to them on retry.
- Index published, HEAD not moved: the tree is dirty against HEAD, so the next forced run
  discards again (the snapshot is the target's state) and moves HEAD.
- HEAD detached at the target (`update-ref --no-deref`), branch not put back: the record is
  still there, so the plugin is held back and the next forced update checks out again even
  though HEAD is at the target. `Git.checkout` resolves the target to a commit once, before
  anything changes (the signature check covers that commit), and every later step uses it:
  `update-ref` and `checkout -B <branch> <commit>`, then `branch --set-upstream-to` for the
  tracking `checkout -B <branch> origin/<branch>` used to set up. The record stays until
  the tracking is set up too, so a run that stops in between leaves the plugin held back
  and the forced retry sets it up: that retry is a checkout clutch.rex runs, so like any
  update that moves the branch it sets the branch to track `origin/<branch>`, also over an
  upstream that differs (the run itself would have set it). With a custom fetch mapping
  that could point to a different branch, leave the upstream alone (decision 18).
  An update that finds HEAD on
  the target branch at the target commit, with nothing to discard (a non-forced checkout
  stopped there, which has no record), changes nothing else, so it sets the upstream only
  when the branch has none (`branch.<name>.merge` unset); an upstream the user chose, such
  as another local branch, stays. That is one `git config --get` per such plugin per
  update. Before, `checkout -B`
  resolved `origin/<branch>` again, so a fetch in between moved the files a second time to
  an unchecked commit and removed the record. The record is removed only once HEAD is at
  that commit; otherwise the run fails with HEAD moved and the plugin held back. The
  non-forced checkout had the same second resolution and uses the commit too.
- HEAD moved, record not removed: held back until a forced run's same-commit discard
  removes it.
- Ordinary checkout stopped after writing the index and files, ref not moved (no record;
  the mark says the checkout stopped partway, see 4): the plugin is held back, and the
  next plain update or restore checks out again when the index and tracked files already
  equal the target (`diff-index --cached` and `diff` against it): that checkout changes no
  file, so it can't lose anything, and it moves the ref and removes the mark. When they
  differ (the user changed something, or the target is now another commit), the plain run
  refuses with the uncommitted-changes error, and a forced one snapshots everything first.
  A run that finds HEAD at the target with this mark (same-commit repair) removes it only
  when the files and index are at HEAD, including staged gitlinks. Only an interrupted
  checkout gets the dirty-index retry exception. The marker retains every attempted target.
  If it differs from the recovered commit, Git lists untracked and ignored files at paths
  removed or replaced since that target. A surviving path keeps the marker until the user
  moves it. A legacy marker without a target checks every untracked or ignored Lua file,
  including plugin metadata and startup modules. Other build outputs can stay. A successful
  checkout confirms its commit directly. Comparing the index and working tree is necessary
  only on a later repair that did not itself complete a checkout.
  Path batches reserve up to 64 KiB on Unix and 16 KiB on Windows for arguments after
  quoting, including embedded apostrophes and repeated `--cacheinfo` options. On Windows
  the first 200 entries of a 240-file recovery exceeded the
  [CreateProcessW command line limit](https://learn.microsoft.com/en-us/windows/win32/api/processthreadsapi/nf-processthreadsapi-createprocessw).
  The smaller byte budget leaves room for the executable and fixed flags.
- Operation lock lost, the next owner moved HEAD and left its own mark or record: the
  stale run's cleanup leaves it (invariant 3), so the plugin stays held back for the
  current owner's failure.
- Operation lock lost and the plugin removed by its new owner (Clean) at any of these
  points: every step after that either runs git (fenced by `Oplock.ensure`, which raises;
  and a git command in a missing directory doesn't start), writes into a `.git` that must
  exist (fails), renames from the private directory (fails, the source is gone), or removes
  files (finds nothing). The operation fails and nothing is created at the plugin's path.

Revisited a fifth time 2026-12-10 (external review): six more holes against these
invariants, each reproduced. An index that couldn't be read was taken for no index, so both
snapshots were of an empty index and the staged version was lost (invariant 1). Recovery
compared hashes after git's clean conversion, so an `ident` file edited after the crash
matched and was deleted when upstream dropped it (invariant 2). `checkout -B` resolved
`origin/<branch>` again after HEAD moved (the crash point above). An unreadable record or
submodule mark read as absent, so a plain update ran over an unfinished discard and removed
the record (invariants 3 and 4). An error raised after files changed lost that fact, so the
background run neither recorded a change nor reloaded (invariant 4). Cleanup removed
`index.lock` without checking it once the new index was renamed into it, deleting a lock
someone else took (invariant 5). The invariants above now say
how each is kept, and `tests/force_index_spec.lua`, `tests/force_takeback_spec.lua`,
`tests/force_finish_spec.lua`, and `tests/force_script_spec.lua` reproduce each case.

Revisited a sixth time 2026-12-10 (external review of the fifth): five more. The fifth
revisit's take-back rendered the recorded blob again at recovery, so after the user edited a
file and then changed a smudge filter (or `core.eol`) so the blob rendered as the edit,
recovery took the edit back and deleted it; the snapshot held only the cleaned text. The
rule now: take a file back only on evidence of the bytes the checkout wrote, recorded before
it wrote them (invariant 2). Rendering before the checkout, rather than hashing after it,
keeps a run killed during the checkout recoverable without the user. A change the operation
already knew about (a checkout that returned, a failed publish reported as partly changed)
was lost when something later raised, so the run neither recorded it nor reloaded
(invariant 4). A managed checkout whose `.git` couldn't be searched wasn't held back, and
a `gitdir:` file checkout, which 9f7ef41 updated, was refused because `ENOTDIR` under it
read as an unreadable record (invariant 3). And the record was removed before the branch's
tracking was set up, so a run stopped there left the tracking unset (the crash point
above). `tests/force_evidence_spec.lua`, `tests/op_changes_spec.lua`,
`tests/force_gitdir_spec.lua`, `tests/hold_back_load_spec.lua` (config load), and
`tests/force_script_spec.lua` reproduce each case.

Revisited a seventh time 2026-12-10 (external review of the sixth): four more. The sixth
revisit's evidence came from a second rendering, which need not match the checkout: a target
that changed an `eol=lf` rule to `eol=crlf` was rendered with the old rule (LF recorded, CRLF
written), and a filter that renders differently each run recorded one rendering while the
checkout wrote another; in both, an edit equal to the recorded rendering was taken back and
deleted. The hashes now come from the files the checkout wrote (invariant 2), and a run
killed during its checkout leaves its new files to the user. Change reporting still lost
changes: Sync's nested operations each started the list afresh, and a submodule repair, a
self-update past its swap, Clean, and Build noted their changes only once they returned
(invariant 4). A `.git` that can be searched but not listed was held back (invariant 3).
And an update with nothing to do rewrote an upstream the user had set (the crash point
above). `tests/force_written_spec.lua`, `tests/force_evidence_spec.lua`,
`tests/change_notes_spec.lua`, and `tests/force_gitdir_spec.lua` reproduce each case.

Revisited an eighth time 2026-12-10 (external review of the seventh): the hashes taken after
the checkout were not evidence either. An edit made after git wrote a file but before it was
hashed, which the clean filter maps to the same blob, passed both checks and was recorded as
the run's, so a retry deleted it; and the step that recorded them ran without the
operation-lock fence and created the record's directory, so a run that had lost the lock
recreated `.git` in a plugin Clean had just removed. The recorded-hash designs (rendered
before the checkout in the sixth revisit, hashed after it in the seventh) are dropped: each
tried to know the bytes a conversion produced, and any rendering or timing can be matched
by a user's edit. The rule is now the one the review first asked for: a file is taken back
only when its raw bytes are the blob (invariant 2), and a converted file is left to the
user. The journal is written once, before the checkout, no git command of the discard runs
unfenced, and no write under `.git` creates a directory (invariant 3).
`tests/force_evidence_spec.lua`, `tests/force_takeback_spec.lua`, and
`tests/force_written_spec.lua` reproduce each case.

Each step of `Git.discard_changes` was checked against these, and tests cover the review's
cases (a refused checkout with a matching untracked file or symlink, then upstream dropping
the path; a non-forced update and restore over an unfinished discard; a failed staged
snapshot, a failed first `write-tree`, and a real merge conflict; a lost operation lock with
our lock and with someone else's; another run's private directory) and a crash before the
index is published for an added file, an added symlink, a modified and a deleted file, file
to directory and back, a checkout killed after writing its index, and retries after
upstream moved on (`tests/force_txn_spec.lua`, `tests/force_recovery_spec.lua`,
`tests/force_recovery_paths_spec.lua`, `tests/force_recovery_dirs_spec.lua`).

Revisited 2026-12-10 (Linux run): after the discard put the index and files at the target, the
real `git checkout` from the old HEAD failed where a directory at HEAD became a file at the
target: git called the target's file untracked ("would be removed by checkout") and refused.
This is not a git-version difference: git 2.43 (Ubuntu 24.04), 2.47 (Debian 13), and 2.55
(Debian sid) all refuse with `core.ignorecase` false, and Apple's git 2.54 refuses too once
`core.ignorecase` is set to false; with it true (macOS's default on its case-insensitive
volumes) every one of them succeeds. It hit any forced update across such a change on Linux,
not only a recovery. Rather than depend on that check, `Git.checkout` now moves HEAD to the
target with `update-ref --no-deref HEAD` (which touches neither index nor files) right after
the discard, then runs the usual checkout, which only sets up the branch. A run that stops
between the two leaves HEAD detached at the target with the record still there; the next
forced update then goes through the checkout even though HEAD is at the target, so the branch
is put back. A failure after HEAD moved is reported with `moved`. The file/directory cases run
with `core.ignorecase` both on and off. The oldest git the forced discard is tested against is
2.34.1 (Ubuntu 22.04, the `force*` suites under LuaJIT); the whole suite runs on 2.43.0
(Ubuntu 24.04) and on Apple's 2.54.

Revisited 2026-12-17 for Git reftable. The private Git directory gets its own `reftable`
directory before any Git command uses it. Git writes its private HEAD with `update-ref
--no-deref` both at initialization and after saving the edits. The common checkout's HEAD,
branch, HEAD reflog and index stay untouched during preparation. File refs use the same
steps and ignore the empty table directory. `tests/reftable_spec.lua` checks both backends
when supported and failed preparation before the working tree changes.

**Trade-offs:** A forced discard runs about a dozen git commands (plus `link` and a `find` to
sweep) per plugin with local changes; a failed checkout runs three more to see whether
anything changed, and a recovery up to four more. Submodule working trees aren't checked;
`submodule update` protects their untracked files but not their ignored ones. A plugin whose
`.git` is a file (a linked worktree) can't be forced. A run killed while holding the index
lock leaves `.git/index.lock` behind, as a killed git command does; git and clutch.rex then
refuse until it is removed. An operation that loses the operation lock mid-discard raises,
as every other step does; the plugin stays held back if files may have changed, and the
error says so, along with every other checkout the operation changed before it. After an
interrupted run, every new file the checkout converted (eol, `ident`, a smudge filter,
`working-tree-encoding`) needs the user to move it before a forced run can finish, edited
or not; so does one a clean filter would rewrite even though its bytes are the blob. A file
whose bytes are the blob is taken back even if the user wrote it; nothing is lost, since
the snapshot holds those bytes. Taking files back costs two `hash-object`s and an
`update-index`. After an
interrupted run, `refs/clutch/discarded` points at the later run's snapshot, which may hold
half-updated files; the user's edits are in its reflog. Any other file at a recorded path
stops recovery until the user moves it. A tracked file edited after the crash is discarded with the rest (it
is in the snapshot). With `core.symlinks=false` a symlink is checked out as a plain file,
which recovery doesn't take back (the kind differs), so that plugin stays held back until
the file is removed. A record written before this change has no `new` lines, so its
recovery takes nothing back and reports the files in the way. A plugin held back by an
unfinished discard stays held back until a run with `force=true`. Change reporting errs
toward reloading: a step that was attempted reloads even when it changed nothing (a
checkout git refused before writing, a Clean that failed before removing anything), and a
strict config reloads for a pin rewritten to a different commit even when admission doesn't
change. The two snapshots cost about ten file opens per configured plugin each, plus reading
builds.json and (under strict) the lockfile, per outermost operation; no process. A new step
that writes a plugin's files must note `attempted` before it starts; new state a load reads
must be added to `clutch.manage.state`. Rex's own GopherLua can't yield across `pcall`, so the quick test
of an abandoned operation runs under LuaJIT; under Rex it is covered by
`tests/action_timeout_spec.lua`'s real action timeout.

**Revisit if:** Users lose work to this, e.g. want edits stashed instead of discarded, or git
grows a way to discard tracked changes that refuses to touch untracked files.

## 20. A config reload with errors fails the run

**Status:** Revisited (2026-12-10), see 23 · 3705a45

**Goal:** A background run reports whether its config reload worked, not only that it asked.

**What we found:** `server.config_reload` succeeds even when the config fails to load (the server
keeps the last good config) and reports the problem in `diagnostics`. Script.reload treated any
answer as success, and `jobs/last.json` recorded only the intent to reload. The scratch-server test
had been passing against a config that couldn't `require("clutch")`.

**Decision:** A diagnostic with severity `error` fails the reload; other severities are warnings.
A failed reload makes the script exit 1 and sets `ok = false`, `reloaded = false`, and
`reload_error` in the run's status, which **Plugins: Last Background Run** shows.

Revisited 2026-12-10 (external review): the status file was rewritten after the reload only "while
its `id` is still this run's", but the check and the write were separate steps, and a newer run
started by the reload could publish between them and then be overwritten by the older outcome.
An interrupted reload also left a record that said the run had finished successfully. Each run
now has its own status file, and a reload in flight is recorded as pending; see 23. A reply to
`server.config_reload` without `generation` (the server always sends it, with `diagnostics`) no
longer counts as a successful reload: it doesn't say whether the config loaded. Before, a missing
reply body was treated as success.

**Trade-offs:** A config error unrelated to plugins (say, a typo elsewhere in `init.lua`) now fails
the run that triggered the reload. If the reload starts another run, **Plugins: Last Background
Run** shows the newer run; the older run's reload outcome is in its own status file and log.

**Status after a reload** (2026-12-18). Report `status_source` and
`runtime_observed` so a caller can tell a captured spec from an initialized
runtime. Keep the old flags. For `activation`, a hold takes precedence over
an error and an error over a successful load. A hold cannot unload code
that already ran. A lazy registration describes readiness at startup.
A spec capture reports unknown activation.

Keep the revision verified by this runtime in `runtime_commit` separate
from the checkout's current `full_commit`. Without a verified revision
we cannot say which commit ran. Neither observation proves plugin health.
Revisit this limit if startup records a commit for every checkout.

**Revisit if:** Rex gives scripts a way to tell plugin-caused diagnostics from others, or a
notification call to report reload failures directly.

## 21. A checkout whose submodules failed stays marked until they are set up

**Status:** Revisited (2026-12-10)

**Goal:** An update or restore that moved HEAD and then failed to set up submodules is reported as
a change, so the run reloads, and a retry finishes the job.

**What we found:** `Git.checkout` moved HEAD, then returned only an error when `git submodule
update` failed. Update and restore reported the failure alone, so a run with no other changes
skipped the reload, and a retry saw HEAD at the target and never ran the submodule step again.

**Options considered:**
- Roll HEAD back when submodules fail. Rejected: the rollback is another checkout that can fail
  the same way, and a network failure would block every update of a plugin with submodules.
- Run `submodule update` on every retry when the plugin has `.gitmodules`. Rejected: it moves
  submodules a user changed on purpose, and it can't tell whether anything changed, so every
  run would report a change.
- **A mark file in `.git` (`clutch-submodules-incomplete`), written before `submodule update`
  and removed when it succeeds.**

**Decision:** As in the last option. `Git.checkout` returns `ok = false, moved = true` when HEAD
moved but submodules failed; update and restore then report the plugin as updated/restored
("submodules failed") and failed, and skip its build. An update or restore that finds HEAD
already at the target but the mark present runs `submodule update` (after the signature check,
when required) and, on success, reports "submodules set up" and builds the plugin if it needs
it. The mark is read with a file open, no process.

Revisited 2026-12-10 (external review): Sync reported the submodule failure and then ran the
same plugin's build in its final build pass, with the mark still there. The build recorded
success at the new commit, so after a retry set up the submodules, nothing rebuilt; and a plugin
without a `build` loaded with its submodules missing on the reload the failure triggered. Also,
the mark was written only before `submodule update`, so a run that died between the checkout and
that step left no mark, and a mark that couldn't be written was ignored. Now:
- The mark is a hold-back state of its own. At config load, `Builds.hold_back` holds back every
  managed plugin with the mark (one file open each), with or without a `build`, and sets
  `plugin._.held_back`, which the loader, the `require` hook, and lazy triggers check (a plugin
  that needs a build gets it too, along with `plugin._.needs_build`). Status and health show it.
- No build runs while the mark is there (`run_build` refuses), so no record can claim the
  incomplete checkout was built. `cmd=build` reports such a plugin as failed; Sync's build step
  skips it when install or update already reported it.
- When a later update or restore sets the submodules up, it always runs the plugin's `build`,
  whatever the record says: a record from before this change may have been made without them.
- `Git.checkout` writes the mark before anything changes (before a forced discard, too; since
  review 10 also when the plugin sets `submodules = false`), and removes it only when `submodule update` succeeds or
  there are no submodules, or when git refuses the checkout and the mark is the one it wrote.
  When the mark can't be written, the checkout doesn't happen and the plugin fails. A mark
  that is there but can't be read counts as there, as the discard record does (see 19).

Revisited again 2026-12-10 (external review): two gaps let a plugin load while marked. The
loader read `plugin._.held_back` from the config load only, so a lazy plugin whose checkout a
run started changing afterwards still loaded on `require()` or a trigger. And when a retry at
the same commit set up the submodules, the mark was removed before the build was recorded as
pending, so a failed pending write left the old success record in charge and the next config
load admitted the plugin. Now:
- Every activation (`Loader.load` and the `require` hook, once it finds a module in the plugin)
  also reads the mark and the forced-discard record (`Loader.held_back_now`, at most a few file
  opens, no process) and holds the plugin back from then on when either is there.
- Before a retry removes the mark of a plugin with a `build`, it writes the pending build
  record; when that fails, the mark stays and the plugin fails.
- Removing the mark is part of success: when `os.remove` fails and the mark is still there,
  `update_submodules` fails instead of reporting the plugin set up.

Revisited a third time 2026-12-10 (external review of the forced discard, see 19): a forced
checkout whose discard failed after it started changing files returned only the error, so the
run reported no change and skipped the reload. `Git.checkout` now returns a fourth result,
`changed`, independent of `moved` (HEAD moved): update and restore report such a plugin as
updated or restored ("files partly changed") as well as failed. The mark the checkout wrote
stays then (it is removed only when nothing changed), as does the discard record, which is
what holds the plugin back. When the discard raises (the operation lock was lost), the mark is
removed only if no discard record is on disk, that is, when no file can have changed.

The same review also found that the activation check didn't cover a
plugin that was already loaded or still loading. Its next new module went straight to the
`strict_lockfile` check, so an eager plugin read a module from a checkout marked after it loaded.
Now every first read of a module or `plugin/*.lua` file from a loaded or loading plugin runs
`Loader.held_back_now` too (the same few file opens). A mark written while a plugin loads stops
the rest of that load: its remaining `plugin/*.lua` files and modules are refused, the error is
recorded on the plugin, and it stays held back. Modules it read before the mark stay in
`package.loaded` and keep working; only new reads are refused.

Revisited a fourth time 2026-12-10 (external review of 19's sixth revisit): a retry at the same
commit that removed the mark and then lost the operation lock before its build reported nothing,
so the run didn't reload and the plugin stayed held back by the old config load's state until
some other reload. Removing the mark is now noted as a change the moment `update_submodules`
succeeds, before the build that follows (see 19, invariant 4), so an error raised after it still
reports the plugin as updated or restored and the run reloads. A `.git` that can be searched but
not listed (mode 300) now counts as a git directory: its HEAD is probed first (see 19).

Revisited a fifth time 2026-12-10 (external review 10): two ways the mark was removed when it
shouldn't have been. A run that lost the operation lock removed the mark in its cleanup, though
by then it could be the new owner's, written before that owner moved HEAD and failed its
submodule clone; the plugin then loaded with HEAD moved and submodules missing. And an ordinary
checkout that git failed after it wrote the index and files (a stale ref lock) was treated as a
refusal: the mark went, the run reported no change, and the next load used the new files with
HEAD behind. Now no mark or record is removed after the lock is lost (19, invariant 3); an ordinary
checkout records its target before Git can write files. A failed real checkout retains the
marker and reports the change. A plain retry finishes when the index and tracked files match
the target and no files from an abandoned target remain untracked (19, crash points).
`tests/checkout_hold_spec.lua` and `tests/checkout_recovery_spec.lua` cover these cases.

**Trade-offs:** A plugin whose `.git` is a `gitdir:` file (a linked worktree, a separate git
dir) gets no mark, so a retry there doesn't finish its submodules and the plugin isn't held
back; the mark and the discard record are looked up only in a `.git` directory, so a lookup
under such a file finds none rather than an error (see 19). A managed plugin whose `.git`
can't be searched, or whose HEAD can't be read, is held back, as when its mark can't be read;
one that can be searched but not listed is not. A run that dies after
writing the mark holds the plugin back even if HEAD never moved, until an update or restore
removes it (which then rebuilds the plugin). A pinned plugin that is held back this way is fixed
by Restore, since Update skips pinned plugins.

**Revisit if:** Users find the extra rebuild after a submodule retry costly, or want a held-back
plugin's dependents held back too.

## 22. Lock removal claims the lock's generation first

**Status:** Superseded by 25

**Goal:** Fix the two interleavings the review reproduced against 14: a stale-lock takeover must
never displace a live owner's lock, with any number of contenders, and release must never remove
another process's lock. Keep 14's other promises: a crash leaves a lock that expires, and
older-format locks still work.

**Constraints:** As in 14. Operations run in separate processes (actions, detached background
runs, `rex do` scripts). The only atomic primitives are `mkdir` (create, failing if anything is
there) and `rename` (which Rex's Lua refuses over an existing directory).

**What makes it hard:** every operation on `.lock` acts on whatever is at that path at that
moment. Checking first and then renaming or deleting can always hit a lock that replaced the one
checked (an ABA problem), and putting a wrongly moved lock back can't be made atomic.

**Options considered:**
- Keep rename-aside-and-put-back, narrowing the window. Rejected: the reproduced cases stay
  possible.
- Rewrite `started` in place to transfer ownership. Rejected: the old owner's writes (release,
  heartbeat) can land in the new owner's lock.
- Numbered lock directories (`.lock.<n>`), highest wins. Rejected: every check needs a directory
  listing, and older versions only know `.lock`.
- **Claim the generation before removing it.** Whoever removes a lock (its owner releasing it, or a
  contender taking a stale one over) first creates `.lock/reap-<token>-<n>` with `mkdir`. The
  token makes the claim specific to one lock generation.

**Decision:**
- *Creating:* the acquirer builds `<root>/.lock-new-<token>/started` and renames that directory
  to `.lock`, so a lock this version creates has its token from the moment it exists (no
  "missing `started`" window). Rex's rename fails if `.lock` exists; under plain Lua, which would
  replace an empty directory, the acquirer checks for `.lock` first.
- *Claiming:* `mkdir .lock/reap-<id>-1`, where `<id>` is the token (`t<time>` for a token-less
  lock, `none` without `started`). Then `started` is read again: if it is the content that was
  judged, the claim is in that generation, and only its holder may remove it. Otherwise that
  generation is gone (tokens are never reused, so it can't come back) and the claim landed in a
  newer lock; it is removed again with `rmdir` and nothing else is touched. A claim that already
  exists means someone else is removing that generation: a contender reports the lock busy.
- *Taking over:* after claiming, the contender reads the lock again and withdraws its claim if the
  owner has written a heartbeat since. Otherwise it renames `.lock` to `.lock-dead-<token>` and
  deletes that, then acquires as usual (a third process may win that; it is then reported busy).
- *Releasing:* the owner claims its own generation the same way, then renames it aside and
  deletes it. If its lock is gone or replaced, it logs and leaves the other lock alone. If a
  contender holds a claim on it, the owner waits (up to 2 seconds) for the contender to find it
  live and withdraw.
- *Heartbeat:* while it holds the lock, the owner writes `.lock/beat-<token>` (temp file, then
  rename) at most every 30 seconds, before each git command, after each parallel git job, and
  around each build. A lock is
  stale only when the later of `started` and the heartbeat is older than the threshold. The file
  is named for the token, so a heartbeat from an owner whose lock was taken over lands harmlessly
  in the new lock; the owner logs that it lost the lock.
- *Crashed claimants:* a claim older than `Oplock.CLAIM_GRACE` (60 s, by `find -mmin`) is
  superseded by level `n+1`, up to 5 levels.
- Leftover `.lock-new-*` and `.lock-dead-*` directories are removed by the staging sweep at the
  start of install and update (which runs while holding the lock).

**Trade-offs and accepted residual windows:**
- *Lease expiry.* An owner that does nothing for the whole stale threshold (more than 600 s
  without a heartbeat: suspended, or stuck in a command with no timeout) is taken over while it
  may still be running. Its heartbeat then reports the loss, and its release leaves the new lock
  alone, but its operation can overlap the next one. Every git command has a timeout below a
  third of the threshold, so a running operation heartbeats well within it.
- *Frozen claimant.* A process that stalls for more than `CLAIM_GRACE` between claiming and
  renaming (suspended, not crashed) can be superseded by a higher-level claim, and both may then
  act. Claims are held for a few file operations, so this needs the process to be stopped at
  exactly that point.
- *Older versions.* A lock without `started` (only older versions create one) is identified only
  by "no `started`", so a claim on one could land in another older-version lock created that
  instant. Older versions still running alongside a new one keep their own races (14), and their
  release removes any lock. A crash during an older version's acquire blocks for `GRACE`.
- A crash while holding a claim blocks takeover of that lock for `CLAIM_GRACE` more seconds.

**Revisit if:** Rex's Lua gains `flock` or an atomic no-replace rename, or an operation step
legitimately runs longer than the stale threshold without a heartbeat (a long build: add a
heartbeat around it or a build timeout).

**Superseded (2026-12-10, third review):** the review reproduced the "frozen claimant" window
above with only this implementation (a superseded claimant resumed, renamed the replacement lock
away, and a third caller acquired the vacant path while the replacement's owner still ran), and
showed that five expired claim levels left the lock busy for good with no way to recover. Both
come from judging liveness by time. 25 replaces the directory lock with an OS file lock held by
a helper process for the operation's lifetime; none of the claims, heartbeats, or staleness
rules above remain.

## 23. Each background run has its own status file

**Status:** Active (2026-12-10)

**Goal:** **Plugins: Last Background Run** shows the latest run, and each run's reload outcome is
recorded without a race, even when the reload starts the next run.

**What we had:** One file, `jobs/last.json`, held the status of whichever run wrote last. Job.start
wrote "started" after launching the run, the run rewrote it as it went, and after its config reload
it rewrote it again only "if the file's `id` is still ours", a read and a write with a gap between
them. The review reproduced a newer run publishing in that gap and being overwritten. A run killed
during the reload call left a record saying it finished successfully.

**Options considered:**
- Make the check and the write atomic. Not possible with files alone (no compare-and-swap).
- **Per-run status files, plus a pointer to the latest run.**

**Decision:**
- Each run's status lives in `jobs/runs/<id>.json`, written only by that run (and by Job.start just
  before it launches the run). `jobs/last.json` is now only a pointer, `{"id": "<id>"}`, written
  once when a run starts. Job.start picks the id, writes the run's "started" status and the
  pointer *before* launching it, and passes `job=<id>` to `bin/clutch.lua`; a run started by hand
  makes up its own id and publishes itself. A newer run therefore always publishes after an older
  one started, and no run ever writes another run's file.
- Before reloading, a run records `state = "reloading"`; it becomes `finished` with the outcome once
  the reload call returns. Last Background Run shows a reloading run as "reload pending" and, if it
  stays that way, says the run was probably interrupted. It no longer reports such a run as a
  finished success.
- A run that fails to start, or whose config can't be loaded, records that as a failed run.
- Job.start and hand-started runs prune `jobs/runs/` to the newest 20 files (by the time at the
  start of the id), never removing the latest run's.
- An explicit ID on `clutch_job` only reads that run's status and exit record.
  Read the exit first so a poll cannot pair an old status with a newer exit.
  Keep operation and reload results distinct, and require the launcher's exit
  to confirm background success. Return only selected fields. Review contents,
  tokens, log paths and arbitrary diagnostics stay out of the polling API.
- An old-format `last.json` (a full status, from an earlier version) is still shown as is.

**Trade-offs:**
- If two runs start in the same instant, the pointer names whichever published last, which may
  not be the one that started last. Both still have their own complete records.
- A run started by hand while a background run is going takes over Last Background Run, as before.
- A run killed during its reload shows "reload pending" until the next run; we can't tell a slow
  reload from a dead process without a heartbeat.
- Pruning by count keeps 20 records however old.

**Revisit if:** Users want a history view of past runs, or Rex adds a notification call for
scripts.

**Revisited (2026-12-10, third review):** per-run files were only isolated if ids were unique, and
ids were `<time>-<math.random>`. Stock LuaJIT doesn't seed `math.random`, so two processes
starting in the same second drew the same id and wrote each other's status; logs were shared per
command (`jobs/<cmd>.log`) anyway. Each run now reserves `jobs/runs/<id>/` with `mkdir` (which
fails if it exists, so a colliding id is retried with the next one) and keeps both its status
(`status.json`) and, for background runs, its log (`output.log`) in it. Job.start reserves the
directory before launching; a run started by hand reserves its own. Pruning removes whole run
directories. Status files of earlier versions (`runs/<id>.json`) are still read and pruned.

The same review found that a run whose `rex do` exited before `Script.main` ran (the server
went away between launch and connection) stayed "started" forever: Job.start only handled a
failure to spawn the shell. The detached shell no longer `exec`s `rex do`; it waits for it and
writes its exit status to `jobs/runs/<id>/exit`. That comes after the run's last status write,
so a reader that finds it knows the status is final: a run still "started" is shown as failed
("exited before it reported in"), and one still "running" or "reloading" as having ended without
recording its result. A run that is still "started" after `Job.CONFIRM_SECONDS` (60) with no exit
record (the shell itself died) is shown as "not confirmed". This also narrows the "reload
pending" trade-off above: a run killed during its reload now shows its exit code.

**Revisited (2026-12-10, fourth review):** pruning counted every run directory against the 20,
protecting only the latest run and the caller's, so 20 newer starts removed the log and exit
record of an older run that was still going (a long `check`). The retention count now applies
only to final runs: finished, with an exit record from the launcher, or an earlier version's
status file. A run that isn't final is never counted and is removed only once abandoned: a
reservation with no status after `CONFIRM_SECONDS` (60), or a run that hasn't finished after
`ABANDON_SECONDS` (one day; its process died without its launcher recording an exit). Trade-off:
up to 20 finished runs plus any number of unfinished ones younger than a day are kept.

The same review found that a run started by hand reserved its id before it loaded the config
that names `state_dir`, so with an unwritable default directory it ran unrecorded, and with two
writable ones its reservation and its status could land in different directories (defeating
the collision protection). A run started by hand now reserves its id after the config load. A
background run is told the directory its launcher reserved it in (`job_state=`) and records
itself there for the whole run (`Job.pin`), including a failed config load.

**Revisited (2026-12-10, fifth review):** a background run that starts another one (pinned to
directory A, its loaded config naming B) reserved the child's id in A but passed `job_state=B`,
splitting the child's reservation and status across directories again. `Job.start` now passes
the directory the reservation was made in (`Job.state_dir()`: the pinned one, else the config's).

The same review found that pruning removed a run that hadn't finished after `ABANDON_SECONDS`
by age alone: a laptop asleep across that day, with a newer run owning the pointer, lost a live
run's status and open log. Age is now only a precondition. Each run records the pid of the
process it runs in, `jobs/runs/<id>/pid`: the launcher shell runs `rex do` in the background,
writes `$!`, and `wait`s for it (so it still records the exit status); a run started by hand
inside Rex writes its `rex do` process's pid (`$PPID` of a command it starts, one process). An
unfinished run older than a day is removed only when its pid is recorded and there is positive
evidence that no such process exists (`Job.alive`, one `/bin/sh` per such run per prune). A run
with no pid (an earlier version's, a launcher that died before writing it, a hand-started run
outside Rex) is never removed while unfinished. The 60-second policy for a reservation that never
recorded a status is unchanged.

Review 6 found that the evidence was too weak: `Job.alive` took `ps -p PID` exiting 1 with
nothing on stdout as proof of death, and BusyBox's `ps` (Alpine) rejects `-p` exactly that way,
with the complaint on stderr, so every day-old unfinished run there was pruned while it ran.
Options: require stdout and stderr both empty with exit 1 (still trusts a `ps` that silently
lists nothing for any pid); probe that the same `ps -p` finds a process known to be alive before
trusting a negative; check `/proc/PID` on Linux. Decision: both of the last two, in one shell
script. Where `/proc` lists the shell itself (any Linux with procfs mounted, BusyBox included),
`/proc/PID` decides and `ps` isn't run. Elsewhere (macOS) `ps -p "$$" -o pid=` must print the
shell's own pid; only then does `ps -p PID` exiting 1 with no output at all, stderr included,
count as gone. A `ps` that's missing, rejects the options, warns, times out, or fails the probe
leaves the run alive. Tested with fake `ps` programs in the suite (procfs pointed away so Linux
takes the `ps` path) and in an Alpine container with BusyBox `ps`.
Trade-offs: a reused pid, or a `ps` that can't be trusted (BusyBox without procfs), makes a dead
run look alive, which only delays pruning; on Linux a thread id also passes `/proc/PID`, and
`hidepid` hides other users' processes (the recorded pid is the user's own `rex do`, so it stays
visible). Unfinished runs with no pid accumulate until removed by hand (they are a few small
files each).
The launcher's `rex do` now runs as a background job of its shell, so it ignores SIGINT (POSIX
shells do that for asynchronous commands without job control); nothing sends it one, since the
run is detached.

## 24. `strict_lockfile` rechecks a plugin's checkout before reading new modules

**Status:** Active (2026-12-10). Extended to metadata on 2026-12-15. Corrected coroutine
detection in [#92](https://github.com/kevinswiber/clutch.rex/issues/92).

**Goal:** Under `security.strict_lockfile`, no module is read from a checkout that differs from
the locked commit, including modules an already-loaded plugin first requires later, and modules
read when a plugin is lazy-loaded after the config load.

**What we found:** Loading a plugin (startup, `clutch.load`, or a lazy `require()`) ran the full
check once. After that, `package_loader` read any further module of an active plugin without
looking at the checkout, so a checkout that drifted after the plugin loaded was trusted. And
`Git.info` reported a failed `git status` as `dirty = false`, so a tree git couldn't read passed
as clean.

A later review found three more gaps. The full check ran `git status --untracked-files=no`, so an
untracked or ignored module planted in the checkout loaded. A `require()` that lazy-loaded a
plugin after the config load got only that full check for the module it asked for, and the
modules the plugin read while loading skipped the per-file check because the plugin was still
"loading". And "the config load is over" meant `clutch.setup()` had returned, so a `require()`
later in the user's config already paid for a git process per module inside the five seconds.

A third review found that the per-file check (then `git ls-files`) compared the file with the
index, not the locked commit, so an edit staged after the plugin's full check passed. A tracked
symlink passed as its unchanged link entry while `loadfile` read its target. And the file was
opened again after the check, so a change in between ran unchecked.

**Options considered:**
- The full check (two git processes, about 23 ms inside Rex) on every fresh module read.
  Rejected: a plugin requiring ten modules during startup would add a quarter second to a config
  load capped at five.
- Cache the full check per plugin until "the checkout changes". Only HEAD can be read without a
  process; edits to the working tree can't be detected without asking git.
- **HEAD on every fresh read, plus git for that one file once the config load is over.**

For "the config load is over", Rex offers no ready event (decision 3), and action, key, and event
callbacks are the user's own as often as clutch.rex's, so wrapping clutch.rex's callbacks would
miss most of them. What Rex does guarantee: it runs the config file as a chunk, stops it after
five seconds, and later calls callbacks from its own loop (`<rex body loop>`), with that chunk no
longer on the Lua stack (checked with a scratch server). **A read counts as part of the config load
exactly when the config file's main chunk is on the call stack.**

**Decision:** The full check reads HEAD from `.git` (no process) and runs two git processes:
`git status --porcelain --untracked-files=no` (any modified tracked file) and
`git status --porcelain --untracked-files=all --ignored -- ':(glob,icase)**/*.lua'` (untracked
or ignored `.lua` files Git reports in this repository). It replaced
`Git.info`, which ran `git log` and the first status, so the process count is unchanged. It
records the commit it verified.

Before it parses the spec, `setup()` calls `Loader.record_config_chunk()`. On the main thread
outside a `rex do` script, it records the outermost Lua function if it is a file chunk
(`what == "main"`, source ending in `.lua`). `Loader.in_config_load()` looks for that function
on the current stack.

Every fresh read of a module or `plugin/*.lua` file from a plugin compares HEAD with the verified
commit; a mismatch rejects the plugin. Outside the config load, the read is also checked against
the verified commit itself, not the index: the file's path must be a regular file in that commit's
tree (mode `100644` or `100755`, from one `git ls-tree -r -z --full-tree <commit>` per plugin and
commit, kept since a commit's tree never changes), and the file, read once, must equal that blob
(`git cat-file blob <oid>`, one process per file). The loader then compiles those same bytes
(`loadstring`, named the way `loadfile` names the file, so errors and tracebacks are unchanged)
without reopening the file for execution. Rex can read it separately for hashing (decision 32).
The bytes go in unchanged: LuaJIT treats the start of a file and
of a string alike, and GopherLua skips nothing in either. (A fifth review found Lua 5.4 loading a
module with a UTF-8 BOM or a `#!` line through `loadfile` and refusing the same bytes, so the loader
first dropped what PUC Lua's `loadfile` skips. Decision 45 removed that step with Lua 5.4.) That refuses modified files whether or not the edit is staged,
untracked and ignored files, files reached through a directory link (tracked or not, since the
tree lists no path through it), tracked symlinks (mode `120000`), and edits hidden by
assume-unchanged or skip-worktree; and a change after the check never runs. A file that differs
from its locked blob is refused rather than replaced with the locked bytes, so the drift shows up
as an error. The per-file check applies to the module that starts a lazy activation, to every
module and `plugin/*.lua` file the plugin reads while it loads, and to later reads. Inside the
config chunk, including a `require()` after `clutch.setup()` returns, reads compare HEAD and
check the path (decision 49). A failed `git status`, `git ls-tree`, or `git cat-file`
rejects the plugin.

Options for the bytes: `git cat-file blob` alone (one process) would also catch a tracked symlink
in practice, since the link's blob is its target path, but it can't see the mode; `git ls-tree`
plus `git hash-object` on the file would reopen it; `git archive` gives mode and bytes in one
process but applies `export-subst` and smudge filters. Listing the tree once per plugin keeps the
per-file cost at one process.

A third review found that a `rex do` script that calls `setup()` recorded its own main chunk, so
the rest of the script got the config-load policy. Rex gives a `rex do` script
`rex.args`, `rex.after`, `rex.every`, `rex.sleep`, `rex.stop`, and `rex.wait`; neither
`rex config check` nor a server's own config load has them (checked on a scratch server). The
other candidate, `rex.call`, gives a different error in each kind of config load and adds a
warning to the `rex config check` report. `bin/clutch.lua` runs under `rex do`, so its reads all
get the per-file check. Outside Rex (the tests under LuaJIT) the outermost file counts
as the config. (2026-12-21: since Rex 1.1.0-preview.2 a config load has `rex.after` and
`rex.sleep` too, and the new `rex.lock`, `rex.time` and `rex.time_left`. `rex.args` is still nil
there, and it is all that `in_rex_script` asks for. A check for one of the functions would now
take a config load for a script.)

**Coroutines (#92).** On scratch servers running Rex 1.0.1 and 1.1.0-preview.1, an action
calling `setup()` directly had `<rex body loop>` as its outermost source. The `.lua` suffix
check already excluded it. In a coroutine started by either the action or the config, GopherLua
reported the entry function as `what = "main"` with a `.lua` source. That made `setup()`
record it and skip the per-file check on the same stack, even after startup.
Before treating the frame as a config load we now check `coroutine.running()`. On the main
thread Rex and LuaJIT return nil, and Lua 5.4 returns the thread and true. A thread without
that true result leaves `Loader._config_chunk` empty. On both servers only the direct
config call qualified, on initial load and on `rex config reload`. What feeds Rex's config
hash (decision 32) never authorizes skipping a file or origin check.

A coroutine has its own stack, so a read from a coroutine that the config load runs counts as after
the config load and gets the per-file check: more git inside the five seconds, never less
checking. Considered and rejected: replacing `coroutine.resume` and `coroutine.wrap` with versions
that mark a coroutine while code in the config load resumes it (briefly implemented, then
removed). It changes those functions for every plugin and for the user's own config in that Lua
state (error re-raising, Lua 5.4's closing of a failed coroutine), a plugin manager rewriting a
standard library table looks alarming in a security review, and all it buys is speed in a rare
case: a strict plugin's module first read from a coroutine during the config load. clutch.rex
assigns to no field of `coroutine` or any other library table, and a test checks that `setup()`
leaves `coroutine.resume`, `coroutine.wrap`, and `coroutine.create` as they were. No signal that
doesn't touch shared state was found: Rex gives a config load and a later action the same `rex`
fields (checked on a scratch server), and a coroutine doesn't know what resumed it. (Rex also
can't resume a coroutine made during the config load after the load ends: it fails with "context
canceled".) The tests run reads "after the config load" in a coroutine under both runtimes;
tests that only need "after the config load" run as `rex do` scripts.

**Measured (inside Rex, macOS):** reading HEAD from files about 0.08 ms; the stack walk about
0.008 ms at a depth of 25 frames. Full check on a 30-file plugin: about 23 ms before and after
this change. On a repo with 2,000 tracked files and 20,000 untracked plus 20,000 ignored files:
about 24 ms before, 49 ms after (the `.lua` scan walks untracked and ignored directories).
`git ls-files` per file: about 10 to 12 ms. With the locked bytes instead (third review), ten
modules read after the config load from a small plugin: about 13.4 ms each including the one
`git ls-tree`, against 12.1 ms each with `git ls-files`; `git cat-file blob` alone is about
12.5 ms; `git ls-tree -r` on a 2,000-file commit about 15 ms plus under 1 ms to parse it.

**Trade-offs:** During the config load (at most five seconds), an edit to a tracked file that
leaves HEAD alone, or a new untracked or ignored module, made after a plugin's full check is not
caught for modules first read in that window. An untracked link to a directory (its name doesn't
end in `.lua`) passes the full check, so a module read through it during the config load isn't
caught either, nor is a module that is a tracked symlink to a file the full check doesn't look at
(outside the checkout, or not named `.lua`); after the config load the per-file check refuses all
of these. A plugin with untracked or ignored
`.lua` files of its own (generated files, a test cache) is refused under `strict_lockfile`; non-Lua
files are allowed, with the separate metadata check below. The full check trusts the index: `git status` skips entries marked
assume-unchanged or skip-worktree, so an edit hidden that way passes it (the per-file check
compares bytes, so it refuses the edit); whoever can change `.git` (objects, refs) can make the
locked commit say anything, and no check here covers that. After the config load, a module must be
byte-for-byte its blob: a plugin whose checkout converts line endings or runs a smudge filter
(`.gitattributes` `eol=crlf`, `filter=`), a module reached through a symlink the plugin tracks,
and a path that differs only in case from the one in the commit (on a case-insensitive file
system) are refused. The first module read after the config load costs two git processes
(`ls-tree` and `cat-file`) and each later one one, and a lazy activation then costs the full check
plus those. Telling a config load from a script rests on `rex.args`, which Rex doesn't document as
a signal; if a config load ever gets it, reads there get the per-file check (slower, not less
safe). A callback that runs a file with `dofile()` while its own Lua frames sit below it doesn't
record that file. If Rex ever calls a file directly on the main thread with no Lua frames
below it, a `setup()` there would count as a config load until it returns. A strict plugin's
module first read from a coroutine during config load costs the per-file git processes,
about 12 ms each, against the five-second limit. A plugin that lazy-loads many modules
that way could make the load noticeably slower.

**Metadata (2026-12-15, #47).** Both the config and the management worker
parse plugin metadata before startup. The worker stops there. Checking only
in the loader allowed unverified defaults, dependencies and hook paths into
the resolved spec, including for plugins that might never load.

With strict checks enabled, consult the pin and HEAD before selecting metadata.
Use a literal, path-limited tree listing even if nothing is visible on disk.
For a candidate, check the working tree and compare the actual bytes against
a regular blob in the locked commit, including for names outside `*.lua`.
Run only those bytes in the existing metadata environment. The extra read for
older Rex hashes still supplies no executable chunk (decision 32).
Module loading keeps its own checks because the checkout can change later.

This costs a local tree lookup per installed managed plugin and the two status
checks and a blob lookup for a selected file. Git verification runs with lazy
fetching and transports disabled. Missing objects require repair outside config
load. A verified Lua chunk can still do unbounded computation. Local checkouts
and the plugin's runtime privileges remain separate trust decisions.

Before removal and pin pruning, check the selected paths, bytes and strict
pins again under the operation lock. This includes the absence of metadata.
A worker reads its spec before acquiring that lock. Keeping the selected bytes
until reload avoids another digest computation on the config-load path.

A repair can restore a shell path that was missing from the worker's spec.
Recheck the repaired supplier in a separate spec and take only its shell
declarations. While verification fails, only previously active approvals can
supply missing paths for the normal digest and snapshot checks. This does
not apply to new approvals or to automatic updates via `shell = true`.

When discovery is incomplete, pause removal and retain unclaimed pins across
lockfile rewrites. A write attempt can make this run's spec stale even if the
operation fails. A fresh parse can clear the pause. Case-only renames can
still transfer an identical pin to a newly confirmed spelling (decision 30).
Clutch checks for metadata on newly discovered helpers without evaluating
more Lua or expanding the install set again. If it finds any, the user must
declare the helper before cleaning. This can keep unrelated stale directories
and pins longer. Losing a checkout with local edits would cost much more.

**Revisit if:** Rex exposes file metadata (mtime) to Lua, which would let the working tree check be
cached until something changes; Rex adds a "config loaded" event or a way to tell callback context
from config load (which would replace the stack walk and cover coroutines); `rex do`
scripts stop getting `rex.args`; or users report the per-module cost after startup.
Also revisit if Rex runs the config on another thread at startup or on reload.
Check both paths with `tests/config_hash_spec.lua` and the strict read tests.

## 25. The operation lock is an OS file lock held by a helper process

**Status:** Active (2026-12-10)

**Goal:** Exactly one operation changes the plugin root at a time, with no window in which a
live operation's lock can be taken from it, and a crashed operation's lock is free at once
without anyone having to clean up after it. Replaces 22 (and the directory lock of 4 and 14).

**What we had:** 22's directory lock with per-generation removal claims. The third review
reproduced two failures with only that code: a claimant stalled past `CLAIM_GRACE` was
superseded, then resumed and renamed the replacement lock away, and a third caller acquired the
vacant path while the replacement's owner was still running; and five expired claim levels left
the lock "busy" forever. Both follow from inferring liveness from timestamps: any time limit can
be outlived by a process that is suspended rather than dead.

**Constraints:** Lua has no `flock`. Operations run in separate processes (actions, detached
`rex do` scripts, terminal scripts). Rex stops the commands an action, handler, timer, or script
started when it finishes, and kills an action after 30 seconds. Code must run under GopherLua
and LuaJIT.

**Options considered:**
- More rename choreography (fencing claimants, unbounded claim levels). Rejected: every variant
  still infers liveness from time, so a suspended process always has a window.
- `shlock(1)` (macOS). Rejected: a PID file, so liveness is again a guess (PID reuse).
- One tool for every platform. Rejected: `flock(1)` isn't on stock macOS, `lockf(1)` isn't on
  Linux, and `perl` is missing from minimal Linux images (where BusyBox's `flock` applet is).
- **A helper process that takes an exclusive `flock(2)` lock on `<root>/.oplock` and holds it
  until its standard input closes: `flock(1)` (util-linux, or the BusyBox applet) if installed,
  else `lockf -k` (stock macOS and BSD), else `perl`.** All three take `flock(2)` locks (macOS
  `lockf` opens with `O_EXLOCK`; Perl's `flock` is `flock(2)` where it exists), so a process using
  one excludes a process using another; `tests/oplock_helpers_spec.lua` checks every installed
  pair. (First version, before review: `perl` only. Added the others so `perl` isn't required.)

**Decision:**
- `Oplock.acquire` starts the helper through `Process.hold`: inside Rex, `rex.exec.start` with
  `stdin = true` (the first output line arrives through the `stdout` callback while `h:wait(0.01)`
  polls); under LuaJIT, `io.popen(..., "w")` with the helper's output sent through a
  FIFO, so the first line is read with a blocking read. Plain Lua can't mark the pipe
  close-on-exec, so a child the owner starts later (`os.execute`) inherits its write end and
  kept the helper, and the lock, after the owner exited (fourth review); and the FIFO open and
  read ignored the timeout. The fourth-review fix killed the helper's process tree (from a `ps`
  snapshot) once the owner's PID stopped answering `kill -0`. The fifth review found that a
  normal release still blocked for as long as such a child lived (the watchdog acted only on the
  owner's exit), and that killing PIDs from a snapshot can't be sure they still name the same
  processes. Now:
  - The wrapper that runs the helper (exec'd from the shell `io.popen` starts, so its parent is
    the owner; `dash`, Debian and Ubuntu's `/bin/sh`, otherwise forks it and waits, and that
    shell outlived the owner, so on Linux the watchdog never fired) gives the helper its own
    input: a second FIFO in a private directory whose only writer is the wrapper. A `cat` of the
    wrapper's own reads the owner's pipe. When that `cat` ends, the wrapper closes the FIFO, and
    the helper and everything under it read end of file and exit by themselves.
  - The `cat` ends at end of file on the owner's pipe (a release, or the owner exited with no
    child holding the pipe), or when a watchdog stops it: once a second it checks for a
    `release` file the owner creates before closing the pipe, and whether the wrapper was
    reparented (the owner is gone; unlike the owner's PID, this can't be fooled by PID reuse).
    So a release returns within about a second even while a child holds the pipe.
  - Nothing is killed from a snapshot. The wrapper signals only its own children (the `cat`,
    the watchdog, and a helper that still runs some time after its input closed), each
    right after `ps` shows it is still the wrapper's child. A PID can't be reused before its
    parent reaps it, and the wrapper reaps only its own children, so the remaining window is the
    microseconds between that check and the signal, and only after the child exited and was
    reaped in them.
  - A helper that said `ok` gets five seconds to exit, as it does inside Rex, and one that never
    did gets no more than one. It was half a second for both until 2026-12-15. A holder slower
    than that outlived the helper above it, so the release returned with the lock still held
    (reproduced by stopping the holder; most likely what failed `oplock_spec` on a macOS runner).
  A timer independent of the wrapper writes `timeout` into the FIFO the answer is read from
  after the timeout, so a lost wrapper or a helper that never answers can't block the caller;
  such a hold is then ended the same way (a helper that ignores end of file is killed, as
  above). The FIFOs' directory lives until the hold ends (the wrapper removes it); its name is
  parsed whole, so a `TMPDIR` with spaces works. The acquisition is
  acknowledged only after both the helper's `ok` and the wrapper's report that the watchdog runs.
  The sixth review found that this handshake could lose both answers: the wrapper and the timer
  opened the answer FIFO read/write and the reader opened it read-only afterwards, so a writer
  that wrote and closed before the reader opened had its bytes dropped (a FIFO keeps data only
  while some descriptor is open). A reader 250 ms late turned `busy` into a timeout; one later
  than the deadline blocked in its open for good. Options were writers that open write-only
  (blocking until a reader exists, which leaves a writer blocked forever if the owner dies before
  it reads), answers in regular files with the FIFO only as a wake-up (the wake-up has the same
  loss), or a process that keeps the FIFO open until the reader confirms (one more process, and
  its own bound). Chosen: the reader opens the FIFO first, read/write (`io.open(..., "r+")`,
  which never blocks on Linux or macOS), right after the setup and before starting the wrapper,
  and keeps it open until it has its answer. Every later write then stays in the FIFO until
  read, however late the read is, and the reader never blocks in an open. The reader is a writer
  too, so it never sees end of file; every outcome is a line: the helper's output comes through
  a relay as `out <line>` followed by `eof` when it ends, the wrapper writes `watching <pid>`,
  the timer `timeout`. The timer is armed only after the reader's open, by a second short
  shell that opens the FIFO itself (a failed open is reported, and the hold fails at once) and
  leaves a background copy of that descriptor to write `timeout` at the deadline. The timer
  touches no path after that open. (First version, sixth review: the setup started the timer
  before the reader opened, so the timer created a `fired` marker before writing `timeout` and
  the reader checked for it. The seventh review made the directory read-only after the setup:
  the marker couldn't be created, the timer's shell stopped there without writing `timeout`, and
  a hold with a silent helper blocked past its deadline.) Interleavings, with the reader's open
  first: an answer before the read is kept; a timeout before the read is kept (the reader held
  the FIFO when it was written); with both, they are read in the order written; with neither,
  the timer's line arrives at the deadline, and nothing between arming and that write can fail
  short of the timer being killed. If the owner dies after starting the wrapper, before or
  while it reads, the wrapper sees the owner's pipe close (or its own reparenting) and ends the
  hold, removing the directory; the timer's later write goes into its own descriptor and it
  exits. If the wrapper can't make its FIFOs (the directory turned read-only first) it writes
  `eof` and the hold fails at once as "exited without output". A non-`ok` line is the helper's
  final answer: no holder is returned for it even if the wrapper's report was read first.
  Left open: an owner killed between the setup and starting the wrapper (three steps with no
  wait between them: the reader's open, arming the timer, `io.popen`) leaves the FIFO directory
  in `TMPDIR`, since only the wrapper and the owner remove it; a timer armed by then exits at
  its deadline. Having the timer remove the directory was rejected: it would act on a path after
  the hold, and `mktemp` may by then have handed the same name to another hold. The timer
  outlives a finished hold by up to the timeout (10 s), sleeping; its PID is printed but it
  isn't killed, since once it exits init reaps it and the PID may name another process. And the
  wrapper and its children inherit the reader's descriptor on the FIFO (Lua
  can't set close-on-exec); none of them uses it. The helper retries a non-blocking lock
  for 50 ms (to ride over a `held()` probe), prints `busy` and exits 75 if it can't, or writes
  `<id> <pid>` into `.oplock` and prints `ok <pid>`.
- The helper is found once per process by opening `flock`, `lockf`, and `perl` in the usual
  `bin` directories (no process started) and cached; `Oplock.set_helpers` overrides the order
  for tests. `flock` and `lockf` run under a small `/bin/sh` loop: `flock -n` or `lockf -k -s -t 0`
  runs a command that truncates `.oplock` in place, writes `<id> <pid>`, prints `ok <pid>`, and
  becomes `cat` reading standard input. The loop tells "busy" from other failures by exit status
  (1 for `flock -n`, util-linux and BusyBox alike; 75, `EX_TEMPFAIL`, for `lockf -t 0`), after
  `: >> .oplock` has checked the file can be opened, so an unopenable file is an error, not
  "busy". `lockf` always gets `-k`; without it `lockf` deletes the file. When the shell exits,
  the process that started it closes the pipe, `cat` sees end of file, and the lock goes.
- The lock is released when the helper exits: `Oplock.release` closes its standard input. If
  the Lua side dies, or Rex stops the action or script that started the helper, the kernel drops
  the lock with the helper. Nothing goes stale, nothing is taken over, nothing needs sweeping.
  `.oplock` is never deleted or renamed (deleting a lock file is the classic `flock` race).
- `Oplock.held` probes in a short-lived process with the same tool: `flock -n -s` or Perl's
  `LOCK_SH | LOCK_NB` (shared, so probes never block each other), or `lockf -k -s -t 0`, which has
  no shared mode and so takes and drops the exclusive lock at once (an acquirer that collides
  with it retries). It reports the holder's age from `.oplock`. It has three answers: free only
  when there is no file or a probe got the lock, held only when the tool said so, and nil with a
  reason for everything else (the file can't be read, the probe didn't start, timed out or
  failed). That used to count as free, so a background run was started that could only fail.
  `Job.start` now says it couldn't tell and reserves nothing, and a config load starts nothing
  and tries again at the next one. An
  unreadable file isn't probed at all: BusyBox's `flock` exits 1 for it, as for a held lock.
  When the native helper can't tell, the system's probe is asked. The cost is that a
  background Check for Updates, which needs no lock, doesn't start either until the file can be
  read again. Nothing that needs the lock would work until then: `ensure()` reads the file.
- Fencing: the lock can still be lost if the helper is killed from outside or `.oplock` is
  replaced. `Oplock.ensure()` checks that the helper still runs (inside Rex, where that is free)
  and that `.oplock` still names our `<id> <pid>`; if not, it raises an error beginning
  "clutch.rex lost the operation lock", which aborts the operation. It is called before every
  git command, before each parallel git job, before a build, in the staging sweep, before
  promote, the self-update swap, removing a checkout in clean, and writing the lockfile, build
  records, the shell trust store, snapshots, and loaders, and when an operation re-enters a lock
  it holds. A new holder writes `.oplock` before it does anything else, so once another process
  can change anything, the old owner's next `ensure()` fails.
  A step that changes several paths fences each one at its mutation site, not once before it
  enumerates them (fourth review): pruning shell snapshots, the staging sweep, self-update
  recovery (each removal and the rename back), clean, and promote's removal of an old install
  marker. A former owner that paused between publishing loaders and pruning would otherwise
  delete snapshots a new owner's loaders source. The self-update swap too (fifth review):
  `Fs.swap_dir` takes `Oplock.ensure` as a guard and calls it before moving the live checkout
  aside, before moving the staged one in, before renaming the backup back after a failed move,
  and before removing the backup. A former owner stopped by it leaves the backup where it is,
  for the current owner's `Me.recover`.
- Re-entrancy is kept (`sync` holds the lock across install, clean, update), but it belongs to
  the `with_lock` call that took the lock, not to the Lua state (fourth review). Rex stops an
  action at 30 seconds without unwinding its Lua stack, so `with_lock` never released; the
  state kept a positive depth and a dead helper, and every later action in it re-entered that
  hold and failed with "lost the operation lock" until the config was reloaded. Now a hold
  records the function `with_lock` runs the operation in, and code re-enters the hold only
  while that function is on its stack (the same stack walk as decision 24's config-load test).
  The next independent acquisition finds a hold that isn't on its stack: if its helper still
  runs and still holds the lock, that operation is still going (another coroutine) and the
  caller gets "busy". Outside Rex whether the helper runs isn't known cheaply; that unknown
  counted as dead, so a coroutine that yielded inside `with_lock` lost its lock to the next
  caller (fifth review). Now the kernel lock is probed (as `held()` does) and decides; when the
  probe can't tell, the hold stays and the caller is told so. Otherwise the hold is retired (its
  helper closed) and the lock is taken anew. A retired hold's function is remembered, so an interrupted operation that resumes is
  fenced: its `ensure()` and any nested acquisition raise "lost the operation lock". A bare
  `Oplock.acquire()` (tests) isn't tied to a call and is re-entered by anything in the state
  until `release()`. `tests/action_timeout_spec.lua` checks this with a real action on a scratch
  server; it takes about 30 seconds, so it runs only under LuaJIT (the code under test runs in
  the server's GopherLua either way).
- The staging sweep removes the directory lock of earlier versions (`.lock`, `.lock-new-*`,
  `.lock-dead-*`, `.lock-stale-*`), which nothing uses any more.

**Trade-offs:**
- clutch.rex needs one of `flock`, `lockf`, or `perl` to change the plugin root. Without any,
  operations fail with "clutch.rex needs `flock`, `lockf`, or `perl` for its operation lock"
  (read-only commands still work).
- Each acquire starts a few short processes (the shell, the tool, the holder; about 10 ms), and
  each `held()` probe one or two.
- A `flock -n` that fails for a reason other than a held lock also exits 1 (BusyBox has no `-E`),
  so after the open check such a failure would be reported as "busy".
- An earlier version running at the same time as this one uses the old `.lock` directory and
  isn't excluded, and this version's sweep removes that directory. That needs an old-version
  operation still running after the new code was installed and loaded, i.e. during a self-update.
- Between an `ensure()` and the change it guards there is still a gap of one call. It matters only
  if the helper is killed from outside in that gap and another operation starts and acts in it.
- On a network filesystem the lock is only as good as that filesystem's `flock`.
- Under plain Lua (tests, and `bin/` scripts run outside Rex), while a child of the owner holds
  the owner's pipe, the lock outlives an owner that exited, and a release takes, up to the
  watchdog's one-second poll. The watchdog runs `ps` once a second for as long as the lock is
  held, and each acquisition and release start a few more short processes (the FIFO setup, the
  timer, `ps` checks before each signal), and the timer's `sleep` lingers up to the timeout.
  Where `ps` doesn't work at all (a minimal container), the checks fall back to `kill -0`: the
  owner's exit is then seen from its PID (reuse within a second would keep the lock until that
  process exits), and a signalled child's identity rests on the parent not having reaped it.
  If the wrapper itself is killed, the helper still reads end of file and exits; the FIFOs'
  directory is then left in `TMPDIR`.

Review 9: each acquisition also carries the list of changes its operations noted
(`hold.changes`, decision 19 invariant 4). `with_lock` passes the hold to its callback, and
`Oplock.current()` returns the hold the running code belongs to, found on the stack like
re-entry is, so a stopped action's hold and its list are retired together and the next
acquisition starts fresh, with no depth counter outside the hold.

**Revisit if:** a supported platform has none of `flock`, `lockf`, and `perl`, or Rex's Lua gains
a file-locking call.

## 26. Git writes plugin files byte for byte (`core.autocrlf=false`)

**Status:** Active (2026-12-11)

**Goal:** A commit of a plugin is the same bytes in every checkout, on every operating system and
under every user's git configuration.

**What we measured:**
- Git for Windows 2.55.0 has `core.autocrlf=true` in its system config, the installer's default.
  On Windows 11 the plugin checkouts clutch.rex made had CRLF line endings, and the tests that
  compare a checked-out file with what was committed failed until the flag was added.
- On macOS with git 2.54.0 and `core.autocrlf=true` in a checkout's own config, an update wrote
  a changed file and a new file with CRLF. With the flag it writes both as committed
  (`tests/line_endings_spec.lua`).
- With the flag, a file that the plugin's own `.gitattributes` marks `text eol=crlf` is still
  checked out with CRLF.
- A checkout whose files git wrote under `core.autocrlf=true` has uncommitted changes as soon as
  the flag is passed: `git status` lists every converted file. clutch.rex reports it as dirty,
  says it is up to date while its commit is current, fails an update that has to move it
  ("Working tree has uncommitted changes"), and rewrites it as committed on an update with
  `force=true`.

**Options considered:**
- Leave line endings to the user's git configuration. Rejected: a shell hook is approved by the
  SHA-256 of its bytes, so one commit of a hook would have two hashes; a shell reads the CR of a
  CRLF line as part of the command; and files that differ between machines for the same commit
  make problems hard to reproduce.
- Write `core.autocrlf=false` into each checkout's config when cloning (`git clone -c`).
  Rejected: checkouts that already exist don't have it, and anything that edits the checkout's
  config undoes it. A command-line flag overrides both.
- **Pass `-c core.autocrlf=false` with every git command, next to the hardening flags.**

**Decision:** As in the last option.

**Trade-offs:** A checkout whose files git wrote with CRLF under `core.autocrlf=true`, whether
clutch.rex made it before this change or the user cloned it themselves, counts as edited until an
update with `force=true` rewrites it. That takes a git configuration that few macOS and Linux
users have.

**Revisit if:** a plugin needs its files in the platform's line endings and its own
`.gitattributes` can't say so.

## 27. Runs and reports show in a floating pane; the palette only chooses

**Status:** Active (2026-12-11)

**Goal:** Someone who starts Sync, Update, or a build from the Command Palette sees that it is
working, what it is doing, and how it ended, without looking for it, and can read and copy a
long error.

**What we measured:** Rex gives Lua two surfaces. `rex.ui.pick` and `rex.ui.input` are prompts in
the Command Palette: a filtered list of rows with a title, a subtitle, one of 16 icons, and a
short detail. They can't update while open, wrap or scroll long text, or let text be copied, and
choosing a row closes them. `rex.session.new_layer` opens a floating terminal over a window.
There is no notification or toast call (a request for one was deferred), and a prompt takes no
keys beyond its filter. On a scratch server, a `rex do` script in a floating layer printed
output as it was written, could ask Rex for its own block's size, and started in about 0.2
seconds; with `stty -icanon -echo min 0 time 2` set by a shell wrapper, `io.read(1)` returned
single keys and timed out in between, so a pure-Lua program can also poll keys there.

Before this, a started run answered with a picker ("Started in the background", pointing at
**Plugins: Last Background Run**), and the result was a second picker whose rows held the
summary lines: no progress, nothing at the end, long errors cut off.

**Options considered:**
- Keep everything in pickers and polish them. Rejected: none of the limits above go away.
- A full interactive window in the pane, as lazy.nvim and amber have (amber's is a Go program).
  Rejected for now: choosing a plugin or an action is what the palette already does, natively
  and with filtering, on every Rex app; redoing it means key handling and screen drawing in Lua
  5.1 that must work in both runtimes. A binary is still rejected for decision 1's reason.
- Run the operation inside the pane. Rejected: closing the pane would kill it halfway, and runs
  started at config load or from a terminal would have no pane.
- **The palette chooses; a floating pane shows. The pane is a viewer of the background run.**

**Decision:** Decision 1 stands: the operation is a detached `bin/clutch.lua` run that writes a
log and a status file. Started from the palette or a key, it also opens a floating pane running
`bin/clutch.lua cmd=watch job=ID pane=true` (`clutch.watch`), a second process that only reads
those files. Closing it never stops the run, and **Plugins: Last Background Run** opens it
again for the latest run, finished or not. Operations report each slow step as it starts
(`clutch.manage.progress`); the script prints steps as lines starting with `> `, which the pane
keeps in one status line with a spinner and the elapsed time, and everything else is the
result, colored by its label. The pane reports working, then done or error, to Rex (OSC 7501),
so the tab shows the run's state while the pane is out of sight; that stands in for a
notification. On Unix the pane's command is a shell that first runs `stty -icanon -echo min 0 time 0`,
so the viewer can poll for single keys between looks at the files and typing isn't echoed over
the status line: `q` or Ctrl-C closes the view while the run works, any key once it has ended
(a blocking read for Enter, the first version, couldn't be interrupted with Ctrl-C under
`rex do`; it remains the fallback when `stty` fails). Then it exits, and Rex closes the pane. Without
`pane=true` (run by hand) the viewer prints the log as it is, with no escape sequences, and
returns when the run ends. When the pane can't open (`ui.pane = false`, no session, an older
Rex), the pickers answer as before.

The read-only reports follow (Status, Health Check, Verify Integrity, Startup Profile, Log, and
the Clean Unused dry run): from the palette or a key, each opens the pane running
`bin/clutch.lua cmd=report report=NAME pane=true` (`clutch.report`). The report has to be made
where the loaded plugins, their load errors, and their timings are, in the server; so the
viewer asks the report's own action for it with `rex.invoke`, which a script may use for the
config's actions. On a scratch server such a call arrived with `ctx.origin = "api"` and
returned the action's table, so the action tells the viewer's question (answer with data) from
the palette's (open the pane) the way it already told scripts from people. The pane is up at
once and says what it is doing while the action works; nothing is computed in the action that
opened it. The lines are wrapped to the pane under their own text, problems first, with one
line at the end that says what they come to.

On Windows the Log pane runs Git itself (2026-12-12). With three installed plugins and
clutch.rex, a trace showed four Windows Terminal windows opening as the server ran Git once
per checkout. The viewer already has a console. Running the same four commands there opened
no new windows. The local action passes the selected checkout names and absolute paths to the
viewer as one JSON argument. This puts the paths on the process command line, but keeps
server replies out of the choice of where to run a local command. A viewer started by hand
can be connected to a different machine. The viewer uses its own PATH and the same `Git.log`
and limit as the server. For a relative path, a command that might exceed the Windows length
limit, or a viewer without Git, the viewer asks the usual action for commits. That path can
still flash on Rex builds without the fix in decision 28. Revisit this split once that fix is
in stable.

Status is a report too (2026-12-11). It was a picker that did two jobs: a list of plugins to
read, each row's state cut to one subtitle, and the way to choose a plugin, whose own picker
mixed things to do (Update, Restore, Build) with rows that only said something (its directory,
its error). Now **Plugins: Status** is a table in the pane: state, name, and what the plugin is
checked out at, problems first with what is wrong under them. Choosing stays in the palette:
**Plugins: Manage… > Manage a Plugin…** lists the plugins, and a plugin's picker holds only what
can be done with it, the first being Details, which opens that plugin's status in the pane
(`report=status plugin=NAME`): every fact on a line of its own, and a load error with its
traceback. Both views come from one answer of `clutch_status`. The price is one more step from
**Plugins: Status** to a plugin's actions, which now start at **Plugins: Manage…**.

Shell hooks are read in the pane (2026-12-11). Approving a hook lets a plugin run commands in
every new shell, and the picker asked for that approval showing a file name and twelve digits of
a SHA-256: nothing of what the hook runs. Now **Plugins: Shell Hooks** opens two reports. Its
**Overview and Setup** lists every hook with its state, what waits for approval first, explains
the states that occur, and ends with the line each shell's startup file needs, on a row of its
own so it can be copied. The approval result links back to that report because the picker
can truncate long loader lines. Approval records trust in specific bytes. It cannot establish
whether a running shell sourced its startup file, so the UI makes no such claim.

A plugin's **Review Hooks** (`report=shell plugin=NAME`) shows each hook's state, file,
SHA-256, and text with line numbers.
The text goes through `Pane.reveal`: what `Pane.clean` would drop is written out instead
(`\x1b[2K`, `\x0d`), and so are the characters that format text without showing (zero width,
direction overrides, tags), with a count, because a dropped escape sequence or an unseen
override is exactly what hides a command from a reader. A hook is cut at 400 lines, and the view
says how many are left.

What is approved must be what was read. `Shell.review` reads a hook once and takes both the text
it shows and the SHA-256 it gives from those bytes: it writes them to a private copy under the
state directory and hashes that, as the loaders' snapshots do (15). It first hashed the file
before and after reading it and compared the two (external review, 2026-12-11: a file that says
`first`, `second` while it is read, and `first` again passed that check with the digest of text
that was never shown). The state it shows is worked out from the same digest.

An approval is held to the last review of the plugin's hooks. The review records, per hook, the
SHA-256 of what it showed; approving refuses a hook whose digest now differs ("changed since you
read it"), a hook the review didn't show ("new since you read"), and a hook it couldn't read or
hash ("not read"). A plugin whose hooks were never reviewed is approved as before: the check
holds an approval to a review, it doesn't force one. Review, 2026-12-11: the first version
approved a hook added after the review along with the ones that were read, and treated a record
it couldn't parse, or a hook it couldn't hash while reviewing, as "never reviewed", so each of
those let a changed hook through. Now only a record that isn't there means "never reviewed"; one
that is there and can't be read or isn't a record refuses the approval until the hooks are read
again. A review that finds no hooks is recorded as well, as an empty set, so a hook an update
brings later is new since that review (second review round, 2026-12-11: no record was written
for it, and the new hook was approved as one of a plugin never reviewed).

The record is one file per plugin (`shell-reviewed/<name>.json` in the state directory), not a
table in the server's Lua: the case it is for is an update that rewrites a hook between the
reading and the approval, and an update ends by reloading the config, which starts a new Lua
state (on a scratch server a record kept in memory was gone after `rex config reload`, and the
changed hook was approved unread). One file per plugin, replaced whole, because a single file
for all plugins is read, changed, and written back, so two reviews at once could lose one of
their records. So Review Hooks is the one report that writes something. When the record can't be
written, the view says so in red, and that server refuses to approve the plugin's hooks until a
review of them is recorded. It first kept the unsaved record in memory and held approvals to
that; second review round, 2026-12-11: the copy in memory then outranked a later review that
another Lua state had recorded, and approved what that review hadn't shown. What a server
remembers showing is no authorization; only the record is. The refusal itself is in memory, so
it ends with the config reload: after that the earlier record applies, or none if there was
none, in which case the hooks are approved as never reviewed. Closing that would need the
failed write to leave something behind, which is what failed; and an approval needs the same
directory to be writable for `shell-trust.json`.

The overview's loader lines come from the configured loader paths (`Shell.snippet`), quoted for
each shell. They were three fixed strings, right for the default root only, and wrong for fish
whenever `XDG_DATA_HOME` was set (review, 2026-12-11). For zsh, bash and fish a loader
under the home directory is written with `$HOME`, so the line still works on another machine.
PowerShell uses the absolute path (decision 34).

Approving and revoking stay in the palette, after **Review Hooks** in the plugin's picker. An
approve key in the pane (read, then `a`) is one step shorter and would bind the approval to the
text on screen without the record above, but it makes the report viewer the first view that
changes something, from a `rex do` script that then needs a second way to say who is asking.
Not built; see "Revisit if".

The pickers that are left were tidied (2026-12-11). Rex documents 16 icon names; the pickers
used 21 others (SF Symbols names such as `exclamationmark.triangle`), on two rows in three; by
Rex's documentation such a row gets no icon and a warning (not observed: no app was attached to
the scratch server). None of the 16 says "warning" or "done", so an icon now says
what kind of thing a row is about (`package` a plugin, `document` something to read, `branch`
work with git, `tag` the locked commit, `gear` a build or the config, `clock` history and
timings, `terminal` shells, `folder` a directory, `plus` an install), and what needs attention
is a word or two in the row's `detail`, at its far end: `not installed`, `needs build`,
`held back`, `error` on a plugin, `needs approval` on a plugin's hooks. Rows that only said
something went where they can be read: why clutch.rex doesn't update itself is in Details (its
row is marked `doesn't update itself`); disabled plugins and unused directories are in Status
and no longer in **Manage a Plugin…**, where nothing could be done with them; and when no
plugin ships shell hooks, **Plugins: Shell Hooks** opens its overview at once instead of a
picker with one row saying so. A test reads every icon name in `ui.lua` and `actions.lua`.

A start refused because another operation holds the lock shows that operation (2026-12-11).
It answered with a picker row holding the lock file's path, which says neither what is running
nor when it ends. `UI.show_started` now opens the pane of the background run that holds the
lock (`cmd=watch job=ID blocked=CMD`), whose first line says which operation didn't start and
to start it again once this one is done; on a scratch server a Sync refused during an Install
opened the Install's pane and followed it to its end. The refused operation isn't queued to run
afterwards: it would act on a state the user hasn't seen yet, and the first run's result often
changes what they want next.

Which run that is has to be known, not guessed. The first version took the latest run while it
was `started` or `running` (external review, 2026-12-11): a Check for Updates started by hand
is the latest run and works without the lock, a run is published before it asks for the lock,
and a run that died without an exit record stays `running` for good, so the pane could show an
operation that wasn't in the way and tell the user to wait for it. Now the holder says so. A
run that takes the lock claims that hold: it writes its id into a file named after the hold's
line in the lock file (`jobs/locks/<time>-<rand>-<clock>-<pid>`; `Oplock.on_acquire`, which
the script sets for a recorded run, and `Job.note_lock`), and removes the file just before it
lets the lock go (`Oplock.on_release`, `Job.clear_lock`). `Job.start` reads the holder's line
with the same look that found the lock busy, reads the one file named after it, and names a
`blocker` only when that file names a run that is `running`, has no exit status, and whose
process isn't known to be gone (`Job.lock_holder`). A lock held by anything else (an operation
called from Lua, which claims nothing; a run of another state directory) has a line with no
claim, and a claim that can't be read names nobody: then the picker answers as before, with
the lock's path. A line that isn't a holder's makes no file name.

One file per hold, because every hold's line is its own: a run writes and removes only the
claim to its own hold, so nothing a run does can change what another claims, and finding the
holder is one read however many runs there are. The first design was one record that every
holder rewrote (`jobs/lock-holder.json`), and each review found another way for two holders to
meet in it (2026-12-11): a run that had released the lock was still named, because its record
was still there in the moment in which the next holder had the lock but the lock file still
had the old line (a helper takes the lock, then writes its line); removing the record on
release fixed that and let a run that had lost its lock (its helper was killed) read its own
record, and then delete the one its successor wrote in between. Guarding the shared file would
have narrowed that window; a file per hold has none. So the claim is removed before the
release, and that isn't held back by `Oplock.ensure()`: it is the hold's own file, and a run
that lost the lock should claim nothing either. Looking through the run directories for a
claim was the other way to keep claims apart; it costs more the more unfinished runs there are.

What is left is all in that one moment, after a holder whose claim is still there, and it
costs a pane on the wrong run, never the lock: a run killed while it held the lock whose
process is alive for all anyone can tell (no pid recorded, or the pid in use again); a run
that lost its lock and hasn't reached its next `ensure()` or its release; and a claim that
could neither be removed nor emptied (a state directory that turned read-only).

Claims that weren't taken back (a run killed while it held the lock) go with a later pruning
of runs, and only on what is known. The first pruning removed every file in `jobs/locks/` that
didn't name a working run, and took a read that failed for an empty claim (external review,
2026-12-11): it deleted the temporary file a run was about to rename into its claim, and a
live claim it couldn't read for a moment. Now a claim goes when its name is a claim's, it
could be read, and it is empty (emptied on release) or names a run that is removed in the same
pruning or whose own record says `finished`, `reloading`, or an exit status. A claim that
can't be read, one whose run's status can't be, one of a run that may still work, and
everything under another name stay. That can leave a few bytes behind (a claim that names a
run nobody has a record of); a claim that stays is harmless, since it counts only while the
lock file has its line, and a claim that goes too early costs the pane.

The same review of the pruning found the rule broken one step earlier, in code older than the
claims (external review, 2026-12-11): the pruning of run directories took a status it couldn't
read for a reservation that never recorded one, and removes those after a minute. One read
that failed at the wrong moment deleted the status and the log of an operation that had been
running for longer than that, and its claim with them. Now the pruning reads the status with
`Fs.read_all`, which tells a file that isn't there from one that couldn't be read, and leaves a
run alone when it couldn't; and a run counts as removed (which takes its claim along) only
when the removal succeeded. `Job.clear_lock` asks the same way before it decides that there is
no claim to take back.

A report can be longer than the pane, and a reader starts at the top, so the viewer draws the
screen itself (`clutch.pane`): when the lines don't fit it shows a page and scrolls with the
arrow keys, `j`/`k`, Space/`b`, Page Down/Up, `g`/`G`; `q` or Esc closes. It asks Rex for the
pane's size every two seconds and lays the lines out again when it changes. A view that scrolls
uses the alternate screen with `?1007` (so a terminal that supports it sends the wheel as arrow
keys) and turns wrapping at the right edge off, so a line measured too short (a character
wider than the width table says) is clipped instead of pushing rows down. A view that fits
stays on the main screen and closes on any key except those that send an escape sequence, so
a stray scroll can't close it. Piping the report through `less` was the alternative: no code
for scrolling and a search for free, but another program to depend on, a different way to
close than the run view, and nothing to build on when a view needs to act on a row.

**Trade-offs:**
- A step is reported when it starts, and parallel clones and fetches only count how many are
  done: the pane doesn't show which plugin is slow.
- The pane shows the log, so it shows what the run printed, not live state: a run that died
  without a record is noticed by checking its process every 5 seconds.
- The Rex app (macOS, an open bug) hands keyboard focus back to the pane the Command Palette
  was opened from when a prompt closes, just after `new_layer` focused the new pane: opened
  through **Plugins: Manage…**, the run pane appeared without focus (seen in the app). An
  action can't wait that out, since `rex.sleep` and `rex.after` don't exist in the config's Lua
  (2026-12-21: they do since Rex 1.1.0-preview.2, but not on stable 1.0.1).
  So the viewer asks Rex to focus its own block when it starts, a moment after the prompt
  closed, and once more about half a second in, and never again. With that the pane has focus
  in the app (checked there on 2026-12-11, and on a scratch server by handing focus back right
  after the pane opened). If an app closes its prompt later than half a second after the pane
  starts, the pane stays unfocused until it is clicked.
- A desktop action with `ctx.server` set cannot open its own viewer in that session.
  The command and files belong to the desktop, while `rex.session.new_layer` runs on the
  session host. The session host can open its own viewer there (decision 37).
  A desktop viewer now opens in a separate local session (decision 38).
- When a report falls back to a picker, Status lists plugins, Details lists facts,
  the shell overview lists loader lines, and Review Hooks lists files without their
  text. To read a hook in full, run `cmd=report report=shell plugin=NAME` with the
  Clutch script in a terminal on the chosen host. Reviewing and approving a hook
  take separate trips through the palette.
- A report is made inside an action, so it has the action's 30 seconds, as it had in the
  picker; the pane shows no progress meanwhile, only what it is waiting for.
- A report needs clutch.rex's actions (`actions.enabled`); with them off there is no palette
  entry to open it either, and `cmd=report` by hand says the action is missing.
- Widths are counted per character from a short table (East Asian wide characters and
  everything past the Basic Multilingual Plane take two columns); combining marks and some
  symbols are counted wrong, which costs a clipped or short line, never a broken screen.
- Whether the Rex app sends the wheel as arrow keys on the alternate screen was not checked (no
  app on the scratch server); the keys work either way.
- `cmd=watch` and `cmd=report` need a Rex server to run under (`rex do`); `cmd=watch` only
  reads files.

**Revisit if:** Rex adds a notification call or richer prompts (updating rows, long text, keys);
a view in the pane wants to act on a row: approving a hook from the view it was read in, if the
second trip through the palette turns out to be a nuisance, or choosing a plugin from the Status
table if that turns out to be missed (`clutch.pane` reads keys and draws the screen
already; it has no selection yet); or people want per-plugin progress, which needs the runner
to report each job as it ends rather than in batch order.

## 28. On Windows, files, the lock, and background runs go through one-line `cmd` commands

**Status:** Active (2026-12-11)

**Goal:** Everything the library does through `/bin/sh`, `/bin/test`, `mkdir`, `rm`, `ln`,
`find`, `flock`, and `shasum` elsewhere works on Windows, with what every Windows has, and is
as hard to misuse: a path never becomes a command, removal never follows a link, the plugin
checkout's promotion never replaces anything, and the operation lock dies with its holder.

**What we measured** (Windows 11 on ARM64, Git 2.55.0.windows.3, Rex 1.0.1; the repeatable ones
are in `tests/win_fs_spec.lua`, which runs under Rex on Windows):
- **Git's hooks path.** With `-c core.hooksPath=/dev/null`, Git for Windows looks for hooks in
  `\dev\null` on the current drive. A program at `C:\dev\null\post-checkout.exe` ran on a
  checkout. (A `#!/bin/sh` script there was found and failed to start.) With
  `core.hooksPath=NUL` nothing ran. So the flag clutch.rex passed everywhere disabled nothing on
  Windows: anyone able to create `C:\dev\null` could run a program in every git command.
- **Starting a batch file.** Rex starts programs with the quoting C programs read. A `.cmd`
  started that way, with its path as an argument, fails when the path holds `&`, `(`, `,`, `;`,
  `=`, `^`, or a `%NAME%`. `cmd /d /v:on /c !VAR! ...`, with the path in an environment variable,
  works for all of them, since `!VAR!` is replaced after `cmd` has read the line. In the same
  way every operand of every command below was tried in a directory named
  `a & b (c) 100% %TEMP% ^ !x! é`.
- **Directories.** `if not exist "p\" (mkdir "p")` creates with parents and fails over a file.
  Without command extensions (`/e:off`) `mkdir` creates one directory, fails when its parent is
  missing, and fails when anything has the name; of six processes creating the same directory
  at once, exactly one succeeded, in each of 20 rounds.
- **Removal.** `rmdir /s /q` on a tree that holds a junction and a read-only file removes the
  tree and leaves the junction's target whole. `rmdir` (with or without `/s`) on a junction or
  a directory symlink removes the link alone. `del /f /q /a` on a file symlink removes the
  link. `del` on a directory removes the files in it, so it must never get one. `os.remove`
  under Rex removes a file (a read-only one and a hidden system one too), a file symlink, a
  directory symlink, a junction (each target left whole), and an empty directory; on a
  directory that holds a file it fails and removes nothing.
- **Renaming.** `ren` fails when anything has the new name: an empty directory, a file, a
  junction whose target is gone. (`os.rename` replaces a file on Windows under Rex.)
- **Listing.** With `/u`, `dir` writes UTF-16, and names such as `naïve ñ 日本.lua` come through.
  `dir /a:l` shows links as `<JUNCTION>  name [target]`; the tag is translated on other
  languages' Windows, the shape isn't. `dir` takes more options from the `DIRCMD` variable:
  with `DIRCMD=/B` inherited, the link listing is bare names, so a junction read as a plain
  directory; with `/S /L` the names came back as lower-case full paths, files behind the
  junction included. `set DIRCMD=` at the start of the line gives the plain listing again.
  `dir /a` of a directory exits 0 when it is empty and 1 when it is missing.
- **Open files.** A file another program has open can't be replaced: `os.rename` over it fails
  while a reader holds it for a third of a second and succeeds when tried again for half a
  second.
- **The lock.** A file `cmd` opens for writing (`9>file`) can't be opened for writing by another
  process until the first closes it, and can still be read. A second holder fails without
  truncating the file; when the holder is killed the file is free at once.
- **SHA-256.** `certutil -hashfile <path> SHA256` prints the digest on its second line, also for
  a path outside ASCII. It fails for an empty file.
- **Background runs.** `!C1! !C2! ... >!LOG! 2>&1 <nul& >!EXIT! echo !errorlevel!`, with each
  argument quoted by the C rules in a variable of its own, hands the program its arguments
  exactly (spaces, `&`, `%`, `^`, `!`, a closing backslash, quotes) and records its exit status.
- **Cost.** Starting `cmd` for one line takes 15 to 25 ms.
- **Long paths** (2026-12-22, `LongPathsEnabled` off, also under Rex 1.1.0-snapshot.3718;
  `tests/win_long_paths_spec.lua` has the repeatable ones). Rex reads, writes, and renames at any
  length tried (up to 420 characters). `cmd` doesn't. `mkdir` fails from 248 characters on, and
  `ren`, `certutil`, and opening a file fail from 260 on. A listing of a directory of 258 fails,
  and of 259 or more says that nothing is there. From 260 on, `rmdir` and the check after it find
  nothing, so the line reported success with the directory still there. `rmdir /s` of a directory
  with a short name removes files below it past 260 characters. A root of 251 characters can take
  the lock and one of 252 can't.
- **Long paths with `LongPathsEnabled` on** (2026-12-22, GitHub's `windows-2025-vs2026` image
  20261213.340.1, under Rex stable and preview). The image's build script turns the setting on.
  There, `cmd` listed and removed directories of 258, 259, 260, and 300 characters, opened a file of
  260, and a root of 252 took the lock. `mkdir`, `ren`, and `certutil` weren't measured.
  `tests/win_long_paths_spec.lua` asks the machine's own `cmd` first, prints what it does and
  whether the setting is on, and expects the library to do the same. Git for Windows doesn't read
  the setting, only `core.longpaths` (its source, v2.56.1.windows.2).
- **Long paths in Git.** Without `core.longpaths` a clone with a file past the limit fails with
  `Filename too long`, and the staging directory is removed. With it, a plugin whose module path
  has 271 characters installs, loads, updates, restores, and is cleaned. An update that adds such a
  file without the setting stops partway. HEAD and the pin stay at the old commit, and the plugin
  is held back. Restore repairs it when Git had only removed files by then. When Git had changed a
  tracked file, Restore refuses and a forced one puts it back. When Git had added one, both refuse
  until it is moved away. Git also has a limit on its directory's path that the setting doesn't
  lift (`'$GIT_DIR' too big` past 220 characters, and the staging name counts). So the root and the
  plugin's name can have 187 characters together, and 158 without the setting.
- **Shares** (2026-12-22, `\\localhost\C$`, the machine's own administrative share, on NTFS). With
  `safe.directory` the same steps work on a share, also with a module path of 283 characters.
  Without it Git clones, then refuses the clone (`detected dubious ownership`). Install used to go
  on, reported success, and wrote no pin. `*`, the root with `/*` after it, and the plugin's own
  path work as the value. Git compares a value that ends in `/*` with the directory's real name, so
  one in other letter case or with a short name in it (`CLUTCH~1`) doesn't. Git's error has the real
  name, whichever way the path was given. For a share that isn't there, the listing said that
  nothing was there. On a share `if exist` finds a file by its name with a backslash after it too,
  so the line that creates directories reported success over a file. Windows makes no junction on a
  share.
- **The lock with two processes** (2026-12-22, Rex 1.0.1 and 1.1.0-snapshot.3718). Two `rex do`
  processes each took and released the lock ten times, on a local root, on a root on the share,
  and on one directory under its local name and its share name. They never held it together, and
  each was refused while the other had it.
- **The suite.** Before the first hosted run (decision 31), 43 of 72 specs ran and passed
  under Rex on Windows ARM64. Four files require another runtime or skip Windows.
  The other 25 used POSIX tools or assumed that the temp directory lay outside the home
  directory. Decision 31 describes how their fixtures now work on Windows.
- **End to end**, on a scratch server whose directories are named `clutch wr & e2e`: the
  **Plugins: Sync** action started a background run that cloned a plugin from GitHub, built it
  with `ls` and `cp` in Git's `sh`, wrote the lockfile and the build record, recorded exit
  status 0, and reloaded the config; **Plugins: Reload Rex Config** reloaded it within 3
  seconds; `cmd=check`, `cmd=watch`, and `cmd=report` ran from a terminal. Loading that config
  (one plugin) took 0.1 s.

**Options considered:**
- A batch file shipped with clutch.rex (`bin/win.cmd`) that takes an operation and its operands.
  Rejected, for three measured reasons: it can't be started when its own path holds one of the
  characters above; its arguments pass through `cmd`'s parser, where `%`, `^`, and `&` mean
  something; and `cmd` reads a batch file again after each command, by position, so the lock
  holder and a background run, which wait inside one, would continue in the middle of the new
  file after a self-update swaps the checkout.
- PowerShell. Rejected: starting it took 190 to 580 ms, against 20 ms for `cmd`, for every file
  operation, and its quoting rules would be a third set to get right.
- Git for Windows' `sh` with the same POSIX commands as elsewhere. Rejected without measuring:
  every file operation would depend on where Git is installed and on how MSYS rewrites
  arguments that look like POSIX paths, and `cmd` turned out to do all of it. A plugin's `build`
  string does run in that shell, where a POSIX command line is what the user wrote.
- Wait for a file API in Rex's Lua. Nothing to build on today.
- **One fixed `cmd` line per operation, with every operand in an environment variable**
  (`clutch.core.win`).

**Decision:** As in the last option.
- A line is `cmd.exe /d /v:on /c <fixed text>`. The text holds no quote and no value; `!A!`
  names the variable `CLUTCH_A`, which holds a path already in quotes. A path with a quote, a
  wildcard, `<`, `>`, `|`, or a control character is refused before anything runs (no Windows
  file name holds one).
- Whether a path is a file or a directory is read in-process (`Platform.kind`: opening it and
  reading one byte), so the config load starts no process for it. What a link is comes from
  its parent's listing.
- Removal reads what the path is first: a directory goes with `rmdir /s /q`, a file or a link
  of any kind with `os.remove`, which removes one name and nothing inside a directory. `del` is
  not used: a check before it (does the path with a closing backslash name nothing?) still
  leaves a moment in which a directory can take the file's place and be emptied (review,
  2026-12-11). `Fs.rm_rf` refuses a drive, a share, and the home directory in any letter case,
  also when the path reaches one through `.` or `..`.
- A listing clears `DIRCMD`, and its last line says whether the directory was read (`*e ok`),
  isn't there (`*e none`), or is there and a plain `dir` of it failed (`*e failed`). A listing
  that failed, was cut short, or couldn't be started is an error (`Win.list` and `Win.stat`
  return nil and why), never an empty directory: removal fails on it instead of reporting that
  nothing was there. `Fs.is_symlink` gives the reason too (2026-12-22), and whoever would open,
  replace, or remove what is there stops: the operation lock starts no helper, since `Win.HOLD`
  empties what a link leads to (measured), and a swap of clutch.rex's own checkout and its
  recovery move and remove nothing.
- `cmd` finding nothing counts only when Rex finds nothing either (2026-12-22). `if exist` says
  no to a path that is too long for it and to a share that is out of reach. So `Win.list` opens
  the directory after a `*e none`, and `Win.rmdir` and `Win.remove` open the path after an
  `rmdir` that reported success. Both use `Fs.present`, which starts no process. When
  `Win.HOLD` says `busy`, the lock file is probed as `Oplock.held` does it, and only one that is
  held counts as another operation. `cmd` can't open an old lock file whose path is too long
  either. `Win.mkdir_p` takes only a directory that Rex can open for one, before and after its line.
- An install asks whether Git works in its clone before it goes on (`Git.readable`, 2026-12-22).
  Git clones to a share and then refuses to read the clone. It doesn't ask for HEAD, which a clone
  doesn't have when the remote's names a branch that is gone. A tag, a version, a commit, or a pin
  installs from such a clone. With none of them there is no commit to pin, and the install fails.
  The `safe.directory` value it says to add has the path from Git's error, not the one from `root`.
  `Git.current_commit` reads HEAD with `git show-ref --verify HEAD`, because `rev-parse HEAD` goes
  on to a tag or a branch named HEAD when HEAD has no commit.
- A name that ends in a dot or a space is left out of listings, and `Fs.rm_rf` and `Fs.rmdir`
  refuse a path with one. Windows drops those characters: `rmdir /s /q` of `x.`, when both were
  there, emptied and removed `x` beside it and left `x.` (measured, 2026-12-15), so Clean
  removed a configured plugin's checkout for such a stray.
- `Fs.rename_noreplace` is `ren` (source and destination are always in one directory).
  `Fs.mkdir` is the exclusive `mkdir`. `os.rename` is tried again for up to half a second
  (`Fs.rename`). Each further try of either first runs the caller's lock check
  (`Oplock.ensure`, as `guard`), so a run that lost the lock during the wait moves nothing.
  The atomic file write ends in such a rename, so it takes the check too (`Fs.write_file`'s
  `guard`): the lockfile, the build records, the shell approvals and loaders, and the marks
  and records under a checkout's `.git` pass it, and a write the check stops removes its temp
  file (second review, 2026-12-11: a lockfile write could land over the next owner's).
- Paths are compared without regard to case on Windows (`Platform.fold`), where a drive's
  letter and every name come in either: whether a plugin's directory or clutch.rex's own is
  under the plugin root. Plugin names in other letter case are decision 30's, on every system.
- The operation lock's helper is `cmd` holding `.oplock` open for writing until its standard
  input ends (`Win.HOLD`), with the same handshake, generation line, and probes as decision 25.
- A background run is one `cmd` line (`Win.job`); the delayed config reload is `ping -n` for the
  wait, then the CLI (`Win.later`).
- Git gets `core.hooksPath=NUL` on Windows (`Git.no_hooks`).
- A string `build` runs in Git's `sh` (`git var GIT_SHELL_PATH`, else `usr\bin\sh.exe` next to
  Git), with that shell's directory first on `PATH`.
- Default directories are Rex's own: the config and lockfile in `%AppData%\rex`, plugins in
  `%LocalAppData%\rex\clutch`, state in `%LocalAppData%\rex\state\clutch`. An XDG variable that
  is set still wins.
- A plugin name that is a Windows device (`nul`, `con.rex`) or ends in a dot is refused on
  Windows; a shell hook's path with a colon is not a relative path there. Module names aren't
  checked for a colon: one is looked up under the plugin's own module directory, where a colon
  names a stream of a file in that directory and leads nowhere else.

**Limitations:**
- Every file operation other than "is this a file or a directory" starts a process, as it does
  elsewhere; a listing is one process. Removing a file or a link starts one, for the listing.
- What a path is gets read before it is removed, in two steps, and `cmd` has no way to make
  them one. A program that swaps what is there in between loses at most one name: a junction
  put where an empty directory was is removed by `Fs.rmdir` (its target is left whole), and an
  empty directory put where a file was is removed by `os.remove`. Nothing inside a directory
  or behind a link is removed that way.
- The listing can't tell one failed `dir` among its three from an empty answer (`dir` fails
  when it has nothing to show); only a directory that can't be listed at all is caught. A
  directory whose path has 258 characters gives a real `*e failed`.
- The guards in `Fs.rm_rf` and the case rule compare names as written. A short name
  (`PROGRA~1`), a junction, or a `\\?\` path that reaches the same directory is another name
  to them.
- The launcher records only an exit code. The worker now records its own PID (decision 33).
- Windows background launches (2026-12-12). A repeat Sync opened five console windows in
  a local trace. Checking an idle lock and listing the runs and lock claims accounted for
  three. Opening the existing lock file with `r+` proves no `Win.HOLD` is denying writes.
  Close it without writing. Any failure still goes through `Win.PROBE`, and the worker
  still has to take the lock. A file that can't be read is neither held nor free and isn't
  probed, since `Win.HOLD` lets others read it. `Win.PROBE` can't tell a held file from one
  that may be read but not written (the read-only attribute, an ACL), so that still reads as
  held, as it does when taking the lock. The worker prunes runs in the launcher's pinned state
  directory after loading the config and reporting in. A failed launch or config load
  leaves cleanup to a later run. Reservation and launch still opened two windows.
  Starting the worker from the pane instead lost a run when the pane closed immediately,
  so the server keeps launching it independently. Snapshots 3365 and 3383 open neither (see
  the entry on console programs below).
- Windows opens the same floating panes by default. Rex starts the viewer directly in a
  terminal layer with line input. Unix uses this mode too if `stty` fails. Printing the whole
  report left the first issues above the visible area, so the viewer now draws the first page
  with the same layout as single-key mode. Each submitted line advances the page or gives a
  navigation command. This avoids a shell dependency at the cost of requiring Enter and
  only noticing resizes on the next command. The alternate screen keeps echoed commands
  out of scrollback. Only single-key mode asks for wheel events as arrow keys. If the
  first read fails, the viewer prints the full report on the normal screen for scrollback.
  A blocking read also has to wait for the focus retry.
  Background runs stream their logs and require an explicit `q` to dismiss the result
  because Enter typed during a run can still be waiting in the input buffer. Without
  nonblocking input, two minutes without output or a state change pauses the
  viewer and offers to continue or quit. A quiet build can trigger the prompt too.
  The viewer never changes the run's recorded state.
  Revisit if Rex exposes nonblocking key input on Windows.
- Console programs started by a Rex server without a console can briefly open a window.
  Windows decides this when the parent creates the process. Hiding output or starting
  another console program to hide its children still leaves the first window. Rex's
  `rex.exec` and `rex.exec.start` have no option for `CREATE_NO_WINDOW` as of snapshot
  3157. We leave process creation to Rex so it keeps the pipes, exit status and lifetime
  of the actual command.
  **Fixed in Rex** (checked 2026-12-16). A console program that reports its own console ran
  under a private server of each build, started without a console. It had a console window of
  its own in preview.3 and snapshots 3157, 3201, 3210, 3308 and 3317, and a console without a
  window in 3365 and 3383. That held for `rex.exec`, `rex.exec.start`, detached commands,
  children of `cmd` and `git`, and a command run during config load. On a visible
  desktop the windows showed on the builds up to 3317. A server started over SSH, or
  by the Windows service, runs in session 0, where no window reaches the desktop, so seeing
  none there proves nothing. Newer preview builds and stable weren't checked. What we do
  about it is in decision 41.
  **Rex 1.1.0-preview.1** (checked 2026-12-18; commit 02a71f8d, API revision 57). The same
  check on Windows 11 ARM64, with stable 1.0.1 as the control. Each build had a private server
  started without a console (a second run confirmed it: `AttachConsole` on the server's PID
  failed). Under the preview each program had a console without a window: through
  `rex.exec`, `rex.exec.start`, a detached command, a child of `cmd`, and a command run during
  config load. Under 1.0.1 each had a console window of its own, so the stable release still
  opens them. The servers ran in session 0, so only the program's own report counts. Children
  of `git` and a visible desktop weren't checked on these builds.
- Decision 34 adds a PowerShell loader alongside zsh, bash and fish.
- Windows now has a separate bootstrap with an inline reload (decision 33).
- Long paths and shares work within the limits measured above. clutch.rex doesn't set
  `core.longpaths` or `safe.directory` itself. The first would leave files in a checkout that the
  user's own Git can't handle, and the second is the user's word that a share is safe.
- Not checked: a Windows in another language (the texts for a missing file are learned at
  startup from two names that can't exist, and a listing's link tag is read by shape), a command
  line past `cmd`'s 8191 characters (a background run's is a few hundred), a share on another
  machine or on a server that isn't Windows, a mapped drive letter, two machines that contend for
  one root, Windows with `LongPathsEnabled` on past what is measured above, and the native helper
  with long paths or shares.
- The library reads directories through Rex's Lua, where opening a directory succeeds. Under a
  standalone Lua on Windows it doesn't, so Windows is tested under Rex only.
- Starting git costs more on Windows. The config-load test files that build git fixtures inside
  the load ran to Rex's 5-second limit there (`strict_read_spec` took 4.4 to 5.2 s: run alone
  it passed four times and was stopped once, and it was stopped in three of six runs of the
  whole suite; `strict_load_spec` was stopped each time). Both suites have since been split
  by fixture for Windows CI (decision 31). What `security.strict_lockfile` costs a real
  config load on Windows wasn't measured.

**Revisit if:** Rex's Lua gains file operations (each of these would be a call in place of a
process) or a Windows installation behaves differently
from the systems tested here.

## 29. `Fs.mkdir` doesn't trust the uutils `mkdir`

**Status:** Active (2026-12-11)

**Goal:** Of any number of callers that create the same directory at the same moment, exactly
one is told it made it, on every system. Four things rest on that: the claim a promoted
checkout is renamed over (`Fs.rename_noreplace`), a background run's id directory
(`Job.reserve`), the temp directory a shell hook snapshot is written in, and the private git
directory of a forced update.

**What we measured:**
- Ubuntu's `/bin/mkdir` is the uutils one since 25.10 (26.04 has uutils coreutils 0.10.0). Six
  processes there creating one directory at once: more than one succeeded in 786 of 1000
  rounds. (Another session measured 2267 of 3000 on such a system, and 0 of 3000 with GNU
  coreutils.)
- The cause is in its source (`src/uu/mkdir/src/mkdir.rs`, 0.10.0): it asks whether the path
  exists, then creates it, and treats a creation that failed as a success when the path is a
  directory by then (`Err(_) if path.is_dir()`). Without a race the first check fails it
  correctly, so nothing looks wrong when it is tried by hand.
- On the same system GNU's `mkdir` is installed as `/usr/bin/gnumkdir` (the package
  `gnu-coreutils`, which `coreutils-from-uutils` pre-depends on): exactly one success in 1000 of
  1000 rounds. Perl's `mkdir` (`perl-base`, an essential package): 1000 of 1000.
- uutils' `ln` and `ln -s` there: exactly one success in 1000 of 1000 rounds, so the hard link
  that claims git's `index.lock` is not affected.
- BusyBox's `mkdir` (Alpine, BusyBox 1.38.0): exactly one success in 1000 of 1000 rounds. It
  answers `--version` with `unrecognized option: version`, its name, and a usage line (exit 1);
  macOS answers `illegal option -- -` and a usage line (exit 64); GNU 9.7 with
  `mkdir (GNU coreutils) 9.7` (exit 0).
- With the fix, on Ubuntu 26.04 (in a container, as an ordinary user): `Fs.mkdir` picks
  `/usr/bin/gnumkdir`, and all 66 test files pass under LuaJIT and under Lua 5.4, as does the
  bootstrap test under LuaJIT. With the check for uutils turned off, the race test fails in its
  first round with four winners.

**Options considered:**
- Record the limitation and leave `Fs.mkdir` as it was. Rejected: under it two runs can reserve
  one id, and a checkout can be promoted over a directory that something else created.
- Always create with perl. Rejected: a system without perl (Alpine, a BusyBox image) has a
  `mkdir` that keeps the promise, and would lose it.
- A file lock around the creation (`flock`). Rejected: it orders clutch.rex's own processes
  only, and promote's promise is about anything that appears at the path.
- Prove the directory is ours afterwards, with a file created exclusively inside it (the
  shell's `set -C`). Rejected: promote renames the checkout over its claim, which must be empty
  for that, and removing the proof first lets a slower caller prove the same.
- **Ask `/bin/mkdir` what it is, once. Where it is the uutils one, create with `gnumkdir`, else
  with perl, else refuse.**

**Decision:** As in the last option (`Fs.mkdir_command`). `/bin/mkdir --version` is run the
first time a Lua state needs such a directory: GNU's and the uutils one answer with their name,
BSD's and BusyBox's reject the option and say so, and nothing is created either way. On a
uutils system with neither `gnumkdir` nor perl, `Fs.mkdir` creates nothing and says what to
install (`Fs.NO_MKDIR`). `/bin/mkdir` is used only after it has answered as one that is known:
GNU's version line with exit code 0, or a refusal of the option with a usage line from macOS
and the BSDs ("illegal option", "unknown option") or from BusyBox (its name). Anything else is
not an answer: the command couldn't be started, ran out of time, ended without a word, or
said something else (the loader's complaint about a missing library, a version line with no
name in it). That call uses `gnumkdir` or perl, or creates nothing when there is neither
(`Fs.UNKNOWN_MKDIR`), and the next call asks again. (Review, 2026-12-11: the first version
kept `/bin/mkdir` after a question that failed, and the second took any words without
"uutils" in them for a safe `mkdir`, so a uutils `mkdir` that failed to start properly once
was trusted from then on.) So nothing falls back to a `mkdir` that wasn't identified. Nothing else in the library runs `mkdir` to create a directory
that must be its own.

A caller cleans up only a directory it created: a forced update removed its private git
directory after `Fs.mkdir` had refused it, which would have deleted another run's (the same
review). It now removes it only once the `mkdir` succeeded.

**Trade-offs:**
- One more process the first time a Lua state calls `Fs.mkdir`.
- The uutils `mkdir` is recognized by its name, and a `mkdir` is trusted by its answer.
  Another `mkdir` with the same flaw that answers like a known one is not caught, and a uutils
  release that fixes it is still bypassed, which costs nothing. A `mkdir` nobody listed (one
  that is neither GNU's, a BSD's, nor BusyBox's) is never used, even when it is exclusive: such
  a system needs `gnumkdir` or perl.
- On a uutils system without `gnumkdir` and perl, everything that reserves a directory fails
  with that message: starting a background run, an install's promote, a forced update, and a
  shell hook snapshot. Ubuntu installs both.
- On Alpine `Fs.mkdir_command` picks `/bin/mkdir` (BusyBox's). The race above was
  run by hand because Alpine has only `/usr/bin/test`. Decision 40 fixed that
  lookup and added the race test to Alpine CI.
- `tests/fs_mkdir_spec.lua` races six processes for 40 directories with the command the system
  gets, and with perl's and GNU's where they exist. It fails on Ubuntu 26.04 when the check for
  uutils is turned off. Under Rex this was run on macOS only: there is no Rex in the Ubuntu
  container.

**Revisit if:** another system's `mkdir` turns out not to be exclusive (the race test fails
there), or Rex's Lua gains a call that creates a directory and fails when it is there.

**Revisited 2026-12-21.** Rex 1.1.0-preview.2 has `rex.fs.mkdir`, which returns true for a
directory that is already there. So `Fs.mkdir` never uses it, and everything above stands
([decision 50](#50-ask-rexfs-what-is-there-and-create-one-directory-with-it)).

**Revisited 2026-12-22.** In Rex 1.1.0-preview.3 it can be told to be exclusive, and exactly one of
four scripts racing for each of 1000 directories got it. `Fs.mkdir` now asks Rex first, once Rex has
shown that it does as it is told (decision 50). Then it takes no `gnumkdir` and no perl. Everything
above still holds on any other Rex, and for a directory under a checkout's `.git`.

## 30. A plugin's name is one name in any letter case

**Status:** Active (2026-12-11)

**Goal:** Clean never removes a configured plugin's checkout, and a spec means the same on
every machine.

**What we found:**
- A directory in the plugin root was matched to a plugin by comparing names as written. macOS
  and Windows ignore case in names by default, so there the directory `Example.rex` is what
  the plugin `example.rex` loads from, while clutch.rex said the plugin wasn't installed and
  listed `Example.rex` for Clean. Clean then removed the plugin's checkout, with anything in it
  that wasn't pushed (found in review of the Windows runtime, 2026-12-11).
- Reproduced on main on macOS (APFS, which ignores case by default): with `Example.rex` on disk
  and `example.rex` in the spec, the plugin read as not installed and `Example.rex` was in the
  clean list. `tests/name_case_spec.lua` fails there on all three of its tests.
- The same reading let a plugin be named `SHELL` or `Clutch.rex`, which on those systems is the
  loaders' directory or clutch.rex's own, and let two plugins be `Foo` and `foo`, which share
  one directory there.
- Whether names ignore case belongs to the filesystem, not the operating system: a Mac volume
  can be formatted to tell names apart, and Linux has filesystems and directories that don't.

**Options considered:**
- Compare names without regard to case on Windows only. Rejected: it leaves the Macs, where
  the same loss happens.
- Compare without regard to case on macOS and Windows. Rejected: wrong for a volume that tells
  names apart, where `Example.rex` really is another directory and the plugin would read as
  installed with nothing at its path.
- Find out once whether the plugin root ignores case (a probe file written and read back under
  another spelling). Rejected: a write on every config load, and nothing to write to before
  the first install.
- **Ask the filesystem about the one name in question, and make the rules about names the same
  everywhere.**

**Decision:**
- A directory is a plugin's when it is spelled as the plugin's name, or when it is spelled in
  other letter case and opening the plugin's own path succeeds (`Spec.update_state`). Where
  names ignore case that path is the directory; where they don't, nothing is there. One
  `io.open`, no process, and only for a plugin no directory is spelled like. A link whose
  target is gone can't be opened under any name, so for that one the link itself is looked
  for (one process).
- Clean gets less than "every directory that isn't a plugin's" (second review, 2026-12-11). A
  directory spelled in other case than a plugin's name is never listed while none is spelled
  like the name, whether or not the open succeeded: an open that failed says only that it
  failed (an unreadable directory looks the same as none), and removing a checkout can't be
  undone. It is a stray once a directory spelled like the name is beside it, which only a
  filesystem that tells the two apart can hold. So where names are told apart, the old
  directory of a respelled plugin goes at the first Clean after the plugin is installed under
  its new spelling (Sync installs, then cleans), as for any rename.
- Resolve the entire list of names before starting a named management operation.
  Match through `Spec.fold_name` and use each configured spelling once, including
  for approval, build and pin records. A typo must stop even a mixed list, since a
  partial Sync could still remove directories. Install and Build reject a request
  that names clutch.rex itself. Its checkout has its own update path.
- Two plugins whose names differ only in letter case are refused on every system: the second
  is ignored with an error (`Spec:add_fragment`). One plugin may be respelled.
- The ignored one keeps what it has (the same review): its directory is never listed for
  Clean, and its lockfile entry isn't dropped (`Spec.refused`). On a filesystem that tells
  names apart both were installed until this became an error, and the next Sync would
  otherwise have removed a checkout the user still has in their spec.
- `shell`, `clutch.rex`, and the name of clutch.rex's own directory are reserved in any letter
  case on every system (`validate_name`), and a directory with such a name is never listed for
  Clean, whatever the filesystem.
- The lockfile, the build records, and the shell hook approvals stay keyed by the name as
  written. For the lockfile that is the rule it already has for a URL: an entry whose URL
  differs from the spec's is not used, and a name derived from the repo changes its case
  together with the URL, so an entry found by ignoring case would fail that check in the
  common case and pass it only for an explicit `name`. What a respelling does instead
  (`tests/name_case_spec.lua`): where names ignore case the checkout stays on its commit, an
  Install moves nothing, and the next lockfile write records that commit under the new
  spelling; until then `security.strict_lockfile` refuses to load the plugin, for want of an
  entry. Where names are told apart it is a rename: a new clone, at the commit a plugin
  without an entry gets.

**Trade-offs:**
- On a filesystem that tells names apart, two plugins named `Foo` and `foo` used to work and
  are now an error; one of them needs a `name`. That spec never worked on a Mac or on Windows.
  It is a change that breaks such a config: the ignored plugin stops loading until it is
  renamed, and giving it a new `name` is a rename like any other (a new clone; its old
  directory is then a stray, so work in it has to be moved by hand first).
- A stray whose name is a plugin's in other case stays until the plugin is installed under its
  own spelling. If that never happens (the install keeps failing), it stays for good and has to
  be removed by hand.
- A plugin whose repo is called `Shell` or `SHELL` needs a `name` everywhere now, not only
  where it would have collided.
- After a plugin's name is respelled, its build record and shell hook approvals start anew
  under the new spelling: a plugin with a `build` is built again, and its shell hooks are
  approved again. Its lockfile entry follows as described above; on a filesystem that tells
  names apart the pin is lost with the old name, as in any rename.
- Whether a plugin's directory is under the plugin root is still decided by comparing paths as
  written (in lower case on Windows). A `dir` that reaches into the root through a path
  spelled in other case on a Mac isn't recognized.
- Not run on a Linux directory that ignores case (ext4 with `casefold`): the rule doesn't
  depend on the system, and the tests' own check for an ignoring filesystem would take that
  branch there. Run on macOS (ignores case), Ubuntu in a container (tells names apart), and
  Windows.

**Revisit if:** a plugin's records should follow it through a respelling (the lockfile would
need an identity for a repository that survives its URL changing case), or a filesystem
turns up where a name opens a directory that the listing spells differently for another reason
(Unicode normalization: plugin names are ASCII, so that needs a name rule change first).

## 31. Windows CI runs the Rex tests on a private named pipe

**Status:** Active (2026-12-11)

**Goal:** Exercise the native Windows runtime on every pull request.

**Decision:** Run a separate Windows job with the SHA-256-checked CLI zip from the Rex
release manifest. A download failure fails the job. Git Bash can rewrite paths and arguments,
so native Python starts Rex directly. The runner puts its config, data, state and fixtures
in one fresh directory and uses a unique pipe for the server, tests and shutdown.

Each marked config load runs alone first under `rex config check`,
with the same five-second limit as a user's config. Each of the five fixtures previously in
`strict_load_spec` and `strict_read_spec` gets its own load. The shell hook management test
from `clutch_spec` runs under `rex do` like the other management tests.

On Windows 11 ARM64 with Rex 1.0.1, the six config loads took 0.63 to 3.26 seconds in
one serial run. A concurrent suite pushed the strict tests past five seconds in review.
Run one suite at a time.

The [first hosted Windows x64 run](https://github.com/kevinswiber/clutch.rex/actions/runs/48929609220/job/150488373383)
passed all 43 files with Rex 1.0.1. The runner measured these times including CLI startup.

| Config file | Seconds |
| --- | ---: |
| `clutch_spec.lua` | 0.52 |
| `strict_load_files_spec.lua` | 1.97 |
| `strict_load_spec.lua` | 1.80 |
| `strict_load_status_spec.lua` | 1.47 |
| `strict_read_active_spec.lua` | 2.30 |
| `strict_read_spec.lua` | 2.08 |

Target at most 2.5 seconds per config file on hosted Windows x64. This leaves half the
five-second limit for variation. One run gives us a baseline, so use the target to decide
when to split a fixture. Rex still enforces the five-second limit.

A five-minute limit per file leaves room for slow Git fixtures. Each file writes to its
own log so a descendant holding stdout open cannot block the runner. On timeout, the
runner prints the partial log, records a failure and continues with the next file. On exit the
runner requests shutdown through the private pipe if the server is running. If the server
still hasn't exited after 15 seconds, the runner uses its child process handle to terminate
and reap that server and reports failure.

**Parallel scripts (2026-12-16).** In the [Windows job for #60](https://github.com/kevinswiber/clutch.rex/actions/runs/49878682668/job/153708103326),
the 19 config files took 16 seconds together. The other 77 files took over 11 minutes.
Run config checks, `promote_spec.lua` and `win_bootstrap_spec.lua` alone first.
The bootstrap starts nested config checks. With concurrent Git for Windows processes
using different temporary directories, the promotion test saw a junction target change
from a drive path to a `/tmp` path in `ls` output. Running it alone preserves the
exact before-and-after comparison. Shut down the serial server before starting up to three
workers in the same CI job. Each worker has a private server, pipe, home, state,
temporary directory and logs. Workers take the next script as they finish a file.
The local default remains serial. Use `-j 3` to reproduce CI or `-j 1` to debug.

**Trade-offs:** Parallel scripts compete for CPU and disk. The runner runs new files by default
and reports a failure for any selected file that fails. The only file exclusions are the standalone
bootstrap and action timeout tests, the Unix mkdir probe and the Unix lock handshake. Naming a file
explicitly runs it even when excluded. Failed runs keep their logs and fixtures for inspection.

**Fixture portability:** Split the lazy read and build tests by fixture too. Prepare the
checkout and its pin directly for strict reads. Keep `install.missing` in a config check
and run script operations under `rex do`. These changes keep unrelated management work
out of the timed config load.

Directory link tests use junctions on Windows. Git fixtures stage mode 120000 in the
index so Git can check links out in its native representation, including plain files
containing link targets with `core.symlinks=false`. Shell tests use Git's tools to avoid
starting WSL. Tests inject failed reads and directory listings at `io.open` and `Win.list`
on Windows and use Unix modes elsewhere. A held file blocks deletion in the partial Clean test. Windows lock
loss tests close the fixture helper's stdin by handle because its lock file has no PID.

The Windows job now tests the Windows bootstrap through a nested config check and the
private server. It also compares the recorded worker PID with the process handle from
starting that worker and checks for exit after waiting for it (decision 33).

**Revisit if:** Script contention causes timeouts or another script needs an idle machine.

## 32. Keep key bindings current on Rex servers that hash files

**Status:** Active for compatibility (2026-12-11, revisited 2026-12-15 and 2026-12-22)

**Goal:** After a config reload, every Rex client has the keys and actions the config now gives,
whoever asked for the reload: a background run, `rex config reload` in a terminal, or the app.

**Revisited 2026-12-15.** Rex server `1.0.2-snapshot.3291` hashes the keymap the config
produces. In a config without clutch.rex, changing a binding in a file loaded with `dofile`
changed the hash in `server.status`, `client.keymap` and the `keymap_changed` event. Restoring
the binding restored the hash. On `1.0.2-preview.3` and `1.0.2-snapshot.3210` the binding
changed and the hash stayed the same. We haven't established the first build with the fix.

We also tried a lazy plugin with its action and key declared in the spec. Only its directory
and a README appeared between loads. With `Source.publish` stubbed out, both servers added
the key to `client.keymap`, but only snapshot 3291 changed the hash. With the record enabled,
both changed the hash.

Keep the searcher and the registration record for now. Lua has no documented way to tell
which hash the server uses while the config loads. `rex.call` can't reach `server.status` then,
and the CLI on `PATH` can be a different build. On servers that hash the keymap we still pay
for an extra metadata read and for recording, hashing and publishing registrations.

`tests/config_hash_spec.lua` changes a binding through each kind of file clutch.rex loads.
On both kinds of server the old key must disappear, the new one must appear and the hash
must change. A trailing comment in `init.lua` tells the test how the server treats comments
in loaded files. Only a server that hashes files should report a change for that edit.

**Original measurements** (Rex server 1.0.2-snapshot.3148, Rex for Mac 1.0.1 build 2383):
- Rex gives each load of the config a hash and sends it to every client after a reload (the
  `keymap_changed` event). Its API reference says a client can keep its keymap when the hash is
  the one its last `client.keymap` result had.
- The hash covers the config file and the files Rex's own module searcher reads for `require`
  (the second `package.loaders` entry, which looks where `package.path` says). A comment added to
  such a file changes it. A file loaded with `dofile`, `loadfile`, or `loadstring`, or found by a
  `package.loaders` entry of the config's own, isn't in it: changing one left the hash as it was.
- clutch.rex found plugin modules with its own `package.loaders` entry and compiled them, the
  `plugin/*.lua` files, and the spec files with `loadfile`. **Plugins: Sync** installed a plugin
  that defines three actions and binds a key, and reloaded: the server had the actions and the
  key, the hash was the one from before, and Rex for Mac asked for no keymap (the server's log
  has no `client.keymap` after that reload). The key did nothing until the config was reloaded
  from the app.
- Ten reloads of an unchanged config from the CLI: ten `keymap_changed` events, and no
  `client.keymap` from the app. After a reload the app starts itself it always asks.
- A self-update's reload did change the hash, and the app asked: clutch.rex's own modules are
  found through `package.path`.
- A config can call Rex's searcher itself. With `package.path` set to one file's path (no `?` in
  it) it returns that file compiled and not run, `setfenv` works on the chunk, and the file is
  in the hash. Called after the config load (from an action) it still compiles the file, and
  the hash stays as the load left it.
- With plugin and spec files compiled that way, the hash changes when a run installs a plugin
  and when a spec file, a plugin's module, a `plugin/*.lua` file, or a plugin's metadata file
  changes. It stays the same across a reload that changed nothing, and when a file that nothing
  loads changed (`tests/config_hash_spec.lua`).
- That isn't all of it (found in review of the first version). A plugin whose actions and keys
  are declared in its spec gets them once it is installed, and no file is read then that wasn't
  read before: **Plugins: Sync** installed one, the server had its action and key, and the hash
  was the one from before, for a lazy plugin and for one that loads at startup. The same goes
  for everything else that decides what a plugin gets: a `cond` that turns true, a build that
  ran, a `config` function in the spec that runs once the plugin's directory is there.
- What the hash takes in from the searcher is each file it read, in order: its path and its
  bytes. The same bytes at another path give another hash, and so does reading a file twice. A
  file that doesn't compile counts with its bytes. A missing file and a directory count for
  nothing. Nothing else a config does reaches the hash.
- The searcher looks a relative path up in the server's working directory, where `loadfile` and
  `io.open` look, and the hash is the one the absolute path gives.
- A record kept in one file that every load rewrites doesn't hold (found in review of the
  second version). Loads share the state directory: two servers, or a server and
  `rex config check`. One that replaces the file between this load's write and Rex's read gives
  Rex its record, and when that is the record of this server's last load, the hash stays: a key
  went from `ctrl+cmd+5` to `ctrl+cmd+6` and its argument from `one` to `two` with the hash
  unchanged. Once is enough.
- The order things are registered in counts (found in review of the third version). Rex tries
  the bindings of a key in the order the keymap gives them, which follows the order they were
  registered in. Two plugins bound the same key, and a `priority` that the spec computed turned
  them round: the keymap had them the other way round, and a record with its lines sorted gave
  the same hash.
- Rex's Lua walks a table with `pairs` in the order it was filled, the same at every load. So
  a load of the same config does everything in the same order, also where the handlers go
  through the lazy plugins and a plugin's modes that way.
- Rex's Lua has no hash function. SHA-256 from the system's tool starts a command, and
  `shasum` on macOS is a Perl script. SHA-256 in plain Lua arithmetic takes about 4 ms for each
  1000 bytes under Rex (2 ms for a record of 500 bytes, 30 ms for one of 8000).

**Options considered:**
- Leave it to Rex: ask for a hash of what the load registered instead of the files it read.
  Worth asking for, but until then every first install ends with keys that don't work.
- A stamp: each run that changed something writes a small Lua file to the state directory, and
  `setup()` loads it with `require`. Rejected: it covers only clutch.rex's runs (not an edited
  spec or `dev` plugin followed by `rex config reload`), it runs a Lua file from the state
  directory in every config load, and the hash would say that a run happened, not that what was
  loaded changed.
- Put each plugin's module directory on `package.path` and let Rex's `require` find the
  modules. Rejected: clutch.rex's `package.loaders` entry decides what may be read (a plugin
  held back for a build, `strict_lockfile`, lazy loading), and a path entry lets `require` read
  a plugin's modules past all of that.
- **Compile each file through Rex's searcher**, from the places that compile one now.

For what isn't in a file (whether a plugin is installed, built, and wanted):
- Have the searcher read a file out of each installed plugin's checkout (`.git/HEAD`).
  Rejected: it says that a git checkout is there, and nothing about a plugin in a plain
  directory, a `cond`, a plugin held back for a build, or `strict_lockfile`. Each of those
  would need a file of its own to be found.
- The stamp again, written by runs. Rejected for the same reasons as above.
- **Record what the config load did for each plugin, and have the searcher read a file that
  stands for the record.** It covers every reason at once, also ones nobody listed, because it
  says what happened and not why.

For the file:
- One file with the record's text, rewritten when it differs. Rejected: see the race above. It
  also wrote what a spec passes to a key or a setting to disk, readable by other users, which
  for a value the config computes is the only copy on disk.
- One file for each load, under a name of its own. Rejected: the hash takes in the path, so
  every reload would change it.
- **One file for each record, named after the record's SHA-256 and holding only that.** A name
  says what is in its file, so no load can change what another one reads.

**Decision:** The last option of each list.
- `clutch.core.source` has it. `Source.load(file)` is `loadfile(file)` by way of the host's
  searcher: `package.path` is set to the file's path for the one call and put back. Where the
  searcher gives no chunk (there is none, the path has a `;` or a `?`, the file doesn't
  compile), it calls `loadfile`, so errors are the ones `loadfile` gives. A relative path (a
  plugin given as `./name`) goes to the searcher as it is.
- The loader uses it for plugin modules and `plugin/*.lua` files, and the spec reader for
  imported spec files. When strict locking or revision approval checks a file's bytes, the
  loader compiles those bytes itself (decision 24).
- A plugin's metadata file (`clutch.lua`) is still compiled from the bytes that were read and
  checked, in its sandbox. `Source.note(file)` then has the searcher read the file too, and
  drops the chunk without running it.
- JSON manifests cannot be compiled by the searcher. In JSON modes, visit
  suppliers in name order and record the SHA-256 of the accepted bytes with
  `Source.did`. The published file contains only the digest of the record.
- `Source.did(what, plugin, ...)` records one line for each thing the load does for a plugin
  that depends on more than the files: the handlers for each mode, setting, action, and key
  they register (with its name and arguments), the loader for each `init` it runs and each
  plugin it loads. A table is written with its keys in order and a function as the word. The
  lines stay in the order things happened: that order is part of what the load did.
- `Source.publish(dir)` takes the SHA-256 of the lines (`clutch.core.sha256`, plain Lua: no
  command may start here), and has the searcher read
  `<state_dir>/config-load/<that SHA-256>.lua`, a file of comments that holds the same SHA-256
  and nothing of the record. It writes the file only when it isn't there or says something
  else. Two loads that did the same write the same bytes; two that didn't write two files.
- Nothing is removed while the config loads: listing a directory starts a command, which on
  Windows takes tens of milliseconds. A run removes every file named like a record before it
  asks Rex for a reload (`Source.prune`, from `Script.reload`), and the load that follows
  writes the one it needs. A load whose file goes that way before Rex read it writes it again,
  up to three times; one that needs its file later writes it at its next load.
- The loader publishes at the end of `Loader.startup`, and again after a load the config asks
  for later (`require("clutch").load`), when something new was recorded. A load that recorded
  nothing reads no file. A standalone Lua and a `rex do` script have no such hash and write
  nothing.
- When the config runs `setup()` in a coroutine, Rex 1.0.1 still hashes files read there.
  Restricting publication to the main thread left the hash unchanged when a newly installed
  plugin gained its spec's key. Publishing the record alone missed a binding changed inside
  a checked module. So what feeds the hash is decided apart from the main-thread check in
  decision 24. `setup()` in a file, on any stack, turns it on for checked files, and the
  record asks Rex (below).
- A config can call `setup()` on one stack and first `require` a lazy module on another
  ([#94](https://github.com/kevinswiber/clutch.rex/issues/94)). On Rex 1.0.1 the binding
  changed but the hash stayed the same whether the coroutine ran `setup()` or `require`.
  Once `setup()` ran in a file, give Rex checked files through `Source.note` on either
  stack. Discard the searcher's chunk and run only the verified bytes.
  `tests/config_hash_spec.lua` checks the binding and hash together across both changes
  and an unchanged reload.
- Publish the record on any stack while Rex loads the config
  ([#109](https://github.com/kevinswiber/clutch.rex/issues/109)). It used to need the frame
  that called `setup()` on the stack. On Rex 1.0.1 a lazy plugin with no Lua files, loaded on
  another stack, added the key from its inline `config` and left the hash as it was. That
  happened with `setup()` on the config's own stack and the load in a coroutine, and the
  other way round.
  - A stack can't tell a coroutine of the config from one of an action, and a chunk compiled
    from a string has any name it was given. So ask Rex, and nothing else.
    `pcall(rex.modes)` succeeds while the file loads and fails later. The call only lists the
    modes, and Rex's Lua reference documents both answers. On 1.0.1 and 1.1.0-preview.3 it
    succeeded on the config's own stack and in a coroutine. It failed in an action, a
    coroutine of an action, and a key press on both, and in a config timer on the preview.
    One call took less than 0.1 ms with 30 modes.
  - We tried `rex.set`, `rex.action` and `rex.mode` without valid arguments first. They tell
    the two apart too, but each adds an error to the config.
  - Only the record asks this. A file check is still skipped on the config's own stack alone
    (`Loader.in_config_load`, decision 24).

**Trade-offs on servers that hash files:**
- This leans on things Rex doesn't document: that the second `package.loaders` entry is its
  searcher, that the searcher takes a `package.path` that is one file's path, and that the hash
  covers what it reads. If one of them changes, files are compiled with `loadfile` again or the
  hash stops covering them: the app keeps old keys after a run, as before, and nothing else
  breaks. `tests/config_hash_spec.lua` fails then.
- What a plugin or the user's own config loads another way still isn't in the hash: a file
  loaded with `dofile`, `loadfile`, or `load`, and a data file that `setup()` reads to decide
  keys. The operations and plugin guides recommend `require` for compatibility.
- A lazy module first loaded after the config returns has no effect on that load's hash.
  Its spec can declare the keys and actions that trigger the load.
- A load inside a lazy `require` after `setup()` isn't published by itself. When a module
  that the config requires loaded a plugin with no Lua files, 1.0.1 added the key and kept the
  hash. A call to `require("clutch").load` after that `require` publishes it.
- Any change to a loaded file changes the hash, also one that changes no key (a comment). Every
  client then fetches its keymap once more than it needed to.
- A file whose path has a `;` or a `?` in it isn't covered: `package.path` can't name it. That
  includes the record's file when the state directory has one.
- The Lua metadata file is read twice. JSON uses the selected bytes for the
  digest and the decoder.
- A coroutine started by an action can look just like one started by the config.
  Rex's searcher can read and compile a checked file again after config load, when the
  hash is already settled. No record is written then, also when that coroutine calls
  `setup()`. The per-file checks stay as they are.
- A config load now writes a small file, `rex config check` included, when it did something
  for plugins that no file in the directory stands for. When it can't be written, the load
  warns and the hash covers the files only, as in the first version.
- Every config load that did something for plugins computes a SHA-256 in Lua: a few
  milliseconds for a usual config, about 4 for each 1000 bytes of record.
  JSON modes also hash the manifest bytes within the budget in decision 16.
- The first load that has something to record starts a command to make the directory. No
  other load starts one for the record.
- The directory gains a file for each different thing a load did since the last run: an edited
  spec reloaded by hand, a `rex config check`. Each is some 400 bytes, and the next run that
  reloads removes them.
- Three removals in a row that each fall between this load's write and Rex's read leave the
  hash without the record, with the warning.
- The record's order leans on Rex's Lua walking a table in the order it was filled. A Lua that
  walked one differently from load to load would register lazy plugins' keys in another order
  each time, and the hash would change with every reload, as the keymap then would.
- The record can't tell one function from another: a key bound to another function of the spec
  leaves it as it was. The spec's file changed then, which the hash has.
- What a plugin's own code registers isn't recorded: its files are in the hash, and a plugin
  that decides its keys from something else is the case above.
- Not run on Windows.

**Revisit if:** Rex exposes the hash behavior to config-load Lua, or every supported server
hashes the keymap. In the first case, skip the workaround where Rex handles it. In the second,
retire the searcher calls for hashing, the records and their cleanup, and the plain Lua SHA-256.
Keep the plugin loader's eligibility checks, the metadata sandbox and the binding tests.

## 33. First install and interrupted runs on Windows

**Status:** Active (2026-12-12)

The [Windows bootstrap](windows.md#automatic-install) starts Windows PowerShell detached
with a fixed script. No shell or Git command runs synchronously during config load.
The destination travels in an environment variable. Git clones into a unique hidden sibling
so a concurrent load cannot import half a checkout. `Directory.Move` refuses an existing
destination. Only the winner requests a reload. If the move fails, clear the read-only
attributes Git set on that clone's pack files and delete its own staging directory with
`Directory.Delete`. Never sweep other `.bootstrap-*` directories, since another clone may
still be using them. A crash or cleanup failure can leave one behind. The detached script
logs the failing step and time to `bootstrap.log` in the default state directory. A
destination that already has the entry point counts as a competing install. An empty
directory or other obstruction still counts as a failure.

The script looks for Rex in `REX_BIN_DIR`, the installer directory, then PATH. It invokes
`--autostart=false config reload` directly, so it needs neither a batch file nor permission
to run a downloaded PowerShell script. Decision 3's custom listener limitation applies.
If the server is still starting or PowerShell is restricted, users can reload or install
manually. A missing explicit development checkout is an error.

A detached launcher can die while its child keeps working. The worker records its own PID.
A background run asks its Rex server for it (2026-12-22, below). Without an answer, and for a
run started by hand, the worker asks a Windows PowerShell child for its parent PID through CIM.
It waits up to 30 seconds for that answer. It asks once per run and nothing limits a run,
and a run without a recorded PID can never be found dead. A liveness check keeps its
five-second limit because a viewer waits for it. On 2026-12-18 the worker's lookup once
gave no PID on a hosted Windows runner while its limit was five seconds. That run was the
slowest of 29, so a timeout is the likely cause. The lookup now says why it has no answer.
Only a successful lookup that reports the .NET missing-process exception proves the PID
is gone. A failed or blocked probe, a missing PID and PID reuse all keep the run.
A crash before the worker records its PID can therefore still leave an unfinished record.
The viewer reads the record again after finding the exit file or detecting a dead
worker because the worker may have finished during either check. A run lost during reload already has a result. Report that
result and leave the reload outcome unknown. The viewer never writes back to the run.

Starting PowerShell costs hundreds of milliseconds and may flash a console when the app
server starts it (decision 28). Only workers and viewers check process IDs. The viewer
probes at five-second intervals and retains its quiet prompt. Server actions read the
recorded status and exit file. A busy action checks the current lock claim without a
PID lookup. A stale record can therefore still appear active in the menu or API.
Windows pruning runs in the worker outside the config and action time limits, with the
same one-day age threshold and protection for the latest run as on Unix.

**The server says which process the worker is** (2026-12-22). `server.whoami` describes the
connection that asks. On a named pipe its `principal.pid` is the PID of the process that opened
the pipe, which is the worker itself. The API reference has the field "usually", and says to use
it only for debugging because PIDs are reused. A reused PID already keeps a run here.

What we measured on Windows 11 ARM64 in a virtual machine, with stable 1.0.1 and snapshot 3718:

- The PID was the `rex do` process's on both, also for a script that the config load started.
- `server.whoami` took 0.1 to 0.3 ms (100 calls in a row). The PowerShell lookup took 500 to
  710 ms, the medians of two rounds of 15 on each build. Starting PowerShell alone was 230 to
  280 ms of that. `NtQueryInformationProcess` in place of CIM was no faster (660 to 760 ms).
- A repeat Sync of one plugin without a helper, in ms after the run was reserved. Medians of 10,
  two rounds of each, taken in turns:

| | PID recorded | First progress line |
| --- | --- | --- |
| 1.0.1, PowerShell | 738, 729 | 1243, 1193 |
| 1.0.1, server | 195, 221 | 736, 790 |
| 3718, PowerShell | 982, 986 | 1883, 1940 |
| 3718, server | 275, 198 | 1549, 1119 |

The PID is only right when the server is on this machine. A script can also reach a server over
`ssh`, where the other end may see a process of its own (not tried), and a script can't see which
address its CLI was given. So `Job.start` decides. It passes `local_server=true` when the address
is a named pipe, or when there is none and the CLI takes this machine's default server (decision
3). Both builds refuse a pipe address with any host but `.`. A run started by hand isn't told, so
it still starts PowerShell. An answer without a PID, for another kind of client, or over another
transport is no answer, and the worker goes on to PowerShell. The native helper still comes first
when there is one.

*Considered:* A program that Windows ships and that prints its parent's PID. That is another
process to start, and this starts none. Having the launcher hand the PID over: `cmd` doesn't know
its child's.

**Revisit if:** Rex supplies process identity and liveness to Lua, `server.whoami` stops giving the
PID, a script can tell where its server is, or Rex provides a first-run installation mechanism.

## 34. PowerShell hooks run from encoding-checked snapshots

**Approve All Hooks** pins the current files for all shells, including PowerShell.
The spec setting `shell = true` trusts future changes for all shells as well.
This includes existing configurations. A user can opt into just PowerShell with
`shell = { powershell = true }`. Either form of `false` disables the corresponding hooks.
For an opt-in, each sync takes a fresh snapshot without writing a permanent approval.
Reading the checkout directly would let an edit change the encoding after the check.
Discovery, review, approval, revocation and pruning use the same records and operation
lock as the other shells (decision 15).

Users add one dot-source line from `Shell.snippet` to each profile they choose. The line
names the configured loader by absolute path and doubles embedded apostrophes. PowerShell
also treats curly quotes as delimiters. For paths with non-ASCII or control characters,
the snippet encodes those bytes and literal percent signs and decodes them at runtime.
This keeps the line ASCII even in a profile read with a legacy code page. Moving the root
requires copying the line again.

The generated `init.ps1` dot-sources `hooks/<sha256>.ps1` relative to `$PSScriptRoot`
so functions stay in the profile's scope. It checks the literal snapshot path with
`Test-Path`. The loader respects the host's script policy.

**Constrained Language Mode allows the line.** The line for an encoded path calls
`[Uri]::UnescapeDataString`. This mode blocks .NET calls except on a fixed list of types,
and `[uri]` is on Microsoft's list for both 5.1 and 7. On the Windows ARM64 VM (build 26300),
PowerShell 7.6.11 and Windows PowerShell 5.1.26100.10248 loaded the approved snapshot into the
caller's scope from roots with ASCII, accented, apostrophe, curly quote, and percent escape
names. We turned the mode on in two ways: by setting `LanguageMode` in the session, and by
starting a runspace in it. A call to `[Math]` failed each time, so the mode was on. That VM
had no AppLocker rules, App Control was off for user-mode code, and the execution policy was
the user's `RemoteSigned`. So this says what the mode allows, not what a policy that enforces
it does. Microsoft says a policy also refuses to dot-source between scripts with different
trust levels, which we haven't tried.

Building the path from `[char]` casts works in the mode too. We kept the decoder because it
isn't blocked, and because lines already copied into profiles stay the same as the ones
Clutch shows. `tests/powershell_spec.lua` loads each kind of name in both modes and fails if the
line or the loader starts to use a type outside the list. The Windows bootstrap does use such
types (`[IO.Directory]`, `[IO.Path]`), and stops there in this mode. The manual install in
the Windows guide doesn't need it.

**Encoding is part of approval.** Review Hooks reads UTF-8. On the Windows ARM64 VM,
Windows PowerShell 5.1 used the system code page for an unmarked script. In Windows-1252
the second byte of UTF-8 `Ò` (0x92) becomes a closing quote, so text inside a string in
Review Hooks can become a separate command. PowerShell 7 and 5.1 both read UTF-8 with
a BOM correctly. The two versions can share a loader, so every PowerShell hook requires ASCII or
valid UTF-8 with a BOM on every platform. A fresh approval validates and hashes a
private copy of the bytes it read, even without a review. Sync also checks the bytes
before publishing a snapshot, so an old pin cannot re-enable an unsafe script.

Only the generated loader gets an added BOM. Rewriting snapshots would change the
approved bytes. Review Hooks notes one leading BOM and CRLF line endings after hashing
the original bytes. An embedded BOM or a lone carriage return stays visible and counts
toward the warning, since a lone carriage return can end a PowerShell line.

**Revisit if** PowerShell changes how profiles or dot-sourced files are decoded, a policy
that enforces Constrained Language Mode blocks the line or the loader, or users need a
portable profile line across machines with different plugin roots.

## 35. Each plugin gets its own egg

**Status** Active (2026-12-12)

The name comes from a clutch of eggs. We tried a T. rex gripping a cursor,
a mechanical C and a single hatchling. The hatchling gave us a way to show
several plugins together and explain what happens on first use.

The [First Use logo](brand/first-use.svg) shows lazy loading. One Rex plugin
has hatched, a second peeks out, and the third is still in its package. Leave
space between the eggs so each shell belongs to one dinosaur.

The README displays the artwork at 520 px wide with a 12 px corner radius to
echo the panes in Rex. The SVG embeds the original PNG and clips the outside
of the panel. That adds about 1.7 MiB to the checkout, but keeps the pixel art
intact and the corners transparent on light and dark pages without custom CSS.

**Revisit if** the eggs become hard to distinguish at smaller sizes or the
image slows down the README.

## 36. A detached job launcher prefixes the shell command

A plugin can register one executable on any platform. The original use is
suppressing console windows on Windows. The same prefix works for the Unix
`/bin/sh` argument vector. Only the Windows plugin needs a platform check.

Windows reconstructs one command line. Standard argument quoting works with
our `cmd.exe` invocation because every argument after the executable is
nonempty and contains neither whitespace nor double quotes. Values remain in
the environment. The launcher test protects that contract.

One path suffices. A callback that rewrote arguments or options could lose
detachment or the environment that carries the fixed command's operands.
Reservation, lock checks and server selection precede the wrapper. The viewer
still only reads files, and the worker still records its own PID (decision 33).

Rex can report a failure to start the wrapper. Once detached, only the wrapper
knows if the shell failed to start, so it gets the paths for that failure
record. A wrapper that dies without launching or reporting leaves an unconfirmed
run. Retrying could start a second operation. Automatic installation keeps the
built-in path because it precedes plugin startup.

Snapshot 3317 still opens a window for a detached command, and snapshots 3365 and 3383 don't
(decision 28), so hiding one needs no launcher on those two. Other builds in between and
since weren't checked. The API stays for builds that open windows and for launchers that do
something else.

On Rex 1.1.0-preview.1 a detached command opens no window either (2026-12-18, decision 28),
so a launcher isn't needed for that there. The API stays when 1.1 is stable too: windowless.rex
checks for it before calling it, and removing it gains nothing.

**Revisit if** no plugin registers a launcher any more. Until 2026-12-18 this named the fix
reaching stable. The paragraph above considers that case, and the API stays.

## 37. Choose the plugin installation when the focused session is remote

**Decision** (2026-12-14)

In Rex for Mac and Windows the desktop loads the palette action even when a
remote pane has focus. Both machines can have their own plugin configurations.
Focus tells us where the session lives. It cannot tell us which plugins the
user wants to change. Ask once at the start of a palette or key action by
default (`ui.host = "ask"`). Users who always want the focused session's
installation can set `ui.host = "current"` on the desktop. This skips only
the host question. It follows the same probe, identity checks and failure
path as confirming the session host. An unknown value warns and asks.
Local panes and API calls keep their existing behavior.

Put the focused session's host first and keep the desktop second. Enter
confirms the first row, so that order holds even when the session host is
unavailable. Otherwise a connection failure could turn the same keystrokes
into a Sync on the desktop.

The desktop keeps the pickers. It asks the session host's `clutch` action for
a count and the server and client identities over the app's existing
`rex.server(ctx.server).call("client.action", …)` connection. Count configured
plugins in memory so opening the picker needs no Git commands. A versioned
reply distinguishes a compatible Clutch from an older action returning status.
The choice lives only in this invocation's context.

Each remote request carries the original session and block. Rex supplies the
calling connection's client ID there. The receiving action checks that ID and
its own server instance before doing any work. It accepts named Clutch
operations and builds commands from its own config. It never takes a listener,
viewer command or checkout path from the desktop. Only the result comes back
to the picker. A lost reply can mean the operation already started, so never
retry it automatically or run it on another host.

The desktop choice preserves `ctx.server` and the restrictions in decision 3.
The remote choice runs jobs, hook review and approval, reloads and viewers in
the session host's Clutch installation. Its own `ui.pane` controls its viewer.
Keeping prompts on the desktop also lets each remote action finish without
waiting for the user to answer a menu.

On Ubuntu the viewer process had `REX_BLOCK` but no `REX_SESSION`. When the Mac
picker closed, focus returned to the pane underneath and the viewer's
`session.focus_block` failed with `session_id is required`. Pass the session
explicitly with `rex do -s` on both remote viewers. The new terminal supplies
its own block ID. In Rex for Mac the Ubuntu Log pane then kept keyboard focus
and closed with `q`.

**Trade-offs.** Opening the picker costs one remote request. The remote option
needs support on both hosts. An unavailable viewer falls back to a picker on
the same target, with the existing limits on reading long reports and hook
text. Revisit if Rex supplies a native host choice for configuration actions.

**Blocks on another host (2026-12-18, #79).** Rex 1.1 lets a session hold a
block that runs on another of the server's hosts (`rex split --host`,
`session.new_block{host = ...}`). We measured it on `1.0.2-snapshot.3416` with
two scratch servers and a `unix://` socket as the host's endpoint, then
repeated the main checks on a second pair:
- An action's `ctx` is the same for a local block and a host block:
  `block_id`, `client_id`, `origin` and `session_id`. There is no
  `ctx.server`, and nothing names the host. Of the calls we looked at, only
  `session.describe_block`, `list_blocks` and `view` carry it (`host`,
  `host_id`).
- Inside the action, `rex.call`, `rex.exec`, `rex.session.*` and a layer
  opened with `rex.session.new_layer` all act on the session's server. Of the
  calls we tried, only block methods (`rex.block(id):call(...)`) reached the
  host.
- From the CLI, which relays nothing, `rex.server(HOST)` raises and
  `rex.servers()` is empty. The only way we found to reach the far side is running
  `rex -S ENDPOINT` through `rex.exec`. Its action then sees a ctx with no
  session and a new client ID on every connection. The probe and identity checks above cannot hold there:
  the host doesn't know the session and block IDs, and the client ID check
  fails across connections.

Keep the behavior we had. A pane whose block runs on another host manages the
installation of the server that owns the session. The session, its keymap,
the palette and the actions belong to that server, and so do the commands and
viewers an action starts. Nothing in `ctx` says the block is elsewhere, so
asking would cost a `describe_block` call on every action. The remote
protocol above cannot be pointed at a block's host. The wrapper in
`actions.lua` decides by `ctx.server` alone. `tests/host_spec.lua` checks that
such a pane asks nothing, looks nothing up and acts only on this installation.

This gives up managing the block's host from that pane: its plugins, and the
shell hooks its shell loads. To manage them, open a session on that host, or
answer the host question from a pane of a session that lives there. As in any
local pane, pickers and viewers name no host.

Rex for Mac sends the same `ctx` (2026-12-18, app `1.0.2-snapshot.2468` with
its bundled server at `1.1.0-snapshot.3518`). We ran a probe action from the
palette and from a key, in a local block and in a block on a scratch host that
the config declared. All four runs had the same four keys and no `ctx.server`.
`rex.call`, `rex.exec` and `describe_block` acted on the bundled server, and
only the block method reached the host. So the wrapper's rule holds there.

One thing differs in the app. `rex.servers()` listed three hosts in every run,
also for the local block, and `rex.server(NAME)` reached each of them. They
were the hosts saved in the app. It did not list the host the config declared,
and `rex.server` refused that host's label and its ID. A non-empty
`rex.servers()` therefore says nothing about the focused block. Don't use it
to tell a remote pane.

The app keeps its own host list, apart from the one the server stores and
`rex hosts` shows. On the machine we measured, one host was in both under
different IDs. Both lists held the same three labels, so the runs don't show
which list the app sends. Rex for Mac is reported not to show a host added
with `rex hosts add`, so expect the app's own list. We have not tried a host
that is in only one of them.

We have not tried a block on one of the listed hosts. Clutch forwards the
session's own session and block IDs. If such a host knows the block under
other IDs, as the scratch host did, the remote protocol fails there too. We
have not measured Rex for Windows.

**Revisit if** Rex names a block's host in `ctx`, or gives an action a way to
reach a block's host with an identity it can check.

## 38. Reuse a desktop session for viewers opened from a remote pane

**2026-12-14.** By default both choices in the host picker open the same kind
of viewer. A layer belongs to a window on one server. Choosing the desktop
from a remote pane therefore needs a local window. Opening a new session
for every command would fill the sidebar. Reusing an arbitrary existing
session could interrupt unrelated work.

The desktop's `ui.pane.cross_host` defaults to `"session"`. Set it to
`"picker"` to keep focus in the current session. An unknown value warns and
uses the picker. The host picker previews the report destination. This
preference affects only the presentation of desktop results requested from
a remote pane. It cannot redirect the operation or disable same-host panes.
`ui.pane = false` still disables both kinds of viewer on that installation.

Run a short local `rex do` helper with the originating server, session, block
and client environment cleared and autostart disabled. Pass the initiating
app ID and viewer request on stdin. Check the default server's local listener,
the exact connected app, its platform and support for `session.select`. The
helper opens the viewer and returns the session and window IDs. Only the
initiating action queues `session.select` on its client. No client search by
name or remote `client.perform` is needed to open a viewer. Several clients
can see a session's layout even though navigation is per client. For the
separate Back request when a viewer closes, see decision 39.

Record the session, window and home block IDs in `desktop/session.json`
under the state directory. Use a separate operation lock here so a run
holding the plugin lock can still be watched. Keep a viewer's block and
layer IDs and a digest of the request to bring it forward on another visit.
A matching title alone never identifies a session. Create a replacement
only when there is no record or a successful listing shows the session
is gone. A renamed session, moved home block, busy lock or unreadable record
falls back to the picker. Never repeat the operation to display its result.

Rex for Mac sometimes kept keyboard focus underneath the viewer even while
the server reported the viewer focused. Repeating the same focus request
left the session revision unchanged. For new cross-host viewers, create
the layer without focus and let the viewer request it after 300 ms. This
wait runs in the viewer process. A slow switch or returning to an already
open layer can still require a click. Revisit if Rex can target a specific
block as part of client navigation.

**Trade-offs.** The desktop session stays in the sidebar with an idle Plugins
tab. It refreshes on request and performs no polling. A raised report keeps
its original snapshot. A custom server outside the default desktop
connection may get the picker instead.

## 39. Step back before dismissing a floating viewer

**2026-12-14.** Rex for Mac can keep a closed viewer in navigation history.
From Ubuntu, opening a desktop report visits the Plugins tab and then the
report. After closing the report, the first Back stayed on the Plugins tab.
Asking the app to go back while the report still existed left one Back to
reach Ubuntu. The same approach worked for a run viewer in the current tab.

Pass the opening app's client ID on the viewer's server to each report
and run viewer. On an explicit dismissal, check that the same app is
connected, offers `client.navigate.back` and owns the focused floating
block in the active window. Ask once through `client.perform`, scoped to
that session and block, with a 500 ms client timeout. A lost reply can
mean the action already ran. Never retry, guess a replacement client or
change the viewer's exit code. EOF, startup errors and ordinary terminal
output do not request Back. The background job is independent of the viewer.

An existing desktop viewer takes a different route. Clutch raises it before
the app switches sessions, so the app can go directly from Ubuntu to that
viewer. With automatic Back, `q` went straight to Ubuntu and the next Back
returned to the Plugins tab. The desktop helper now records `back = true`
for a new viewer in `desktop/session.json` and clears it under the same
lock before raising that viewer again. At dismissal the record must still
match the session, window, block and layer. Missing or unreadable records
skip the request. On Mac, both a fresh report and a raised report then
stayed on the Plugins tab after `q` and returned to Ubuntu with one Back.

**Trade-offs.** Remote Control is optional. Without it, closing works as
before and Back can take an extra press. Ctrl-C normally interrupts the
viewer and bypasses this step, as can closing the pane from outside the
viewer. The server can report focus within a session even if the app is
showing another session. Rex exposes no atomic check of the app's visible
pane or previous destination. Visiting a pane or session at any time while
a viewer is open can make dismissal navigate there. After a viewer has
been raised, it keeps skipping automatic Back until it closes.

**Revisit if** Rex can exclude a temporary pane from navigation history
or discard the entry for a specific block on close.

## 40. The system's `test` and `mkdir` are found, not named outright

**2026-12-15.** Alpine has `/usr/bin/test` but no `/bin/test`, so the filesystem
checks that named `/bin/test` reported that existing paths were missing there, and
`Process.which` answered only through its shell fallback, ignoring the extra paths
it was given. The shell's built-in `test` hides this when checking by hand, and
answers `command -v test` with the word `test`, so the shell cannot be asked.

`Process.which("test")` and `Process.which("mkdir")` find the system's own tools
in `/bin`, then `/usr/bin`, and nowhere else: a `test` or `mkdir` from `PATH` or a
home directory is not the system's, and `/bin` first keeps the tool every other
system already used. `test` cannot be checked with itself, so each readable candidate is
run on a question with a known answer (`-d /`); one that is missing, cannot be
started, or answers wrongly is passed over. `mkdir` is checked for executable
permission with the `test` that was found, or, with no `test` at all, by whether a
file is there, since finding `mkdir` must not start depending on `test`. The
filesystem checks in `clutch.core.fs`, the executable checks in `Process.which`,
and both ways `Fs` creates directories go through these. Which `mkdir` it is, and
whether it can be trusted to create a directory for exactly one caller, is still
decision 29's question, asked of whichever `mkdir` was found.

What is found is kept for the Lua state, so finding `test` costs one process on
Alpine too. Checking the file first avoids a Rex config warning for launching
a missing program, but skips execute-only files. After discovery, the checks themselves
still start one `test` per question, as before. Not finding one is not kept, as
with `Fs.mkdir_command`, so a probe that failed once does not disable the checks
for the rest of the state. If `test` is unavailable, a lookup for another tool
such as `rex` uses the shell's answer for that call only. The next lookup retries
the preferred paths, including `REX_BIN_DIR`, even if the shell found a copy.

Alpine CI checks that `/bin/test` is absent and `/usr/bin/test` works. It runs
the tool discovery and exclusive directory creation tests alongside other
[BusyBox compatibility tests](../tests/ci/test-alpine.sh) as an unprivileged
user under LuaJIT. The same job now runs the full suite
under the musl build of Rex and checks the README bootstrap with Rex present.

**Trade-offs.** On a system with no `test` in either place, every check probes
both places again before answering no. A system that keeps its tools somewhere
else (NixOS, say) is no better off than before. A compiled helper or a `rex.fs`
abstraction would remove the process per check altogether, which this does not
(decision 41 adds an optional one).

**Revisit if** Rex gains a filesystem API, or a supported system keeps `test` or
`mkdir` outside `/bin` and `/usr/bin`.

**Revisited 2026-12-21.** Rex 1.1.0-preview.2 has one, and
[decision 50](#50-ask-rexfs-what-is-there-and-create-one-directory-with-it) uses it before `test`
for what is at a path. `Process.which` still asks `test -x`, and Rex 1.0.1 needs
`test` for everything, so this stays.

## 41. An optional native helper answers over a pipe

**Status:** Active (2026-12-15)

**Goal:** Do with one system call what now takes one or more programs, on every
system, without making pure Lua any less complete. Rex has no filesystem API for
Lua ([requested](https://discord.com/channels/1546797889009881158/1582282990434652160)).

**Revisited 2026-12-21.** Rex 1.1.0-preview.2 has one, `rex.fs`. On macOS and Linux it now answers
what is at a path and what is in a directory before the helper does, and the scan of the plugin
root starts no process
([decision 50](#50-ask-rexfs-what-is-there-and-create-one-directory-with-it)). It can't take the
helper's place: it has no exclusive `mkdir`, move, hard link, removal, hash or lock between
processes. Rex 1.0.1 has none of it, and on Windows clutch.rex doesn't use it.

**Revisited 2026-12-22.** Rex 1.1.0-preview.3 has an exclusive `mkdir`, and clutch.rex asks for that
before the helper too. The move, the hard link, the removal of a tree, the hash and the lock still
need one.

**What we measured** (Rex 1.0.2-snapshot.3313 on an M-series Mac):

| One question | Time |
| --- | --- |
| `/bin/test` through `rex.exec` | 1.5 ms |
| A compiled program started for it (Rust, Go) | 3.0 ms, 3.9 ms |
| The same program kept running and asked over its stdin | 0.05 ms |

So a program per question would have been slower than what it replaces. The time
goes into starting it, and the language hardly matters.

**Decision.** The helper is one program that stays up for the length of a config
load, action or background run and answers requests over a pipe
([protocol](native-helper.md)). `Native.call` is the only way to it, and the Lua
way follows every use.

- **An option, not a plugin's `setup`.** The job launcher (decision 36) is
  registered by an eager plugin. Too late here: the scan of the plugin root,
  which starts most of a config load's processes, comes before any plugin loads,
  and a background run stops before it loads one, though it does most of the
  cloning, moving and removing. `native` is read in `Config.setup`, before both.
- **The extension point is a program and a protocol**, so a helper can be written
  in anything. `hello` names what it can do, and Lua does the rest. Operations
  and error codes follow the `rex.fs` proposal, so Rex's own API could take the
  helper's place behind `Native.call`.
- **One helper per coroutine.** Rex runs actions interleaved in one Lua state and
  stops a command when the action that started it returns. A shared helper would
  mix up answers, or die under an action still waiting on it.
- **Nil or false.** Without a helper, or when it says `unsupported` (which
  promises nothing changed), the answer is nil and Lua does the work. A failure
  is false. For a change that is final; a question may still be asked in Lua.
- **What a helper did before it died is unknown.** It may have made the directory
  or not, so nobody may count on having made it. Looking afterwards doesn't
  settle it, because something else may have the name by then. An install whose
  move got no answer leaves both paths, the pending build record, the lockfile and
  the shell loaders as they are, and a Sync stops there. The next one finishes it
  or starts over.
- **A helper that fails once is dropped** until the next config load, with one
  warning and a row in Health.
- **The lock is the same lock.** A run with a helper and a run without one must
  exclude each other, so it takes `flock(2)`, or on Windows the same exclusive
  open as `cmd` (decisions 25, 28). If it doesn't start, the system's tools are
  tried: the kernel still allows one holder. Its errors are final, since the
  others would open what it refused (a link, say).
- **Windows gains most.** The helper is a GUI program, so nothing it does opens
  a console. It starts background runs in place of `cmd` and records their PID,
  which saves the PowerShell probes (decision 33). It also covers automatic
  installs, which start before a launcher can be registered.
- **What the server waits for on Windows goes through `exec`** (2026-12-15). A server
  has no console, so each `git` behind Status or Health opened a window: 13 for the
  two with two plugins and a development checkout of clutch.rex, and none with `exec`.
  Status took about half as long (2.2 to 1.2 seconds, median of five). The prefix
  keeps Rex's own pipes, timeouts and parallel starts, which an operation
  of `serve` would have had to do again. Rex can only kill the helper, so a job
  object ends the program with it. `rex do` has a console
  (hidden in a background run), so `clutch.script` turns the prefix off there.
- **A registered launcher still comes before `run`.** Someone chose it, and the helper
  can't know what else it does. With windowless.rex that brings `cmd` back, so the
  Windows guide says to install one or the other.
- **`exec` stays although Rex fixed the windows** (2026-12-16, decision 28). Nothing tells
  clutch.rex whether a build has the fix. The Lua API is the same before and after, and
  `rex.exec` ignores options it doesn't know. A GUI program such as the helper can't see
  whether it was started with `CREATE_NO_WINDOW`. The API revision went from 47 to 48 between
  a build without the fix and one with it, but nothing ties the two together, and a config
  load can't ask for it. Starting a console program to find out opens a window on exactly the
  builds that have the bug. Guessing wrong brings the windows back, while an unneeded prefix
  costs about 12 ms per command (`git --version`, median of 25: 34 ms directly and 45 to 48 ms
  through `exec`, on 3365 and 3383). So there is no option for it and no check. The choice is
  clutch.rex's (`windowless` in `core/process.lua`), so native.rex needs no option either.
- **`exec` and `run` can both go once the fix is in stable.** `exec` then adds only the job
  object. clutch.rex uses `run` only on Windows, where `cmd` would no longer open a window
  either. What `run` still adds is the PID recorded before the worker reports in (decision
  33). clutch.rex stops using them first, and native.rex drops them in a later release. A
  helper that leaves a mode out of `hello` is already handled: clutch.rex starts the command
  itself. `lock` and the operations of `serve` stay. (2026-12-18: this no longer holds. Both
  stay, as the next entry says.)
- **`exec` stays after the window fix reaches stable** (2026-12-18). Rex 1.1.0-preview.1 has
  the fix (decision 28), so the check that "Revisit if" asked for before dropping the prefix
  was made on it, on Windows 11 ARM64 with stable 1.0.1 as the control: does Rex end a
  command's children on a timeout, as the job object does? It doesn't. A grandchild kept
  running after a `rex.exec` timeout, after `kill()` on a `rex.exec.start` handle, and after
  the action ended, on both builds. While the grandchild held the command's output (`cmd`
  running `ping` with its output in a file), `rex.exec` with `timeout = 2` didn't return at
  all, and the action ran into the 30-second limit. Through the helper's `exec` the whole tree
  ended and the call returned at 2 seconds, on both builds. On macOS, 1.1.0-preview.1 and
  snapshot 3416 leave the grandchild running too, but the call returns about a second late
  instead of not at all. So the prefix stays on every build. On a build with the fix the job
  object is its reason: when a timeout or a kill makes Rex end the helper, what the command
  started ends too, and a `rex.exec` with a timeout returns at that timeout. What a command
  leaves running when it ends by itself stays, with or without the prefix. Background runs
  don't get the prefix (`rex do` has a console), so it doesn't cover their fetches and clones.
  How `rex.exec` under `rex do` behaves when a timed-out `git` leaves `ssh` or a credential
  helper running wasn't checked.
  `run` stays too, for the PID it records before the worker reports in (decision 33). What can
  go once 1.1 is stable is only the Windows guide's advice to install a helper or a launcher to
  hide windows.
- **Rex 1.1.0-preview.2 ends a command's children, and `exec` still stays** (2026-12-21). On
  macOS and Ubuntu a server of that build ends them when `rex.exec` times out, after `kill()`, and
  when the action that started the command ends. With `timeout = 2` the call returned at 2.0
  seconds while a child held the command's output. Before the fix it took 3.0. A detached command
  still outlives the action, and so does a child that calls `setsid`.
  `tests/exec_children_spec.lua` runs a timeout, `kill()`, the end of an action and a detached
  command in a scratch server. In CI's preview job on Windows (x64) it passed on the same build: no
  child was left, and a 5 second timeout came back after 5.01. It fails if a child survives, or if
  a timeout comes back at least 0.9 seconds late three times in a row. A shorter delay, or one that
  comes and goes, gets past it.
  That isn't enough to drop the prefix. Stable 1.0.1 has neither fix. Rex for Windows
  0.1.1-preview.61, the newest app, runs actions from its bundled server 1.1.0-preview.1, which
  has the window fix but not this one.
  The fix doesn't reach `rex do`. On macOS and Ubuntu a script on 1.1.0-preview.2 leaves the
  children running after a timeout, after `kill()` and after the script ends, and a 1 second
  timeout returned after 2.0. On macOS 1.0.1 does the same. During a config load a timeout and
  `kill()` do end them. So a background run gains nothing from the fix, and what a timed-out `git`
  started can keep running after it. (2026-12-22: 1.1.0-preview.3 has the fix
  in scripts too, see the next item.)
- **Rex 1.1.0-preview.3 ends them in `rex do` scripts too** (2026-12-22). On macOS a script on
  that build leaves no child running after a timeout, after `kill()`, or after the script ends.
  With `timeout = 1` the call returned at 1.0 seconds while a child held the command's output.
  A detached command and its child still outlive the script. `tests/exec_children_spec.lua` now
  runs the same four cases in a script as in an action, and skips the script ones before
  preview.3. Run there anyway with `CLUTCH_TEST_EXEC_CHILDREN=1`, the three that end a command
  fail on 1.1.0-preview.2 and on 1.0.1. So on macOS a background run on preview.3 no longer leaves
  running what a timed-out command started. Stable 1.0.1 still does. This changes nothing about
  the prefix, which clutch.rex adds only in a server.

**What it saves** (milliseconds each through the library, without and with the
Go helper; macOS and Windows 11 on the same Mac, Windows and Ubuntu 26.04 in
virtual machines):

| | macOS | Linux | Windows |
| --- | --- | --- | --- |
| `Fs.is_dir` | 2.0 → 0.02 | 1.2 → 0.2 | no process either way |
| `Fs.mkdir` | 1.3 → 0.05 | 0.4 → 0.08 | 10 → 0.2 |
| `Fs.list_dir` | 7.4 → 0.2 | 3.7 → 0.5 | 13 → 0.7 |
| `Fs.rename_noreplace` | 3.7 → 0.1 | 1.3 → 0.07 | 10 → 0.3 |
| `Fs.rm_rf`, a small tree | 2.4 → 0.3 | 0.3 → 0.1 | 25 → 0.3 |
| `Shell.sha256` | 10 → 0.05 | 7.6 → 0.1 | 18 → 0.1 |
| `Job.alive` | 9.1 → 0.02 | 0.3 → 0.04 | 142 → 0.1 |
| Take and release the lock | 15 → 13 | 13 → 11 | 23 → 16 |

A config load with 10 plugins went from 60 to 22 ms on macOS (37 processes to
one). On Windows it only went from 55 to 46 ms: that load already took a single
`cmd` (decision 28), and the helper has to start too. The lock stays slow because
it is a process of its own, which is what makes the kernel release it.

**Considered.** A one-shot program per question or per batch: slower, or a
rewrite of every caller around batches. A Lua table of functions as the extension
point: more flexible, but each plugin would bring its own client and its own
mistakes about coroutines. Finding the helper by itself when it is installed:
a program nobody asked for would start running.

**Trade-offs.** Each of these operations now has another way to go wrong, and
`tests/native_helper_spec.lua` has to keep them the same. The helper runs with the
user's rights and `strict_lockfile` doesn't cover it. Under a standalone Lua there
is none, because only Rex can write to a running command.

**Revisit if** Rex gains a filesystem API or lets a command outlive an action
while staying connected, or if keeping both ways costs more than it saves. Drop the `exec`
prefix when every Windows build clutch.rex supports has this fix (server 1.1.0-preview.2) and the
console window fix (server 1.1.0-preview.1), since it isn't chosen by build. That includes the
server that Rex for Windows bundles. `tests/exec_children_spec.lua` has to pass on Windows with
the build that becomes the minimum.

## 42. Preview one update by comparing committed Git objects

**Goal.** A plugin update can replace `build.sh` while the user's build
command stays the same. Let the user see that change before Update moves
the checkout. Keep file comparisons out of ordinary Check.

**Decision.** An explicit Preview Update runs Check for one installed,
unpinned Git plugin on the selected host. A separate host operation lets
an older receiver reject the request instead of losing the preview flag.
Keep Check's temporary refs until the comparison finishes. Identify the
two trees by full commit IDs and read selected regular blobs by object ID.
Disable lazy fetch, object replacement, external diff and text conversion
for these reads. Never check out the candidate, interpret its metadata
or run its build during the comparison. Give case variants of metadata
names the same priority on every host since the checkout can be on a
case-insensitive volume.

Pass named management jobs and reports to `rex do` as JSON. The script
has no action schema. Parsing `plugin=1e3` as a number can select `1000`
instead, and parsing `plugin=null` can drop the selection entirely.
Rex rejects extra `key=value` arguments alongside `--args`, so the Unix
pane tells the viewer whether `stty` succeeded through `CLUTCH_PANE_KEYS`.
Keep the Windows Log checkout list as an array in the request. Encode it
separately only when passing `checkouts` as an individual argument.

**Considered.** A temporary checkout would need cleanup and could run
checkout filters. A complete patch can overwhelm a job log. Instead, cap
the raw path list and each blob read, give metadata priority, and bound
the displayed changes. Show one replacement block per file, spelling out
hidden characters. Label omissions. A Lua callback has no command line
we can show reliably.

**Trade-offs.** File excerpts persist in the run summary and background
log. Show configured commands only on explicit request in foreground
text, outside the saved result. A preview excludes uncommitted changes
and may miss inputs to a build. Check runs without the operation lock.
The next Update can resolve another commit. Neither the preview nor
the lockfile records consent.

**Follow-up.** The optional grant in decision 43 reuses this comparison.
Preview remains available without recording any decision.

## 43. Require a separate decision for an exact plugin revision and build

**Goal.** Let people review a plugin before it can supply metadata, load
code or run a build. A script can change even when the command that calls
it stays the same. Keep the ordinary workflow for users who trust future
updates.

**Decision.** Default `security.require_revision_approval` to false.
When enabled, hold managed Git installations until the user grants the
specific combination of installation, plugin name, configured source,
full commit, submodule policy and typed build steps. Length-prefix the
values and hash them with SHA-256. A shell string and a list of arguments
can have the same display text. A Lua function's captured values have no
reliable identity, so refuse these builds. Earlier grants allow a rollback.

A new host operation handles one named plugin. Under the operation lock,
review committed objects before checkout. Clone missing repositories
without a checkout or submodules. An explicit review may ask the selected
source for missing blobs by object ID. Resolve again under the lock to
approve the report. Require its token, including for Skip, so a later
review cannot silently stand in for the one the user saw. Consume the
token and write any grant in the same guarded rename. Keep the record
separate from pins, jobs, builds and shell trust. A missing, corrupt or
unreadable record grants nothing.

Check for changes resolves the proposed update before asking for a
decision. If the complete checkout already has that commit and origin
and the exact grant still matches, report the result without replacing
a pending review. Report build success only for that grant and commit.
An explicit review of the installed revision still starts at an empty tree.

Keep one optional display hint beside the approval record for a proposed
Install, Update or Restore. It binds the last approved commit to its grant,
the starting checkout, selectors and applicable pin. Validate those inputs
locally for Status. Missing or stale hints can cost a recheck. Only the
approval record grants permission, and each operation resolves its target
again. A recheck of an already approved proposal can refresh this hint
without replacing any pending review or issuing another decision token.

Keep ordinary run viewers read-only. A dedicated review pane follows
one job through a successful launcher exit. Bind its token to the exact
serialized review and job ID. Preserve spaces in wrapped source excerpts.
Confirm on a separate screen. Ignore queued choices when entering a
screen and accept only a single command at a time. Track terminal key
sequences and bracketed pastes across reads, screens and job waits so
their contents cannot become choices. Before starting another job,
verify the server instance and the original app's ownership of the
focused pane. Recheck the installation in the worker. Closing the pane
never cancels a job. Skip consumes a pending token and retains grants.

When the spec has a `block` (decision 46), name its program in the review and
on the confirmation screen, since Rex runs it once the revision is active. Say
whether the revision adds, changes, or removes it, or leaves it as it was, from
two lookups of that one path. The change list can't be used for that. It is
cut at 64 KiB and 64 paths, and it never says that a file stayed as it was.
Say so when the commit has no file there, since a build then makes the program
and the review can't show it. A symbolic link is compared as a link, by its own
text, and the review says that it wasn't followed. The lookups ignore case.
When a commit has the path in another letter case, say that Clutch can't tell
which file runs. macOS usually opens that file and Linux doesn't, so calling
the program new, removed, or absent could be wrong. A path that isn't ASCII
and isn't in the commit counts as unknown for a similar reason: macOS takes
two spellings of an accented letter for one name. Show the program's text with the
build files, within the same limits. A check that finds the checkout already
approved and up to date names the program too. Never show its arguments,
environment, or settings. Say that there are arguments, so that the user checks
them in the config. When the field isn't valid, name only the part that is wrong,
since the full reason quotes the spec and a review is saved.

Approving such a revision also approves the block, with a second grant in the
same record. It hashes the revision's grant with a digest of the program and
its arguments. An argument can pick another file of the commit, so it decides
what starts as much as the path does. Leave out the environment and the
settings. They are the program's own configuration, and `build` has nothing
like them. A pending review binds the same command. Without the block's grant,
withhold the block and leave the plugin alone. Its Lua, its build, and the
grant they use don't depend on it, and turning a block off never needs a
decision. The review, the declaration, the operations, Status, and the display
hint all ask one function which command needs a grant. A block that isn't valid
has none, and neither has one on Windows, where none starts. A Rex without
`rex.plugin` makes no difference, since the `rex` that runs an operation and
the server can be different versions. A command over the 16 KiB limit can't be
approved, like a build that is too long. Shorten it or turn the block off.

Install, Update, and Restore need both grants before they put another commit in
place. Rex restarts a running block by itself when its program changes, before
the reload or without one (decision 46). At the commit that is already checked
out, only the revision's grant counts, so a run with nothing to do doesn't fail.

After approval, read the selected server's status following reload even
if focus moved. Keep the completed job's result if status is unavailable
and withhold follow-up actions until the user checks again. Offer
Build separately for an installed revision that needs it. Under a fresh
operation lock require the grant shown by the review, even if another
revision also has a valid grant. Leave Install, Update and Restore as
separate operations because they resolve their targets again. Keep
manual tokens available for terminals and picker-only configurations.

Share remaining tasks between the picker and the decision pane. Refresh
after every decision. Keep skipped reviews visible but out of the next
review shortcut for this pane. Inspecting a task starts no work. Require
an explicit review or build choice against the selected installation,
checkout and current grant. A task list can never supply a decision token.

Check the resolved target on every application, including forced discard,
Restore and Sync. Require a clean checkout and the matching grant before
Build. Record a pending build before running it, check again between
steps and after success, and bind the successful build to that grant.
Keep the typed build hash so the same build still counts after opt-out.
Refuse index entries with `assume-unchanged` or `skip-worktree`, which
let a changed build script pass a normal Git status check.
Startup and worker spec capture check permission before using metadata.
Use the strict checkout and module checks from decisions 24 and 49. Recheck
eligibility at lazy activation and before reading more plugin modules.
Only reuse a verified origin during the synchronous config load. Spawning
Git for each module and each dependency can exhaust Rex's time limit.
Require a separate digest for managed shell hooks even under `shell = true`.

**Considered.** Adopting old pins would silently grant permission for
code that may never have been reviewed. Applying a moving selector with
the user's last approved commit would hide newer changes. Instead, refuse
the new commit and let the user review it or explicitly choose an earlier
approved one. Adding the block to the revision's own hash would hold the
plugin's Lua when only the block changed, and ask for a rebuild that changes
nothing, since the build record is bound to that hash.

**Trade-offs.** Enabling the policy on an existing installation can hold every
managed plugin at once. Checking the working tree at startup costs local Git
calls. Review and approval can each need a temporary clone. Going back to a
commit that was approved before its block existed needs a review, or
`block = false`. The block's grant is about the command in the spec that Clutch
reads. A server can still run another one: from a config that was edited and not
reloaded, from a first `setup()` with another block, or from an entry of the
config's own. Rex doesn't say which command it runs. Nor does the grant cover
a program that a build or a person rewrites at the same commit. The policy
assumes that the user's config, state, local tools and machine are trusted.
Approved code retains its usual privileges. A reload cannot recall code
already running. See [the migration
steps](operations.md#approving-plugin-revisions).

**Revisit if** Rex provides a way to run approved plugins with fewer
privileges, or installations need portable grants across hosts.

## 44. A self-update is held back when it needs a newer Rex

**Status:** Active (2026-12-18)

**Goal.** Let clutch.rex drop a workaround once it needs a newer Rex (issue #79),
without breaking installations that run an older one. Without a check, Update on
Rex 1.0.x would swap in a clutch.rex that no longer works there. After that Update
the lockfile pins the new commit, so Restore can't bring the old one back without
an older copy of the lockfile.

**What we measured** (Rex 1.0.1, 1.0.2-snapshot.3416 and 1.1.0-preview.1 on a Mac,
1.1.0-snapshot.3513 on Windows):
- Config-load Lua has no version string or API revision, and `rex.call` returns
  nil there (decision 3).
- `server.version` answers in actions and under `rex do`. Its `api_revision` was
  31 on 1.0.1, 50 on snapshot 3416 and 57 on 1.1.0-preview.1.
- The preview and the Windows snapshot are the same commit and build. One reports
  `1.1.0-preview.1` and the other `1.1.0-snapshot.3513`, both with API revision 57.
- `rex.args` is a table under `rex do` and nil in an action, on 1.0.1 and on
  snapshot 3416.

**Decision.** A clutch.rex checkout may have `requires.json` at its root:
`{ "rex": { "api_revision": 50, "version": "1.1" } }`. `api_revision` is a
positive whole number and is what is compared. `version` is optional and only
shown in messages. Any other member makes the file invalid.

Update and Restore check the staged checkout after `stage_me` and before the swap
(`Me.check_requirement`, called at the start of `swap_me`). The staged commit
decides, never the files in the checkout, which a checkout filter or attribute can
make differ from it. clutch.rex lists the commit's whole root tree offline
(`git ls-tree -z --full-tree HEAD`, at most 64 KiB), and the file has to be a
regular file there. Its bytes are that blob's, read by object ID the way Preview
Update reads blobs: offline, only after `git cat-file -s` says it has at most
4 KiB, and only when the read gives exactly that many bytes. They are decoded with
the strict JSON decoder. None of the new version's code runs.

Nothing is required, and the server is not asked, only when git gave a complete
listing that parses entry by entry and has no `requires.json`. An empty, cut short
or malformed listing holds the update back, since a failed read can look like an
empty one. So does a file that is there but can't be read whole, is too large,
isn't valid JSON or has another shape. So does a server whose API revision can't
be learned.

The server's revision comes from `rex.call("server.version")`, asked only by
`rex do bin/clutch.lua`, where the call goes to the server the run reloads.
`bin/clutch.lua` sets `Me.asks_server` right before it calls `Script.main`.
`Script.main` doesn't set it: tests and other scripts call it in a Lua state that
goes on after it returns, and the flag would stay set there. An operation isn't
told its action's `ctx`, so it can't know whether `rex.call` would reach another
machine, and a config load reaches no server. Everywhere else the revision counts
as unknown. `rex.args` doesn't decide it: Rex doesn't document that actions have
none, and a later Rex that gave them one would let an action ask another machine.

Holding back removes the staging directory and leaves the live checkout untouched.
An old Rex holds back every Update, and each one stages a clone. So when the
removal fails, the message says so and names the directory. The next run's sweep
tries again.
The lockfile keeps recording the clutch.rex that is installed. An Update still
writes clutch.rex's entry from the live checkout, as every lockfile write does
(`Lock.update`), also after a failed swap. Restore doesn't write the lockfile.
clutch.rex fails in the summary with a message that names the required and the
actual revision and says to upgrade Rex and try again.

**Considered.**
- Compare version strings. Rejected: the same build has a different version on
  each channel, snapshot 3416 already has the three fixes issue #79 waits for
  while it sorts below 1.1.0, and `Semver` puts any prerelease below its release
  and compares prerelease labels as text (`preview.10` sorts below `preview.9`).
  A build has one API revision whatever its channel, and it has only gone up
  (31, 50, 57). It isn't documented as a feature marker, so the change that
  raises the requirement looks up the first revision that has what it needs.
- A field in `clutch.json`. Rejected: clutch.rex has no `clutch.json`, and its own
  entry never reads plugin metadata. `clutch.json` rejects unknown
  fields, so older versions would reject a plugin's whole document for a new one.
  A field for every plugin would need a check at config load, and Rex gives config
  load no version or revision to check against.
- Check at config load with feature probes (`rex.plugin`, the `rex.block`
  metatable). Rejected: they tell 1.0.1 apart but not a snapshot from a preview,
  and by then the swap is done and the lockfile pins the new commit.
- Check before the checkout. Rejected: clutch.rex is a partial clone, so the blob
  may not be there until the checkout fetches it, and an offline read would then
  hold the update back. Between staging and the swap the checkout has fetched the
  blob, the target commit is fixed, and nothing visible has changed yet.
- Read the file from the checkout. Rejected: a checkout filter or attribute, from
  the new commit's `.gitattributes` or the user's git config, can make it say
  something other than the commit does, or leave it out.
- Ask `git ls-tree` for the one path. Rejected: "not there" is then an empty
  answer, and a git that failed without saying so gives the same one.

**Trade-offs.**
- Check for Updates still lists the update, and every Update fails clutch.rex again
  until Rex is upgraded. Pinning clutch.rex (`pin = true`) stops both.
- Only the server the run reloads is asked. Another, older Rex server on the same
  machine that uses the same plugin root loads the new checkout anyway.
- A manual `git checkout`, a fresh bootstrap clone and a `REX_CLUTCH_PATH`
  checkout don't check.
- A clutch.rex from before this change doesn't check either. This change has to
  reach users before any change that needs a newer Rex.
- An update started through the Lua API, in an action or in a script other than
  `bin/clutch.lua` (also one that calls `Script.main` itself), is held back
  whenever the new version declares a requirement.
- A Restore that is held back leaves the lockfile pinning a commit the checkout
  isn't at. Pinning clutch.rex doesn't stop the message: Restore doesn't read
  `pin`.
- A held Restore's target is not kept. The next lockfile write, such as an
  Update's, records the installed commit again. Restore from a copy of that
  lockfile again after upgrading Rex.

**Revisit if** config-load Lua can learn its server's API revision, Rex documents
which revision brings which feature, or Rex lets a plugin declare the Rex it needs.

## 45. Tests run under Rex and LuaJIT only

**Goal.** Test what users run, and stop paying for a runtime nobody uses.
Rex loads Lua only in GopherLua, which is Lua 5.1. The suite also ran under
LuaJIT and Lua 5.4, and code had to work in all three.

**Decision.** Drop Lua 5.4. Keep the Rex suite and one standalone runtime,
LuaJIT. The standalone run isn't a second target for users. It drives the
tests that can't run inside Rex: those that start a Rex server of their own,
the bootstrap, and the cases kept out of config-load files for the 5-second
limit. The code under test still runs in that server's GopherLua. It also
helps triage. A test that fails under Rex and passes under LuaJIT points at
GopherLua, like the `x = a.b and c` bug in Rex 1.0.1.

Remove the code that only Lua 5.2 and later reached: the metadata sandbox's
`load` with an environment, the `table.unpack` and `package.searchers`
fallbacks, and the step that dropped what PUC Lua's `loadfile` skips before
compiling checked bytes (decision 24). Luacheck no longer allows the 5.2
names, so one that slips in fails lint instead of failing in Rex.

**Considered.** Rex only: loses every test above. Lua 5.1 in place of LuaJIT:
Homebrew has no formula for it, it can't yield across `pcall` any more than
GopherLua can, so the quick test of an abandoned operation (decision 19)
would have nowhere to run, and `tests/action_timeout_spec.lua` already
needs LuaJIT. LuaJIT is also the faster of the two.

**Trade-offs.** Nothing warns early if Rex moves to a newer Lua. The
sandbox for a plugin's metadata file now has one path, `setfenv`, and it is
the one Rex runs. Earlier entries mention Lua 5.4 where they record what was
measured or found at the time.

**Revisit if** Rex changes its Lua runtime or adds a second one, or LuaJIT
stops being easy to install on the CI runners.

## 46. Declare a plugin's block program only while the plugin may activate

**Status:** Active (2026-12-18). Experimental until Rex documents `rex.plugin`.

**Goal:** A plugin that clutch.rex installs and builds can run as a Rex block plugin. The user
doesn't write an absolute path into the plugin root, and no block runs where the plugin's Lua
would not.

**What we measured** (Rex 1.1.0-preview.1 and snapshot 3416 on macOS, issue #79):

- `rex.plugin` takes `name`, `command`, `env`, `settings`, and `auto_update`. It returns nothing
  and never raises. An unknown member, a relative program, a name in upper case, or a name longer
  than 64 bytes voids the entry with a warning. The first entry with a name wins, also when the
  config itself made it before `setup()`.
- Rex takes some entries that it can never start: a program without the executable bit, a script
  whose `#!` line the system can't follow, settings that make the hello line longer than
  8388608 bytes, and arguments with an environment past the system's limit. It keeps trying, and
  `rex server status` and the server log say why.
- The program starts in a state directory named after the block, not in the checkout.
- A reload restarts a block whose program, arguments, environment, or settings changed. An
  unchanged entry keeps running. A config with a mistake keeps the old block as it was.
- The server looks at the program file about once a minute and restarts the block when the file
  changed, whatever `auto_update` says.
- `rex.plugin.restart` reaches no server while a config loads.
- An exit counts as a crash, even with status 0. Rex starts a crashed block again after 2, 2, 4,
  8 and 16 seconds. A reload that sets the same entry again starts that over.

What `server.status` says about blocks (Rex 1.1.0-preview.3 on macOS, 2026-12-22. The test
in `tests/block_server_spec.lua` also passed on Ubuntu with snapshot 3718):

- `plugins` lists each block with its `name`. A running one has a `pid`, its `version`, and no
  `availability`. Any other has an `availability` with a `reason`.
- A program that hasn't answered yet is `plugin_starting`. One that Rex stopped to start again is
  `plugin_restarting`.
- A program that exits, isn't executable, or has a `#!` line that names nothing is
  `plugin_crashed`, with the time of the next try and a `last_error`. It stays `plugin_crashed`
  while Rex tries, also when the entry has a `pid`. After six crashes it is `plugin_failed`. A
  reload, or a change to the program's file, starts it again.
- A program that ran for four seconds and died was listed as running in between, with its
  `last_error` and a count of `restarts`. Rex keeps both after the program runs well again, and
  the count includes restarts that nothing went wrong for.
- An entry with `enabled = false` is `plugin_disabled`.
- An entry Rex refused isn't in the list. Neither is one whose data socket gets a path longer than
  103 bytes, which happens on macOS with a long home directory. `rex config check` shows the
  first, and only the server's log shows the second.
- With no block in the list Rex leaves `plugins` out. Rex 1.0.1 has no such member either.

What a block does on Windows (Rex 1.1.0-snapshot.3718 on Windows 11 ARM64, 2026-12-22. A small
Go program that answers the server was started from `rex.plugin` entries on a scratch server,
with Git 2.55 and without clutch.rex):

- Rex starts an `.exe`, with forward slashes or backslashes in its path. The path needs the
  extension: without it Rex says the program is missing. A program file whose own name has no
  extension runs.
- A `.cmd` file runs too, and a program it starts can answer in its place. A `.ps1`, a `.py`, and a
  file with a `#!` line don't start. `server.status` says only that the program could not be
  started, and the server's log has Windows' reason.
- `server.status` has the same members and reasons as on macOS. For a `.cmd` file the `pid` is that
  of `cmd.exe`.
- While an `.exe` runs, Windows refuses to overwrite it, delete it, or rename another file over it.
  Renaming the file itself, its directory, or the whole checkout works, and so does putting a new
  file at the old path. Rex started the new one within 52 seconds.
- `git checkout` of a commit with another version of a running `.exe` prints
  `unable to unlink old 'p.exe'` and still exits with 0. `HEAD` and the other files move, and the
  old program stays as a local change. `git reset --hard` fails with 128 there. Once the program had
  ended, `git reset --hard` replaced it.
- `go build -o` replaces a running `.exe`. It leaves the old one next to it as `p.exe~`, which Git
  then lists as untracked.
- A reload without the entry ended the program and a child it had started within about a second.
  The file could be replaced and deleted after that.

**Options considered:**

- Plugin metadata declares the program, on by default. Rejected: the user doesn't agree to it,
  and a lazy plugin gains a process.
- Copies of the program named after their hash, prepared under the operation lock. Rejected for
  now: they cost space, and a program that needs the files next to it breaks.
- Call `rex.plugin.restart` after the run's reload. Rejected: it is a second API, and only the
  server would know which blocks the reload declared.
- A field in the user's spec, with a stamp in the environment. Chosen.

**Decision:**

- One `block` field in the user's spec. `clutch.lua` and `clutch.json` can't set it.
- One pass, `Block.declare_all`, at the end of `Loader.startup`, during the config load only. A
  coroutine declares nothing. The loader records no config chunk there (decision 24), and the
  pass asks `coroutine.running()` itself as well.
- The gates of activation (installed, `cond`, held back, lockfile rejection, strict and approval
  checks), plus a successful build record that clutch.rex made when the plugin has `build`. A
  record that was adopted or is pending isn't enough. A plugin that build tracking exempts
  (`Builds.exempt`: a local checkout, `dev`, a symbolic link) needs no record. `strict_lockfile`
  and revision approval check a block plugin that the config load hasn't loaded, such as a lazy
  one, at the declaration. They do so even when a metadata read verified it earlier in the load.
  Revision approval also asks for the block's own grant (decision 43). Without it only the block
  is refused, and Health warns.
- The pass reads `builds.json` once, when a plugin first needs it, and judges each build by that
  copy, not by the records the load read at its start. A run may have started or failed a build
  since. The record must match the build step and the checked-out commit. When the file can't be
  read, or holds a scalar where a record should be (decision 11), every block whose plugin needs
  a record is refused with the reason. A block of a plugin without `build` still declares. In a
  reftable checkout the commit isn't compared, as below.
- The program runs in place. Its path is relative to the checkout and checked as text: no `..`,
  `.`, `.git`, leading `/` or `~`, or backslash.
- `block` and `args` are plain tables. One with a metatable is refused, since it could give another
  program at every read, and a review, its approval, and the declaration each read the field.
- `settings` holds plain data with finite numbers only, since Rex ignores an entry with NaN or an
  infinity.
- clutch.rex refuses, before the call, what Rex would ignore. Rex gives no answer, so Status
  would say declared for an entry Rex doesn't have. It doesn't predict whether Rex can start an
  entry it takes. Rex reports that itself.
- The block's name is `clutch.` and the plugin's name folded to lower case. A name longer than 64
  bytes is refused with the reason, so a plugin's name can have at most 57. A second `setup()` in
  the same config load doesn't declare a name again, since Rex keeps the first entry. The plugin
  keeps the state of that first declaration, so Status says what Rex has. That holds when the
  later `setup()` gives the plugin another block or none.
- `CLUTCH_BLOCK_STAMP` holds the build record's commit, time and build count
  (`<commit>.<time>.<seq>`), or the checked-out commit read from `.git`'s files. The count goes
  up with every recorded build, so two builds of one commit in the same second still differ. A
  record from before builds were counted has no count, and its stamp stays `<commit>.<time>`. A
  run that changes the stamp ends in a reload, which restarts the block. Nothing calls
  `rex.plugin.restart`.
- No block on Windows yet. Rex runs one there, but a run changes the checkout before it reloads,
  while the program still runs. For a program that is in the repository, Git would then report a
  checkout that kept the old program as done, and clutch.rex goes by Git's exit status. There, and
  on a Rex without `rex.plugin`, the log notes it once per config load, also across a second
  `setup()`.
- Rex support is found by looking for `rex.plugin`, never by version (as in decision 41).
- Health asks `server.status` for the blocks that the config load declared, once per check. Only
  the action can ask, since the server that runs it is the one that declared them. When its
  session is on another server (`ctx.server` is set), the answer would be about that machine, so
  Health doesn't ask. A `rex do` run loads the config on its own, and the server it reaches may
  have another one. So it doesn't ask either, and it names the action that can.
- What Rex says can change a second later, so each line speaks of the moment Rex was asked. Only a
  block with a process, no `availability`, and no earlier problem is `ok`. One that runs again
  after a problem is `info`, with the time of that problem, because a program that keeps dying is
  up in between. A crash, a block Rex gave up on, a disabled one, and one that isn't in the list
  are warnings. When the call fails, or there is no list, Health warns that it can't tell. It
  never reads silence as a block that runs. A block that is down doesn't fail the whole check, as
  one that couldn't be declared doesn't.
- Health shows the words Rex gives for a reason it doesn't know, since Rex says it may add some.
  It does so for a block that Rex calls starting, too.
- A session host already asks `server.status` to check the connection. Health uses that answer
  there and doesn't ask again.
- A revision review names the program and says whether the revision changes it. Its approval covers
  the program and the arguments, and an operation needs it before it moves the checkout, because of
  Rex's poll (decision 43).
- The config-load record gets a line for each declared block, after `rex.plugin` returned. The
  line holds the plugin, the block's name and the program, not the arguments. Sixty-four
  arguments of 4 KiB each would make the record too large to hash within the load's five seconds.

**Trade-offs:**

- Rex's poll acts outside the gates. A rewritten program can start during a run, before its build
  is recorded.
- clutch.rex doesn't verify symbolic links or the program's bytes.
- clutch.rex doesn't check whether Rex can start the program: the executable bit, the `#!` line,
  or the size of the settings and the environment. Reading the mode needs a process at every
  config load. Predicting the rest means copying Rex's JSON encoder and the system's rules for
  starting a program, and a trial of such checks (2026-12-18) still let through programs that
  macOS wouldn't start. Status says declared, and Health says that the program could not be
  started.
- An entry the config itself makes under a block's name before `setup()` wins. Rex ignores
  clutch.rex's entry and runs the config's command, and Status says declared. `server.status`
  doesn't say which command runs, so Health describes that entry too.
- A reload that declares a block's entry again starts Rex's backoff over. So a block that keeps
  crashing gets a fresh burst of starts after every reload, and a run that changed something
  ends in one unless it has `reload=false`. Rex decides that.
- A reload while a forced rebuild of a plugin runs stops its block, since the pending build
  record holds the plugin back. The block returns at the next reload that sees the finished
  build. That is the run's own, unless the run has `reload=false`.
- Strict mode and revision approval cost a block plugin that the load hasn't loaded its checks at
  every config load.
- A program path that is a FIFO can stall the config load until Rex's five-second limit, since
  the check opens the file. Starting a process to look at it would cost every load. A build that
  leaves a FIFO at its program path is broken.
- A failed build stops a block that worked.
- A block plugin whose build record was assumed (adopted) rather than run needs one Rebuild before
  its program starts.
- An exempt plugin's program runs before anyone builds it. It restarts only at a reload after its
  commit changes, or through Rex's poll.
- A plugin without `build` in a reftable checkout has no stamp: the config load reads the commit
  from `.git`'s files only (decision 11). Update and Restore don't restart its block. Only Rex's
  poll does, when the program file changed.
- A plugin with `build` in a reftable checkout is judged by its record alone. Without
  `strict_lockfile` or revision approval the load has no commit to compare the record with, as
  in the hold-back check at startup (decision 11).
- Status says what the config load declared, not whether Rex runs the block. Health says that, for
  the moment it asked. A block it calls running can be one that crashes a second later.
- `rex do bin/clutch.lua cmd=health` never says whether a block runs.

**Revisit if:**

- Rex documents or changes `rex.plugin`.
- `rex.plugin` says whether Rex took an entry, or `server.status` says which command a block runs.
- `auto_update = false` starts to matter.
- Rex offers a way to pin a program by its hash.
- clutch.rex gets a way to stop a block, or to move its program aside, before a run changes the
  checkout. Windows needs that first.
- Authors ask to declare programs in metadata.
- The config-load record retires.

## 47. A strict check starts its Git commands together

**Status:** Active (2026-12-19). Issue #103.

**Goal:** More approved or locked plugins fit in the five seconds of a config load, with every
check still made, on the same checkout, between the same two points of the load.

**What we measured** (Rex 1.1.0-snapshot.3518; a Mac with 14 cores and Git 2.54; a Windows 11
ARM64 VM with 4 vCPUs and Git 2.55.0.windows.3; one config load, counted at `rex.exec`):

- With `security.require_revision_approval` an eager plugin costs 8 Git commands and a lazy one
  5. A plugin that has a metadata file costs 12 and 9: `Strict.clean` runs before the metadata
  is read, again in `Loader.hold_back_unbuilt`, and again when the plugin loads. With
  `strict_lockfile` alone the counts are 3 and 1, or 6 and 4 with a metadata file.
- The time is Git starting. `git --version`, which opens no repository, takes 9.5 ms on the Mac
  and 35 ms on Windows. A `git status` takes 10.5 and 36. Through the native helper's `exec`
  (decision 41) a command takes about 60 ms on Windows.
- One load cost 106 ms for each approved eager plugin on the Mac and about 340 ms on Windows,
  or 500 ms there with the native helper. That is 14 plugins in five seconds on that machine.
- The three commands of one `Strict.clean`, started together: 31 to 12 ms on the Mac, 110 to
  58 ms on Windows. The checks of all plugins in `hold_back_unbuilt`, started together: 5 ms
  for each plugin on the Mac, and nothing more on Windows, where starting processes is the
  limit.
- `rex.exec.start` followed by `wait()` returns the same `ok`, `code`, `stdout`, `stderr` and
  `timed_out` as `rex.exec`, on Rex 1.0.1 and on the snapshot.

**Options considered:**

- Drop the check at the load when `hold_back_unbuilt` made it. Not taken: `init` hooks and the
  plugins loaded earlier run in between, and a module read during a config load skips the blob
  comparison (decision 24). That check is the only one that sees what they did.
- For a plugin with a metadata file, drop the check in `hold_back_unbuilt`. Open: other
  plugins' metadata is read between the two, and when a package adds a fragment the spec is
  rebuilt, which calls each plugin's `cond` again. That check is the one that sees what a
  `cond` did. Saves 3 commands.
- Start `remote get-url` and `ls-tree` for all plugins before the metadata is read. Open: the
  tree would be listed before the origin answer is in.
- One `git status` for both questions, with the `.lua` filter in Lua. Open: the listing names
  every ignored file, so it needs a limit, and the match moves from Git's pathspec to our code.
- Have the native helper make the checks. It pays the same start cost while it runs Git, and
  pure Lua has to stay complete.
- Start the checks of all eager plugins before the first one loads. Rejected: that is the
  first option under another name.
- Start the commands of one check together, and the checks of `hold_back_unbuilt` together.
  Chosen.

**Decision:**

- `Strict.clean` starts its two or three commands, then reads the answers in the order it used
  to ask them. The first failure in that order is the verdict, as before. All of them are
  waited for, also after a failure and when a start, a wait or the caller's code raises: the
  error goes on once nothing is left running, and no further verdict is given.
- `Strict.check_all` makes `Strict.check` for a list of plugins, with at most
  `Strict.TOGETHER` (4) plugins' commands under way. More gave nothing on either machine.
  `Loader.hold_back_unbuilt` uses it. No `init`, module or metadata of any plugin runs inside
  that loop.
- The check when a plugin loads stays one plugin at a time. So does every other caller of
  `Strict.check`.
- A started command goes through `Git.exec` and `Process.exec` with `wait = false`
  (`Git.begin`, `Process.begin`). A test that counts Git commands or stands in for one sees
  it there, as it sees a command that is waited for.
- A command that didn't start, gave no answer, failed, ran out of time or was cut short is
  never "clean". Rex reports a command that ran out of time as failed (`ok = false`, on 1.0.1
  and on the snapshot). The check asks `timed_out` too. Each answer must include a string
  for stdout. A clean status returns an empty string. Missing output gives no answer.
- A started command gets the options of the same command when it is waited for, all but
  `wait`.
- Outside Rex, and with a stand-in for commands (`Process._backend`), nothing runs beside Lua.
  A started command has finished when the call returns, so the order of the answers is the
  only difference.

**Measured after** (the whole load, for each plugin): approved and eager 106 to about 60 ms
on the Mac and 340 to about 235 ms on Windows, or 500 to 314 ms with the native helper.
Approved and lazy 62 to 38 ms and 215 to 167 ms. Approved, eager, with a `clutch.lua` 159 to
93 ms and 498 to 347 ms. About 21 approved eager plugins fit in five seconds on the Windows
machine.

**Trade-offs:**

- When the first command already fails, the other two run anyway.
- Up to 12 Git processes run at once in `hold_back_unbuilt`, and twice as many processes on
  Windows with the native helper.
- Two `git status` in one checkout can both try to refresh the index. The one that loses the
  lock skips the refresh. Neither answer changes.
- The command counts are as before. Windows gains about a third, not the Mac's half.

**Revisit if** one of the open options is decided, Rex gets a way to ask Git several questions
in one process, or a machine shows `Strict.TOGETHER` to be too many or too few.

## 48. Count elapsed time for checkout checks during setup

**Status** Active (2026-12-19). Issue #103, option 5.

**Goal** Show how much of Rex's five seconds goes to checking approved or locked
checkouts. The time beside a plugin in Startup Profile starts after its activation
check. A refused plugin has no entry at all.

Adding each command's time would count some of the same wait several times
([decision 47](#47-a-strict-check-starts-its-git-commands-together)). On the Windows
VM, loading three approved plugins took 639 ms. The 24 intervals from starting a
Git command to collecting its answer added up to 1,532 ms.

**Decision** Time the checks with the same clock as `clutch.setup()`. Include
metadata verification, incomplete checkout and build checks, the batch before
`init`, and checks at activation and module reads. Count the batch once. When a
check calls another one, keep the outer time. The metadata read can identify a
local symlink, so decide whether to count the time when the read returns.
Local and virtual plugins contribute nothing. Running the verified Lua falls
outside the check. No checkout is checked again to report its time.

Startup Profile and Health Check read one number, `checkout_checks_ms`, when
either policy is on. Publish it only when setup finishes, even if no plugin loaded.
It stays in memory with that config. A later lazy load can change the list of
loaded plugins. It can't change the startup times.

**Trade-off** The number includes the Lua work in each check. It can't tell
which plugin took longest or how far a failed reload got. After a timeout the
old config still answers, so the time is the last successful load's.

**Revisit if** Rex can report a failed config load's timings to the user.

## 49. Keep plugin Lua in the checkout that Clutch verified

**Status** Active (2026-12-19).

**Goal** A lockfile pin or revision approval covers one repository. Git reports
the state of that repository. A submodule has its own checkout and its own
working tree.

**Decision** During config load, check the path to each module or `plugin/*.lua`
file before compiling it. Start below the plugin's own root. Each directory
on the way must give a definite answer that it has no `.git` file or directory.
Check again for each new read because hooks and other plugins can change the
path between reads. If a read fails this check during activation, stop before
the next callback, even if the previous one caught the error. Discard modules
cached during the failed activation and leave the plugin off the loaded list.
This can't undo code that already ran.

**Trade-off** Each directory costs one local lookup and no new process.
Plugins must keep the Lua that Clutch loads outside submodules. They can still
use submodules for other files. This check follows the selected path only.
It doesn't resolve links, compare file contents during synchronous config
load or scan other directories for Build or Verify. The limits in decision 24
on changes between a check and a read still apply.

**Revisit if** Rex can open a file relative to a verified directory and report
the path it actually opened.

## 50. Ask `rex.fs` what is there, and create one directory with it

**Status:** Revisited (2026-12-22)

**Goal:** Stop starting a process to find out whether a directory exists, on a Rex that can say
so itself, without any answer changing.

**What we measured** (Rex 1.1.0-preview.2 on macOS and on Ubuntu, scratch servers):

- `rex.fs` has `exists`, `home_dir`, `list`, `mkdir`, `read`, `realpath`, `script_dir`, `stat` and
  `write`. It works while the config loads. The Lua reference doesn't describe it yet.
- `stat` takes 0.002 to 0.003 ms and `list` 0.02 to 0.05 ms. Starting `test` takes 2.7 to 2.9 ms,
  and a question to the native helper about 0.05 ms.
- `mkdir` returns true when the directory is already there, and makes parents. It takes
  `{ exclusive = true }` without a word and ignores it.
- `stat` follows links and has no way not to. `list` marks links, and follows a link that it is
  given as the directory.
- A failure is nil and `PATH: reason`, with no code. A relative path raises in `init.lua`.
- `executable` says that anyone may run the file. For mode 011 it is true where `test -x` says no.

**Decision:** On macOS and Linux `Fs.is_dir`, `is_file`, `exists`, `is_symlink`, `list_dir` and
`list_files` ask Rex first, then the native helper (decision 41), then `test` and `find`.

- **It is found by its functions**, never by a version, as `rex.plugin` is (decision 46).
- **Only a clean answer counts.** That is a type or a listing in the shape we know, or `not found`.
  Everything else goes on to the next way: no permission, a loop, an error Rex raises, a kind of
  file we don't know, a listing with a gap or with a name twice. So "couldn't tell" ends up as
  whatever it was before.
- **`exists` is asked before `stat` and `list`** (added 2026-12-22). While the config loads, Rex adds
  a warning to it for each call of `rex.fs` that fails, also when the caller handles the failure.
  `rex config check`, `rex config reload` and our own report after an update show them. At first we
  asked `stat` about everything, and two warnings came with every plugin that has no `plugin` and no
  `rex/lua` directory. With ten such plugins that was 20, and now it's none.
  - `exists` never adds one, on 1.1.0-preview.2, 1.1.0-snapshot.3642, 1.1.0-preview.3 and
    1.1.0-snapshot.3718. It says false for a dead link and for a path under a file, as `test -e`
    does, and gives a reason for a loop or no permission. That reason counts as no answer.
  - It takes 0.002 ms more for each path that is there.
  - A directory that can be searched but not read still gives one, since only listing it shows that.
  - A server doesn't log these warnings when it starts. Actions, `rex.after` and `rex do` get none.
- **The answers are the ones `test` and `find` give.** Where Rex says more or something else, it
  isn't used:
  - A link given as the directory. `find` lists nothing in it, so a caller that deletes what it
    lists (old run records, leftovers in `.git`) never follows such a link somewhere else. Rex is
    asked whether the directory is a link before it lists it, and again after.
  - A directory that can be read but not searched. Rex lists the names. `find` on macOS and
    BusyBox's fail there, and GNU's fails only when there is a directory in it.
  - A link that leads back to itself or to where we have no permission. macOS's `find` calls it
    broken and GNU's doesn't. (A link whose target is gone is broken for both, and for Rex.)
  - A name with a newline or a backslash in it. The first is two lines of what `find` prints. The
    second becomes a path in `Util.norm`. What comes out is wrong today, and wrong the same way
    with `rex.fs`.
  - A glob with `?` or `[a-z]`. `find` matches those by locale. We only use `*`.
  - A path of more than 1000 bytes. macOS takes 1023 and Linux 4095, and close to that a directory
    can be listed while what is in it has a path too long for `test`.
- **`is_symlink` looks for the name in the listing of the directory above**, on a Rex whose `stat`
  always follows links. When the name isn't there but something may be, it asks the next way, because
  a filesystem that ignores letter case may still have it.

**Why not more:**

- **Not `mkdir`** before 1.1.0-preview.3 (below). `Fs.mkdir` promises that one caller made the
  directory (decision 29), and until then `rex.fs.mkdir` tells every caller so.
- **No writes and no `mkdir_p`.** In a directory that is there, `Fs.write_file` writes and renames
  without a process, with the operation lock's guard before each further try at the rename. What
  takes a process is `mkdir_p`, which it calls first unless it is told not to. That could use
  `rex.fs.mkdir`, but it is a change and wants its own look at what a failure leaves behind.
- **Not `read`.** Reading starts no process either, and `rex.fs.read` has no size limit, which the
  metadata and hook reads need.
- **Not `test -x`.** `executable` answers another question.
- **Not Windows.** We haven't measured `rex.fs` there: junctions, names that end in a dot, and files
  that another program holds. Whether a file or a directory is there takes no process on Windows as
  it is (decision 28). A listing takes a `cmd` without the helper, and so does asking whether
  something is a link.

**What it saves** (Rex 1.1.0-preview.2 on an M-series Mac, ten plugins from the test fixtures and
nothing to update, no native helper, median of 15 loads and of 7 runs, the better of two rounds):

| | Processes before | after | Time before | after |
| --- | --- | --- | --- | --- |
| Config load | 41 | 0 | 79 ms | 30 ms |
| `cmd=status` | 59 | 26 | 317 ms | 282 ms |
| `cmd=sync` | 397 | 241 | 2.9 s | 2.6 s |

What is left of Status is 22 `git` and 4 `test`: `Process.which` tries `test` itself and then looks
for `git` in three places.

**Trade-offs:**

- A third way to answer the same question. `tests/rex_fs_spec.lua` builds a tree with every case
  above and compares the answers with those of `test` and `find`, path by path. It says so where it
  skips that part for want of `rex.fs`. Until 1.1 is stable only CI's preview jobs (macOS and
  Ubuntu) have it, and those report a failure without failing the run.
- "Not found" is recognized by its text. A Rex that words it otherwise costs the processes it saved,
  and the same spec fails, because it also checks that everyday paths start none.
- `is_symlink` reads a whole directory for one name where nothing is there, and for every name on a
  Rex whose `stat` always follows links.

**Revisited 2026-12-22: an exclusive `mkdir`, and a look at a link itself.** Rex 1.1.0-preview.3 has
`exclusive` for `rex.fs.mkdir` and `follow` for `rex.fs.stat`. On macOS and Linux `Fs.mkdir` and
`Fs.is_symlink` now use them.

What we measured, on 1.1.0-preview.3 on macOS and 1.1.0-snapshot.3718 on Ubuntu 26.10 (both ARM64):

- Exclusive `mkdir` returns true for a directory it made. When a directory, a file, a link or a dead
  link has the name, it returns nil and `PATH: already exists`.
- Four scripts that waited for each other before each of 1000 directories: one winner for each. In
  the same race a `mkdir` that looks first and creates afterwards had 1965 winners on macOS and 1412
  on Ubuntu.
- The permissions are the ones the system's `mkdir` gives, for a umask of 000, 002, 022 and 077 and
  in a directory with the setgid bit.
- It creates missing parents, exclusive or not.
- `already exists` adds no warning to a config load. Any other failure of `mkdir` does.
- `stat` with `follow = false` says `link` for a link, a dead one, and one that leads to itself. It
  still follows a path that ends in a slash, as `test -L` does.
- 1.1.0-snapshot.3642 on macOS has both functions and ignores both options without a word, like
  1.1.0-preview.2. We haven't tried the builds between 3642 and 3718.

What we decided:

- **What a function does decides**, never its version and never that it is there. Each one is tried
  where the answer is known, for its own option only, so a build that has one of them is right too.
  - `mkdir` is told to create `/`. That is always there, so no build creates anything.
    `/: already exists` means that it can be trusted, and true that it can't. We don't ask about the
    directory above the new one: another process may remove it at that moment, and then an older Rex
    would create it.
  - `stat` is told not to follow `/dev/stdin`, which is a link on macOS and on Linux. Only `link`
    counts. A Rex that follows links never says that.
  - Both answers are kept, since a Lua state never gets another Rex. Any other answer says nothing.
    Then the function isn't used, and the next call tries again.
- **The order stays Rex, helper, system**, because only Rex needs no process at all. Starting the
  helper takes one for each config load, action or run.
- **True is a yes, and `already exists` is a no that ends it.** After any other `PATH: reason` the
  next way tries, and gives its own reason. An answer that is none of these may mean that the
  directory was made. Then `Fs.mkdir` fails, no other way tries, since that would only find the
  name taken, and this Lua state doesn't use Rex's `mkdir` again. A helper that stopped before it
  answered is treated the same (decision 41).
- **A missing parent still fails.** Rex is asked only right after it said that the parent is a
  directory. A parent that is removed after that look comes back, with only the new directory in
  it. We called `Fs.mkdir` in a loop while another process took the parent away 3000 times. It came
  back 173 times on macOS and 277 times on Ubuntu, and never in 1000 times with the system's
  `mkdir`.
  - Under a checkout's `.git` that would bring back a checkout that somebody removed. So those three
    callers pass `{ parents = false }`, and then Rex isn't asked.
  - The others create the parent just before, or work in the plugin root, which every operation
    creates when it's missing.
- **`is_symlink` asks about the path alone where something is there.** Where nothing is, `stat`
  would add a warning, and `exists` also says false for a dead link. So the listing of the directory
  above tells the two apart. Only when a dead link of another name is in it do we still ask `test`,
  because the filesystem may take the two names for one.

What it saves, without a helper (1.1.0-preview.3 on an M-series Mac, snapshot 3718 on Ubuntu 26.10
in a VM, median of 5 rounds of 50 or 200 calls):

| One call | macOS before | after | Ubuntu before | after |
| --- | --- | --- | --- | --- |
| `Fs.mkdir` | 1.18 ms | 0.06 ms | 0.80 ms | 0.02 ms |
| `Fs.mkdir`, name taken | 1.13 ms | 0.02 ms | 0.82 ms | 0.007 ms |
| `Fs.is_symlink`, 10 names in the directory | 0.04 ms | 0.01 ms | 0.03 ms | 0.01 ms |
| the same, nothing there | 1.33 ms | 0.05 ms | 2.34 ms | 0.03 ms |
| `Fs.is_symlink`, 1000 names | 0.71 ms | 0.01 ms | 0.58 ms | 0.008 ms |
| the same, nothing there | 2.04 ms | 0.71 ms | 2.58 ms | 0.60 ms |

With ten small plugins, the counts of processes are the same on both systems:

| | Before | After |
| --- | --- | --- |
| Config load | 0 | 0 |
| `cmd=status` | 24 | 24 |
| `cmd=sync`, nothing to update | 222 | 220 |
| `cmd=install`, all ten missing | 105 | 92 |

The sync saves the `mkdir` for the run and one `mkdir --version`. The install also saves one `mkdir`
for each plugin and one `test`. Every `mkdir` that is left is a `mkdir -p`. The time of a whole
command didn't change by more than it varies from run to run, since most of what it starts is `git`.
The Mac was busy with other work (a load of 17 to 25), so its times are high.

More trade-offs:

- The check says that Rex knows the option, not that nothing can come in between. Only the race in
  `tests/fs_mkdir_spec.lua` shows that, and until 1.1 is stable only CI's preview jobs run it with
  Rex's `mkdir`.
- `already exists` is recognized by its text, like "not found". A Rex that words it otherwise isn't
  trusted, and costs the processes again.

**Revisit if** `rex.fs` behaves otherwise in a later Rex (the specs fail), if its `mkdir` can be
told not to create parents, if it gets error codes, or if somebody measures it on Windows.

## 51. Plugins stay trusted until Rex can limit one

**Status:** Active (2026-12-22). Issue #50, part of #45.

**Goal:** Say what a user can rely on when a plugin is buggy or hostile, before anyone offers a
sandbox setting. The example is a session picker that can list sessions and do nothing else.

**What we measured** (macOS, scratch configs and a scratch server):

- Plugins that Clutch loads share one Lua state. One replaced `rex.json.encode`, and the plugin
  loaded after it got the replacement. Rex 1.0.1 and 1.1.0-preview.3 do the same.
- Rex 1.1.0-preview.3 runs each Lua block plugin (`rex.plugin` with `module`) in a process of its
  own, with its own globals and modules. It stopped a timer that never returned after 1 second.
- That process still runs as the user. It read and wrote files outside the plugin, ran programs,
  listed every session, typed into a terminal it didn't open, and reloaded the config.

[The design note](plugin-permissions.md) has the details and the smallest set of permissions for
the picker and for the Scratchpad example.

**Options considered:**

- A list of permissions in the manifest or the spec. Rejected: Clutch can't enforce it, and people
  would rely on it.
- Load plugins in an empty environment, as `clutch.lua` metadata is, and hand them a checked copy of
  `rex`. Rejected: plugins need `require` and most of `rex`, and Clutch would have to get every
  function it hands over right. It has no limit on memory, and none of its own on time. Builds,
  shell hooks, and block programs run outside it anyway.
- Run a plugin as a Lua block to contain it. Rejected for now: that separates its state and nothing
  else, and a Lua block has no palette action, key, or picker. Rex hasn't documented it either.
- Ask Rex for a picker that takes plain data and runs no plugin code. Not chosen as the answer: it
  helps one kind of plugin. It's in the note as the smaller way.
- **Keep the trusted model, and write down what a real limit needs from Rex.** Chosen.

**Decision:** A plugin that Clutch loads has all of the user's rights. Clutch has no sandbox or
permission setting, and the docs say so where they say to install only plugins you trust. What
Clutch does control stays as it is: which revision runs (decisions 24 and 43), which helpers are
installed, and separate consent for builds, shell hooks, and block programs (decision 46).

**Trade-offs:**

- Someone who wants only the picker has to trust its author with everything, or read the code.
- Revision approval says that somebody accepted a revision. It says nothing about what the code
  does, and revoking it undoes nothing.

**Revisit if:**

- Rex can start a plugin's Lua without file, process, and general API access, and checks its calls
  in the server.
- Rex documents Lua block plugins, or gives them permissions of their own.
- Rex gets a picker that takes only data.
