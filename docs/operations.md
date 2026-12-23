# Managing plugins with clutch.rex

[Installation](../README.md#installation) · [Plugin specs](../README.md#plugin-specs) · [Options](../README.md#options) · [Windows](windows.md)

| Task | Read |
| --- | --- |
| Look up a palette action or follow a run | [Commands](#commands) · [Floating pane](#the-floating-pane) |
| Manage plugins from a remote pane | [Choosing a host](#choosing-a-host) · [Desktop Clutch session](#the-desktop-clutch-session) |
| Run a script and wait for its exit code | [From a terminal](#from-a-terminal) · [Time limits](#time-limits) |
| Update or roll back | [Plugin updates](#keeping-plugins-up-to-date) · [Lockfile](#restoring-from-the-lockfile) · [Updating clutch.rex](#updating-clutchrex) |
| Fix a plugin that won't load | [Build steps](#build-steps) · [Interrupted checkouts](#interrupted-checkouts) · [Invalid pins](#invalid-lockfile-entries) |
| Review what runs on your machine | [Preview Update](#previewing-one-update) · [Revision approval](#approving-plugin-revisions) · [Shell hooks](#shell-hooks) · [Security](#security) |
| Find a checkout, log or snapshot | [Where files live](#where-files-live) · [Letter case in names](#letter-case-in-names) |

## Commands

| Command Palette | CLI (`rex do ...`) | Description |
| --- | --- | --- |
| **Plugins: Manage…** | `rex do clutch --json` | Open the menu, including **Manage a Plugin…** for a single plugin. The CLI returns status |
| **Plugins: Status** ² | `rex do clutch_status --json` | Show each plugin's state, commit and load time, plus disabled plugins and unused directories |
| **Plugins: Sync** ¹ | `rex do clutch_sync --json` | Install missing plugins, remove unused directories when permitted, update installed plugins, then run pending builds |
| **Plugins: Install** ¹ | `rex do clutch_install --json` | Clone missing plugins and run their builds |
| **Plugins: Update** ¹ | `rex do clutch_update --json` | Fetch and update non-pinned plugins, then clutch.rex itself |
| **Plugins: Update clutch.rex** ¹ | `rex do clutch_self_update --json` | Update only clutch.rex (see [Updating clutch.rex](#updating-clutchrex)) |
| **Plugins: Check for Updates** ¹ | `rex do clutch_check --json` | Check remotes without modifying checkouts |
| **Plugins: Review Plugin Revisions…** ¹ | `rex do clutch_revision plugin=NAME action=review target=update --json` | [Review and decide](#approving-plugin-revisions) on the selected host |
| **Manage a Plugin… → Preview Update** ¹ | `rex do clutch_check plugin=NAME preview=true --json` | [Compare one plugin's commits](#previewing-one-update) and save selected file excerpts |
| **Plugins: Clean Unused** ¹ | `rex do clutch_clean dry_run=true --json` | Remove unused plugin directories. The CLI example previews the list without deleting anything |
| **Plugins: Restore from Lockfile** ¹ | `rex do clutch_restore --json` | Check out exact commits from `clutch-lock.json` |
| **Plugins: Build** ¹ | `rex do clutch_build --json` | Run pending builds. Add `force=true` to rebuild all |
| **Plugins: Last Background Run** | `rex do clutch_job --json` | Read the latest run and log. Add `id=ID` for [one structured result](#tracking-one-background-run) |
| **Plugins: Log** ² | `rex do clutch_log plugin=panes.rex --json` | Show recent commits for one plugin or omit `plugin` for all. Set `limit=N` for the number of commits per plugin |
| **Plugins: Health Check** ² | `rex do clutch_health --json` | Diagnose git, specs, dirty repos and lockfile drift. See how long checkout checks took at startup, and whether [block programs](../README.md#block-plugins-experimental) run |
| **Plugins: Verify Integrity** ² | `rex do clutch_verify --json` | Verify lockfile SHAs, allowed URLs, dirty trees, and signatures |
| **Plugins: Shell Hooks** | `rex do clutch_shell --json` | [Read, approve or revoke hooks](#shell-hooks). Add `action=review plugin=NAME` to inspect one plugin's scripts |
| **Plugins: Startup Profile** ² | `rex do clutch_profile --json` | Inspect setup time, checkout checks and per-plugin load times |
| **Plugins: Reload Rex Config** | `rex do clutch_reload --json` | Run `rex config reload` |

¹ **Background run.** The action returns immediately with a result such as
`{ "started": true, "log": "..." }`. When an operation changes plugins, it
reloads your Rex config unless you pass `reload=false`. Follow the run in the
[floating pane](#the-floating-pane) or read
`~/.local/state/rex/clutch/jobs/runs/<id>/output.log`. If the worker exits
before reporting in, the result includes its exit code. A worker that hasn't
exited or reported in after a minute is flagged in the run status.

² **Report.** The palette and key bindings open the report in a pane. Other
callers get the data directly. `clutch_clean dry_run=true` is also a report.

### Choosing a host

The host choice applies to Clutch’s own commands. Other plugins decide
[where their features run](../README.md#local-and-remote-plugins).

With an **ubuntu** session focused in Rex for Mac, **Plugins: Sync** offers
two choices by default. **ubuntu** is selected first. Press Enter to confirm
or Esc to cancel. The counts include clutch.rex itself.

| Choice | What Sync changes | Where you see the result |
| --- | --- | --- |
| **ubuntu** | Ubuntu's plugin directory, lockfile and config | A floating pane in the Ubuntu session, or a picker if the pane is unavailable |
| **This Mac** (**This PC** on Windows) | The desktop's plugin directory, lockfile and config | A floating pane in the desktop's **Clutch** session, or a picker if the pane is unavailable |

From a pane that a local session runs on another host
(`rex split --host ubuntu`), Clutch asks nothing and manages the plugins of
the server that owns the session. To manage Ubuntu's plugins and the shell
hooks its shell loads, open a session on Ubuntu.

#### Always use the focused session's server

To skip the host question, set `ui.host` to `"current"` in the desktop's
existing `setup` options. Clutch then manages the plugins of the server that
owns the focused session. With an Ubuntu session focused, **Plugins: Sync**
now runs on Ubuntu. In a Mac session it syncs the Mac, even from a pane that
runs on Ubuntu. If Clutch can't reach a compatible installation on Ubuntu,
the command stops. Other menus and confirmations still appear.

```lua
ui = { host = "current" },
```

#### Choose a host without switching sessions

To keep the host question but avoid switching sessions, use this alternative
in the desktop's options. Choosing **This Mac** shows the Mac's results in
the picker. Choosing **ubuntu** still uses Ubuntu's own pane settings.

```lua
ui = { host = "ask", pane = { cross_host = "picker" } },
```

The defaults are `ui.host = "ask"` and `ui.pane.cross_host = "session"`.
The host picker shows where reports will appear. The cross-host setting
only applies when you choose the desktop from a remote pane. An invalid
host setting logs a warning and asks. An invalid cross-host setting logs
a warning and uses the picker.

#### The desktop Clutch session

With the default settings, choosing the desktop opens a **Plugins**
tab in a dedicated **Clutch · This Mac** or **Clutch · This PC** session.
Later visits reuse it. Closing a report or run leaves a plugin summary in
the tab. Press `r` to refresh the summary (`r` then Enter on Windows). Close
and reopen a report for fresh data. Asking again for a report or run that's
still open brings its existing pane forward.

Close the viewer with `q` (then Enter on Windows). From the Plugins tab,
use Rex's Back command (⌥⌘[ on Mac) or the sidebar to return to your remote
pane. Remote Control is optional. With it enabled, Clutch can take care of
[one Back step](#the-floating-pane) when you close a new viewer. If a viewer
comes forward without keyboard focus, click inside it before typing.

Only the app that invoked the command switches sessions. The floating pane
itself belongs to the session. Another client looking at the same window
can see it too. To remove the desktop session, close it in Rex. Clutch
creates a new one the next time you need it.

#### Host selection and availability

In `"ask"` mode the palette and key bindings ask once per remote command.
**Plugins: Manage…** keeps your choice through its menus, including individual
plugin operations and shell hook approvals. The host appears in picker and pane titles.
Open **Plugins: Last Background Run** on the same host to check on a previous Sync.

For the remote option, install a version of clutch.rex with host selection on
both machines and enable its actions on both. In the host picker an unavailable
host stays first and is marked **Remote unavailable**. Pressing Enter there shows an error and
runs nothing. You can still select the desktop explicitly. If a connection
drops after you choose the remote host, check its last run before trying again.
Clutch never retries a remote operation on the desktop.

Local panes skip the host picker. So do CLI and API calls. For example,
`rex do clutch_sync` uses the server your terminal connects to, and
`rex -S ubuntu do clutch_sync` explicitly selects Ubuntu.

### The floating pane

Open **Plugins: Last Background Run** to return to a running job or read the
result of the last one. The pane shows the current step, elapsed time, any
failures, and the log path. **Closing the pane leaves the job running.**

| While viewing | macOS and Linux with single-key input |
| --- | --- |
| Active job | `q` or Ctrl-C closes the pane |
| Finished job or a report that fits | Any key closes the pane |
| Long report | Arrow keys or `j`/`k` scroll one line. Space and `b` or Page Down and Page Up move a page. `g` and `G` jump to the start and end. `q` or Esc closes the pane. |

When you press `q` or another close key, Clutch asks the app that opened
the viewer to **Navigate Back** once before the pane closes. This applies
in the current session too. If you visit another pane or session while the
viewer is open, closing it can take you there. When you use the palette
to bring an existing desktop viewer forward, Clutch skips the automatic
Back because Rex can land directly on that viewer.

The pane still closes normally if Remote Control is off, Back is unavailable,
or the opening app no longer owns the focused viewer. In those cases you
may need an extra Back. Closing the pane in Rex bypasses this step. Ctrl-C
normally interrupts the viewer and skips it too. Use `q` for navigation.

On Windows, or if `stty` fails on macOS or Linux, use the
[line-based controls](windows.md#floating-panes) and press Enter after each
command. The Windows guide explains [which console windows you may see](windows.md#console-windows)
and how to hide the one that stays open during a background run.
See [detached job launchers](writing-plugins.md#detached-job-launchers) for the API.

Set `ui.pane = false` on the selected host to use Command Palette pickers
instead. Clutch also uses pickers when it can't open a pane, identify the
invoking app on the default desktop server, or verify a saved session
after someone renames it or moves its Plugins pane. The operation stays on
the chosen host.

**If another operation is running**, the palette shows the job holding the
[operation lock](#one-operation-at-a-time) when it can identify it. Otherwise
it gives the lock path. Wait for that operation to finish, then run yours
again. A check started directly with `rex do bin/clutch.lua cmd=check` can run
alongside an update because it only fetches into temporary Git refs.

### Tracking one background run

Use the same server for launch and polling. Save the returned `id` and
`site` when `started=true`. A successful launch only means Rex started
the background process. Replace `ID` with that run's exact ID.

```fish
rex do clutch_check plugin=sample.rex --json
rex do clutch_job id=ID --json
```

Match the returned `id`, `cmd`, `plugin` and `site` to the request. Compare
plugin names without regard to case. A revision worker can return the
configured spelling. For revision decisions also check `action` and
`target` where present. `selection` reports the requested scope (`named`
or `all`) for operations that support a plugin filter.

The site identifies the configured plugin root and state directory.
Paths can coincide across hosts. A worker that fails to load its config
reports failure without a site. Treat that run as failed and its
installation as unverified.

| State | How to interpret the result |
| --- | --- |
| `started`, `running`, `reloading`, `exiting` | Still waiting for a result. Poll with a timeout. `unconfirmed=true` means the worker has yet to report in after a minute. |
| `finished` | For a background run require `terminal=true`, `ok=true` and `exit_code=0`. `operation_ok` covers the operation itself. `changed` can be true even on failure. If `reload=true`, check `reloaded` too. |
| `exited` | The launcher recorded an exit before the worker saved a final result. Check `phase` and `exit_code`. Inspect the installation before retrying. |
| `invalid`, `unavailable` | Check the ID. A run can be missing, pruned or unreadable. Never substitute the latest run. |

The ID lookup omits logs, paths, diagnostics, review text and tokens.
Use `job=ID` as an alias for `id=ID`, or omit both for the usual last
run **including its log**. Older versions can ignore the ID. Treat an
unexpected result as private and unconfirmed. Clutch normally keeps the
last 20 completed runs. A recorded foreground command has
`background=false` and no launcher exit code.

### Diagnosing a plugin

- **Plugins: Status** puts missing, failed and held-back plugins first. Each row
  shows the checkout, state, and load time when available. After fixing an
  incomplete checkout or build you may only need to reload the config.
- **Plugins: Manage… → Manage a Plugin… → Details** shows one plugin's actual and
  locked commits, paths, dependencies, build result and any Lua traceback.
- **Plugins: Shell Hooks → Overview and Setup** lists pending approvals first
  and gives the startup line for each shell. **Review Hooks** shows a hook's
  path, digest and first 400 lines. It spells out invisible characters such as
  `\x1b`, `\x0d`, `\u{202e}` and `\u{200b}`. Read any remaining lines in the
  file before [approving a hook](#shell-hooks).

#### Is the plugin active?

Ask the intended running server with `rex do clutch_status --json`. After
startup, `status_source` is `runtime` and `runtime_observed` is true.
Check the plugin's `activation` field.

| Value | What the running config observed |
| --- | --- |
| `active` | Clutch loaded the plugin. |
| `on_demand` | Startup set up a lazy plugin. Its next load still has to pass the usual checks. |
| `disabled` | The plugin condition was false. Entries disabled in the spec appear separately in `disabled`. |
| `held` | A hold prevents further loading. Code loaded earlier can still be running. |
| `failed` | Clutch recorded an error for the plugin. |
| `unknown` | Clutch could not establish a runtime state. |

`full_commit` describes the checkout **now**. With revision approval,
`runtime_commit` gives the commit that Clutch verified in this runtime
when available. After a failed reload the previous config can still be
active. Check the reload result and compare both commits before attributing
activation to the new revision. Without approval, and for local plugins,
virtual plugins and Clutch itself, `runtime_commit` is absent. In that
case `active` cannot identify which commit ran. Check the reload result.

The foreground script's `cmd=status` captures the spec without starting
plugins. It reports `status_source=spec`, `runtime_observed=false` and
`activation=unknown`. The older `loaded` and `held_back` fields remain
for compatibility. They describe the Lua state that produced the answer.
An older script with no observation flag cannot confirm server activation.

### From a terminal

Use `rex do clutch_install --json` to start a background install. To wait for
completion, pass a command to `bin/clutch.lua` instead. The examples below
use the [default paths](#where-files-live) for macOS and Linux.

```sh
rex do ~/.local/share/rex/clutch/clutch.rex/bin/clutch.lua cmd=install
rex do ~/.local/share/rex/clutch/clutch.rex/bin/clutch.lua cmd=update plugin=session-names.rex
rex do ~/.local/share/rex/clutch/clutch.rex/bin/clutch.lua cmd=check json=true
rex do ~/.local/share/rex/clutch/clutch.rex/bin/clutch.lua cmd=self-update
```

Each slow step starts with a `> ` line unless you pass `json=true`. The script
prints a summary and exits with status 1 for a failed operation or 2 for a
usage error. To watch an existing job or ask the running server for a report,
use `watch` or `report`. They exit with status 1 for a failed job or a report
that found problems.

```sh
rex do ~/.local/share/rex/clutch/clutch.rex/bin/clutch.lua cmd=watch          # the latest run
rex do ~/.local/share/rex/clutch/clutch.rex/bin/clutch.lua cmd=watch job=ID   # one run, by the id in its log's path
rex do ~/.local/share/rex/clutch/clutch.rex/bin/clutch.lua cmd=report report=health   # or status, verify, profile, log, clean, shell
rex do ~/.local/share/rex/clutch/clutch.rex/bin/clutch.lua cmd=report report=status plugin=NAME   # one plugin in detail
rex do ~/.local/share/rex/clutch/clutch.rex/bin/clutch.lua cmd=report report=shell plugin=NAME    # one plugin's shell hooks, to read
```

| Argument | What it does |
| --- | --- |
| `cmd=` | Choose `sync`, `install`, `update`, `self-update`, `clean`, `restore`, `build`, `check`, `revision`, `status`, `verify`, or `health`. Use `watch` or `report` for the [pane viewers](#the-floating-pane) |
| `action=review target=update` | With `cmd=revision plugin=NAME`, [review one revision](#approving-plugin-revisions). Use a separate command to approve, skip or revoke |
| `preview=true` | With `cmd=check plugin=NAME`, [preview one update](#previewing-one-update) |
| `show_build=true` | Include the configured command and arguments in a preview or revision review printed as foreground text |
| `plugin=NAME` | Select one plugin or a comma-separated list for install, update, sync, restore, check, verify, or build. A named build runs even if current. **Clean covers the whole plugin root**. Sync skips cleanup with [explicit dependencies](#requiring-explicit-dependencies) |
| `force=true` | With `update`, `restore`, or `sync`, [discard tracked edits](#forced-updates-and-restores). With `build`, rebuild even if the last build succeeded |
| `dry_run=true` | With `clean`, list what would be removed |
| `json=true` | Print the result as JSON |
| `reload=false` | Don't reload the Rex config after a change |
| `config=PATH` | Read specs from this Rex config file. Defaults to `REX_CONFIG` or `init.lua` in [Rex's config directory](#where-files-live) |

**Selecting plugins.** Install, Update, Sync, Restore, Check, Verify and
Build match names without regard to letter case. Repeating a name selects
it once. An unknown name stops the whole request, including Sync's cleanup
step. Check for `invalid_selection` in the result and correct the list
before retrying. Omit the filter to select all plugins. A valid Sync can
still clean unused directories across the root. Use Update for a single
checkout when you want to avoid cleanup. Install and Build reject a list
that includes `clutch.rex` itself. The `clutch_verify` action accepts one
plugin name. Use `bin/clutch.lua` with `cmd=verify` for a list.

**Names that look like numbers, booleans or `null`.** The picker and
the named Clutch actions preserve the spelling when they start a job.
When calling `bin/clutch.lua` directly, pass all arguments as JSON with
the name in quotes. Rex can turn `plugin=1e3` into the number 1000.
It drops `plugin=null` altogether, which can update **every plugin**.
For example, to update just the plugin named `null`, use

```fish
rex do ~/.local/share/rex/clutch/clutch.rex/bin/clutch.lua --args '{"cmd":"update","plugin":"null"}'
```

### Config reloads

The script runs your config up to `require("clutch").setup()` to read the same
specs and options as Rex, then stops before loading plugins. If the operation
changes anything a config load uses, the script asks its server to reload.
This includes a new or changed checkout, a pending build, an incomplete update
or a new strict lockfile pin. Even a failed step can change files. A run with
nothing to do skips the reload.

The summary's `changes` field records affected plugins. Look for “touched”,
“changed”, “held back” or “pinned” in the output. If the operation raises an
error, `Git.partially_changed(err)` exposes these changes. A reload with error
diagnostics fails the run and leaves the previous config active. Look in
**Plugins: Last Background Run** for the error.

If `rex keymap` shows a new binding but the app still uses the old one, reload
the config from the Rex app. Older servers track changes to `init.lua` and
modules loaded through `require`. clutch.rex also makes plugin files and
registrations count. This includes plugins and lazy modules that a coroutine
loads while the config loads. For your own Lua modules, use `require` so those
servers notice edits.

Servers that hash the resulting keymap, including `1.0.2-snapshot.3291`, pick
up binding changes on `rex config reload` even when the key comes from
`dofile` or a data file. Appending a comment leaves the keymap hash unchanged.

When you choose the desktop from a remote pane, background commands use
`REX_SERVER` or the CLI default, as they do for jobs started at config load.
If you run a server with a custom `--listen`, set `REX_SERVER` in its
environment. When you choose the session host, its Clutch installation uses
that server's own listener for jobs, viewers and config reloads.

## Time limits

| Where the Lua runs | Time limit | What happens at the limit |
| --- | --- | --- |
| Config load at startup, reload, or `rex config check` | 5 seconds total | The load fails with “context deadline exceeded”. On reload, Rex keeps the previous config. |
| Command Palette action or `rex do <action>` | 30 seconds, independent of `rex --timeout` | Rex stops the action and the commands it started. |
| `rex do <file>.lua` | No script deadline | Individual Git and build commands still have a timeout. |

With `security.strict_lockfile` or `security.require_revision_approval`, local
Git checks share the five seconds with the rest of the config. Clutch runs
independent commands in parallel. Revision approval checks the checkout
before reading plugin metadata, before `init` and registration (even for
lazy plugins), and at activation. A spec callback or an `init` hook can
change tracked files between checks.

With either option on, **Plugins: Startup Profile** and **Plugins: Health Check**
show how much of the last completed `clutch.setup()` went to
checkout checks. Both `rex do clutch_profile --json` and
`rex do clutch_health --json` return that time as `checkout_checks_ms`.
It's part of the profile's `setup_ms`. Checks that ran together count once.
Checks that refused a plugin count too.

Each plugin's timer starts after its own activation check and can include
loading a dependency. A plugin loaded later joins the list without changing
the setup or checkout times. If a reload times out, Rex keeps the previous
config and its timings. A failed first load has no profile to read.

The config never waits for a clone, fetch, or build. Actions start that work
in a detached `bin/clutch.lua` script and return immediately. The script
writes a log and requests a reload when needed. The [floating pane](#the-floating-pane)
reads the log in a separate process. Status, Health Check, Verify Integrity,
Log, and Startup Profile return reports directly to CLI callers.

## Keeping plugins up to date

**Plugins: Check for Updates** previews changes without touching the checkout.
It fetches from the spec URL into `refs/clutch/check/<run>/*`. Each check uses
its own namespace and removes it afterwards. A killed check can leave refs
behind. Other checks leave those alone because the original run could still be
active. Checks preserve `origin`, its remote-tracking branches, tags and, on Git
2.29 or later, `FETCH_HEAD`. A missing remote branch is an error.

**Plugins: Update** fetches new commits for unpinned plugins, then updates
clutch.rex itself and rewrites the lockfile. Like Preview, it chooses the
branch name before refreshing local tracking refs and looks up its commit
in the branches fetched directly from the source. A custom Git fetch mapping
can point `origin/release` elsewhere without changing which commit Clutch
selects for `branch = "release"`.

Update checks out the exact commit it resolved even if a later fetch moves
the remote branch. If a stopped run left branch tracking unset, a later
update can repair it when the mapping points to the selected branch.
Clutch leaves custom mappings in place and keeps the upstream you chose
on an up-to-date branch. Some configurations, including fetch exclusions,
need a second fetch so the exclusions affect only Git's tracking refs.

If a spec's URL changed, Update fetches from the new source first. It uses
the checkout's `remote.origin.fetch` mappings to refresh and prune tracking
refs. For example, `origin/pr/1` follows the mapped pull request and
`^refs/heads/skip/*` keeps new `skip/` branches out of `origin/`. You can
still select an excluded branch in the spec. A tag named `release` and a branch
named `release/next` can use those short source names during a move if they
map to separate, fully qualified destinations such as
`refs/remotes/origin/stable` and `refs/remotes/origin/next`. With exclusions,
use full source names such as `refs/heads/main` too. If Clutch can't safely
translate the mappings or they are too long for the command line, it stops
before checkout. If the error names two sources that map to one destination,
give each source its own destination in `remote.origin.fetch`.

If two tracking refs would need the same path as both a file and a
directory, such as `origin/pr` and `origin/pr/1`, Update names the conflict
before it discards edits, checks out files or publishes tags. A ref that
Git will prune can give way to the other. If both must stay, give the
pull requests a separate destination in `remote.origin.fetch` and retry.

On some volumes, a local tag named `τέλος` and an incoming tag named
`ΤΈΛΟΣ` use the same file. The local tag also blocks `ΤΈΛΟΣ/v2`, which
needs a directory there. Update checks how the checkout stores those
names and stops before changing either tag if their paths conflict, including
when the source URL has not changed. It fetches ordinary updates into private
refs and checks the planned imports before publishing tags or tracking refs,
discarding edits, checking out files or running a build. The previous pin stays
in place when this check fails. Explicit tag mappings retain their force and
pruning settings, while tags fetched implicitly retain local-only tags.
The same distinction applies to `pruneTags` configuration. It applies when
custom mappings or exclusions required a configured fetch, but a standard
tracking mapping keeps local-only tags as before. Exact destinations such as
`mirror`, `tags/nightly` and `remotes/team/main` follow Git's fetch namespace
rules. Wildcard destinations must start with `refs/`.
Reftable checkouts keep distinct tag spellings even when `core.ignorecase`
is true. Choose distinct names or back up and rename the local tag before retrying.

After a default branch rename, `origin/HEAD` may still point to a branch
that Git pruned. It can block a new `origin/HEAD/topic` even when
`git for-each-ref` leaves it out. Update reports the conflict and leaves
the symbolic ref in place. Inspect its target in the plugin checkout with
`git symbolic-ref -q --no-recurse refs/remotes/origin/HEAD`. Repair the
conflicting ref or change the mapping before retrying. Unrelated dangling
refs can stay.

A branch in use by another worktree stops the switch before Clutch discards edits.
When a checkout is needed, Clutch waits for it to succeed before changing
`origin`. If Git refuses the checkout, the old source and pin stay in place.
Clutch keeps the existing pin while `origin` is missing or differs from the
spec, and while the checkout is incomplete. If a switch stops after HEAD
moves, retry Update to finish it. To go back, change the spec to the old
source and run Restore. Clean keeps the previous pin even after you change
the spec back. A forced discard that stopped partway requires a forced
retry. [Save your edits first](#forced-updates-and-restores).

A checkout with a `.git` file, such as a linked worktree, can still update
from its current source. To move to a different commit on a different
source, use a clone with its own `.git` directory so Clutch can record an
interrupted checkout.

If a build fails after the checkout moved, the result shows both the update
and the failure. The script exits with status 1 and reloads the config so
the plugin stays [held back](#build-steps) until its build succeeds.

### Previewing one update

Suppose your build runs `sh build.sh`. The command in your config can stay
the same while the script it runs changes. Open **Plugins: Manage… → Manage
a Plugin…**, choose the plugin, then **Preview Update**. Or run
`rex do clutch_check plugin=NAME preview=true --json` with the plugin's name.
The action starts a background check. Read the result in the pane or open
**Plugins: Last Background Run** on the [chosen host](#choosing-a-host).
For a remote preview, update Clutch on both machines.

Choose one installed, unpinned Git plugin managed by Clutch. Local,
development and virtual plugins and clutch.rex itself are excluded.
The preview shows the host, configured source, full current and proposed
commits, and the kind of build. It compares committed files only. Local
edits are excluded. Clutch reads your config as usual and treats the
candidate's Lua as text. It leaves the checkout, lockfile, build records
and shell approvals alone. **A preview grants no approval.** A later
Update or Sync resolves the target again and can choose another commit.

Check, Preview and Update select releases from the configured source.
A tag you kept locally after its upstream deletion no longer counts.
If no release matches `version = "*"`, Clutch tracks the branch. A missing
explicit tag or an unmatched narrower range fails. For `commit`, Clutch
must be able to trace the commit to a branch or tag it just fetched.
It refuses a commit it can't verify, even if a previous source left it
in the checkout's Git database. [Restore](#restoring-from-the-lockfile)
still uses the locked commit.

`commit` accepts only hexadecimal Git object IDs. Use the full ID or an
unambiguous prefix of at least four digits. Even a tree or blob with the
same prefix makes it ambiguous. A tag with the same name cannot override
the commit. To track a branch, replace `commit = "origin/main"` with
`branch = "main"`. Use `tag` for a tag name.

**The saved run summary and background log include file excerpts.** Check
them for secrets before sharing. Clutch strips the username, password,
query and fragment from HTTPS URLs, but paths and file contents can contain
private data. To see the configured build command and arguments too, run
the script on that machine in a private terminal. With the default macOS
and Linux paths, use

```fish
rex do ~/.local/share/rex/clutch/clutch.rex/bin/clutch.lua cmd=check plugin=NAME preview=true show_build=true
```

Only foreground text includes the extra command line. JSON output, job
summaries and background logs omit it. Lua build functions are opaque.
If Rex would read the name as a number, boolean or `null`, use the picker
or pass the script a JSON object to preserve the spelling, for example
`--args '{"cmd":"check","plugin":"1e3","preview":true,"show_build":true}'`
in place of all the `key=value` arguments.

The preview lists up to 64 changed paths from the first 64 KiB of Git's
change list. It looks for metadata first, including names that differ
only in case such as `Clutch.lua`, then common build files such as
`Makefile`, `build.sh` and `package.json`, then shell scripts. It tries up
to six files, each at most 16 KiB per revision. For each, it shows the
block between the unchanged beginning and end, with removed lines marked
`-` and added lines marked `+`. It spells out hidden characters and tabs
and shows each literal backslash as two. The same escaping applies to
the command shown by `show_build=true`. Across all files the limit is
256 lines and 32 KiB of displayed changes.

Look for **incomplete** and the notes next to each path. Clutch marks
skipped content, including binary files, links and submodules. A partial
clone can show `blob unavailable` after Update fetched a commit but
stopped before checkout. Check the file at the proposed commit in the
source repository. A build can read other files or run other programs.
Inspect those separately.

### Approving plugin revisions

By default, Update can apply future revisions and run their builds.
To decide about each revision on each host, add this option to your
existing setup and reload Rex.

```lua
require("clutch").setup(plugins, {
  security = { require_revision_approval = true },
})
```

**Plan for the first reload.** Clutch holds back every managed Git plugin
that has no matching approval, including plugins you already use. It skips
their metadata, `init` functions, lazy handlers and modules. A plugin that
depends on a held plugin also waits. Your lockfile, successful builds and
commit signatures never grant permission. Review existing installations
first, then any newly discovered dependencies. If you want to choose every
dependency yourself, also enable [explicit dependencies](#requiring-explicit-dependencies).

**If you use shell hooks**, run `rex do clutch_shell action=sync --json`
on each host after enabling the option. Check for errors before opening a
new shell. This replaces earlier loaders that may still point into live
checkouts. For managed plugins, `shell = true` now requires the separate
[hook review and approval](#shell-hooks) for each digest. Revoking revision
approval leaves separately approved shell snapshots in place. Revoke them
through **Plugins: Shell Hooks**. Already running shells and code already
loaded in Rex can keep running.

**To turn approval off**, set `security.require_revision_approval = false`
and reload. Future updates and builds no longer wait for a decision. A
successful build still counts for the same command and revision. Run Build
for pending or failed steps. Your old grants remain on this host unless
you revoke them before turning the option off. If you use `shell = true`,
sync the shell loaders again to resume automatic hook loading.

#### Review and decide

1. Open **Plugins: Review Plugin Revisions…**. Choose the host that will
   run the plugin. New installs and installed plugins awaiting approval
   come first. For an existing plugin such as `native.rex`, choose
   **Review installed · native.rex**.
2. Check the host, source, full commits, submodules, build type, build
   hash and selected file changes. Check the command in your Rex config.
   If your spec has a [`block`](../README.md#block-plugins-experimental),
   check which program Rex runs, its arguments in your config, and what the
   review says about it.
   **Review alone grants no permission.**
3. Press `a` to **Approve**. Wait for the confirmation, check the exact
   revision and press `y`. On Windows or with line input, press Enter after
   each command and type `approve` to confirm. Enter each choice separately.
   The pane ignores text the terminal marks as a paste. Use `n` to go back.
   **Approval can reload Rex and activate installed code immediately.**
4. If the pane says **Build required**, press `B` to build this plugin.
   A previous build from before you enabled approval needs to run once
   under the new grant. Otherwise look for **Active**, **Ready on demand**
   or the reason the plugin is still waiting.
5. The result lists the remaining reviews, approved operations and builds
   on this installation. Press `n` for the next installed review, then a
   missing plugin's install review. Skipped items stay on the list. The
   shortcut passes over them until you reopen the pane.

**To return to a task**, press its number for details. Use `m` and `p`
to page through longer lists. Press `r` to start the named review or
recheck, capital `B` for the named build, or `t` to go back. Choosing a
number or changing pages never starts a job. Install, Update and Restore
remain separate operations.

**The block program.** The review names the program from your spec, and says
whether the revision adds, changes, or removes it, or leaves it as it was. It
shows the program's text along with the build files when the program is a
small text file. It says when the program isn't a file in the commit, so that
the build has to make it. When a commit has the path in another letter case,
the review says that it can't tell which file runs. Write the path in your
spec the way the repository does. The program can use other files, and the
review doesn't follow a symbolic link. Arguments, environment, and settings
stay in your config. The review says when there are arguments, so check them
there. If the field isn't valid, the review says which part to check, and
**Plugins: Status** says why.

Approving the revision also approves the program and its arguments. If you add
a `block` later, or change its program or arguments, the plugin keeps working
and only the block stops at the next reload. **Plugins: Status** then says
**Block approval required**, and **Plugins: Review Plugin Revisions…** lists
**Review installed**. Until you approve, Install, Update, and Restore don't put
another commit in place for that plugin, since Rex restarts a block by itself
when its program changes. The same goes for a revision you approved before
Clutch asked about blocks, and for going back to one. `block = false` turns the
block off and needs no approval. A change to `env` or `settings` needs none
either, though it can change what the program does. A program and arguments of
more than 16 KiB can't be approved. Clutch checks the block in the config it reads.
Reload after you change it, and before you run an update.

Press `q` to close. To resume later, or if a pane cannot open, return to
**Plugins: Review Plugin Revisions…** on the same host. If you switched
panes while the job ran, focus the original pane to continue. If the
connection, installation or task changed, check Status before proceeding.

To decline, press `s` for **Skip this review**. This discards the pending
review and keeps earlier approvals. You can review it again later. Pressing
`q` before deciding leaves the review pending. Closing a pane while a job
runs leaves it running. **Plugins: Last Background Run** is read-only.

For an approved, unpinned plugin, choose **Check for changes** to see what
Update would select. If the installed revision, source and approval match,
Clutch shows **Up to date · Already approved** and keeps any pending review
intact. It still names the program of a `block`. If that block needs an
approval, you get a full review instead. **Build succeeded** means the build
ran successfully for that exact revision and approval. For **Build required**,
run **Plugins: Build**. **Command with arguments** describes a program and its
argument list.

**Approved and waiting to apply.** After approving a proposed Install,
Update or Restore, choose **Recheck Install**, **Recheck Update** or
**Recheck Restore** to see what that operation would select now. If the
proposal still has approval, the review shows **Already approved** and
keeps any pending review intact. There is no new decision token. Skip
leaves earlier grants in effect. Use Revoke to withdraw them.

To apply it, go to **Plugins: Manage… → Manage a Plugin…**, select the
plugin and run the named operation. It resolves the target again and can
apply a different revision only if that revision also has approval.
Status checks local records only. The picker and `clutch_status` show the
last matching proposal (`approved_proposal.target` and the full
`approved_proposal.commit` in JSON). The source may have moved since
then. If the hint is missing, review the target again to check it.

To inspect the installed revision again, choose **Review Installed Revision**
under **Revision Approval…**.

For another target or to **Revoke All Revision Approvals…**, open
**Plugins: Manage… → Manage a Plugin…**, select the plugin, then choose
**Revision Approval…**. If the review pane is unavailable or read-only, read that
review's log and paste its token into **Approve with Review Token…** or
**Skip with Review Token…** there on the same host. A later review that
issues a token replaces the previous one. If your connection changes or
the result is unclear, check **Plugins: Status** before trying again. Switching panes
while a job runs leaves its result intact. If Clutch cannot confirm the
current state, it shows what finished and offers no further actions.

| Review | What it selects | After approval |
| --- | --- | --- |
| Review Install | A missing plugin's install target, including the pin when `security.lockfile_install` applies | Run Install |
| Review Installed Revision | The installed commit and current build spec, including after enabling approval or editing the command | Build if prompted. Clutch reloads after changes |
| Check for changes | The configured branch, release, tag or commit of an installed, unpinned plugin | Run Update if a change is available |
| Review Restore | The lockfile commit, including for a missing plugin | Run Restore from Lockfile |

**Approving a proposed revision leaves the checkout alone.** A later
Install, Update or Restore resolves the target again. It can apply a
different revision if you already approved it. An unapproved target stops
the operation.

For example, from the repository root on the chosen host, replace
`panes.rex` with your plugin's name. Read the first command's output before
continuing. Stop at **Up to date**. If the proposal is **Already
approved**, skip the approval command and run Update separately when
ready. Otherwise use the full `TOKEN` from the report only after deciding
to approve.

```fish
rex do bin/clutch.lua cmd=revision plugin=panes.rex action=review target=update show_build=true
rex do bin/clutch.lua cmd=revision plugin=panes.rex action=approve token=TOKEN
rex do bin/clutch.lua cmd=update plugin=panes.rex
```

Other targets are `current`, `install` and `restore`. Use `action=skip token=TOKEN`
to dismiss the report or `action=revoke` to clear all approvals and pending
reviews for this plugin. For names like `null` or `1e3`, pass
[all arguments as JSON](#from-a-terminal). The Lua API is
`clutch.revision({ plugin = "panes.rex", action = "review", target = "update" })`.
A successful review returns no decision token when `preview.up_to_date`
is true or `preview.approved_for` names an operation (`install`, `update`
or `restore`). Run that operation separately. For a pending decision use
the returned `token` with the same plugin and `action = "approve"` or `"skip"`.

A review uses the [Preview Update limits](#previewing-one-update). It saves
file excerpts and any decision token in the run summary and background log. Keep
them private. Only foreground text with `show_build=true` prints configured
arguments. The build hash distinguishes shell text, argument lists, their
boundaries and step order. Review the command in your config as well.
A report can omit large files, binary data, submodule contents and other
inputs. Read the full revision separately if the excerpts leave doubts.

For a first review, a changed source, an explicit review of the installed
revision or an unapproved baseline, the comparison starts at an empty tree.
Changing the build command can require approval even at the same commit.
A missing plugin requires a temporary clone without checkout.
With a partial clone, review can
request missing selected blobs from the chosen source. An unavailable
selected blob stops the review. A review never checks out the candidate,
executes its Lua metadata or runs its build.

#### When something changes

- A new decision for this plugin requires its own review token. Approval
  resolves the target again. If the installed commit, source, proposed
  commit or command changed, review again. A different target after
  approval also requires its own grant. To choose an earlier reviewed
  target explicitly, set `commit` to its full ID while it remains reachable,
  or restore an approved pin.
- A pending or skipped update leaves the previous checkout available
  while its source and build still match. A fetch can refresh tracking refs
  and tags. Even a forced operation must have approval before discarding
  edits or moving the checkout. A failed checkout can still require
  [repair](#interrupted-checkouts).
- Changing or removing a build command requires a new decision. Use shell
  text or an argument list. Clutch refuses Lua build callbacks because it
  cannot identify their captured values. A named or forced Build still
  needs approval. A failed or interrupted build keeps the plugin held.
  Fix the cause and run Build again.
- Leave tracked files unchanged and keep extra Lua files, even ignored
  ones, outside the checkout. Move generated Lua aside, save any edits
  and repair tracked files before retrying. Plugins that need to load Lua
  from submodules or generate it inside the checkout are unsupported.
  Check `git ls-files -v` in the plugin directory for `assume-unchanged`
  or `skip-worktree` flags. Git can hide edits to those files, so Clutch
  refuses these checkouts, including sparse checkouts with skipped files.
  It also stops if the index listing exceeds 1 MiB.
- Sync can apply existing approvals. It never grants one and leaves
  removal to a separate **Clean Unused** after a reload with complete
  metadata. Automatic `install.missing` jobs and management of clutch.rex's
  own checkout are disabled in this mode.

#### Where approval applies

Clutch keeps a private record per plugin under `state_dir/revisions/`.
Each grant covers the installation, exact plugin name, configured URL,
full commit ID, submodule setting and build command. Keep `state_dir`
private to one host. Copying it to identical paths copies approval history
and installation identifiers. The hostname is a display hint. Earlier
grants let you roll back. Revoke all for a fresh start or to recover from
an unreadable or full record. Each record and each encoded approval input
has a 16 KiB limit.

This option controls which revisions Clutch uses. Approved code and build
commands still run with your privileges. You trust the local machine,
configuration, Git and its filters, executables, Clutch itself and any
native helper. Local directories, development checkouts, symlinks and
virtual plugins are outside the revision policy. Like
[strict lockfile checks](#lockfile-integrity), verification adds local Git
work at config load. Metadata and later module reads use checked bytes.
Synchronous module reads during config load rely on the verified origin,
commit and working tree checks. Clutch still checks the current commit,
grant and build record for each new module. In a coroutine or after config
load, it also rechecks the origin. If you enable both options, the pin must
match.

### Restoring from the lockfile

Commit `clutch-lock.json` with your config. **Plugins: Restore from Lockfile**
installs missing plugins and checks out the locked commits, verifying signatures
first where required. Restore uses the pinned commit even if
`security.lockfile_install = false` or the spec URL has changed. If the clone
lacks that commit, Restore fails for that plugin.
With [revision approval](#approving-plugin-revisions), the commit needs a
grant and a recorded URL must match the spec. An installed checkout must
also have the expected origin.

An unreadable commit in a configured checkout leaves the existing pin in place.
This lets you retry after a failed clone without losing the version you wanted.

A symlink in the plugin root counts as a local plugin. clutch.rex loads it but
leaves its target out of updates, restores, checks, cleanup, the lockfile and
build tracking. If the target is missing, fix or remove the broken symlink
yourself. Install won't overwrite it.

### Invalid lockfile entries

Each entry must be an object with a full 40-character commit SHA. If present,
`branch` and `url` must be strings. A null entry, short SHA, missing commit
or null branch or URL fails that plugin before install or restore changes the
checkout. The same rules apply to clutch.rex itself.

Routine operations preserve the bad entry. Update and Sync report the failure
and skip that plugin's checkout and build. To recover, restore a good lockfile,
correct or remove the entry by hand, or explicitly update the affected plugin
to record a new commit. Use **Update NAME** in its picker, `cmd=update plugin=NAME`,
`cmd=sync plugin=NAME`, or `clutch.update({ plugins = { "NAME" } })`. For
clutch.rex use **Plugins: Update clutch.rex** or `cmd=self-update`. With
`pin = true`, even a named update skips the plugin. Fix its entry by hand or
unpin it first.

### Forced updates and restores

**Save local work before using `force=true`.** For update, restore and sync,
this discards edits to tracked files, even at the target commit. It does
not apply to clutch.rex's own checkout.

- Untracked and ignored files, including staged additions and `git add -N`
  entries, are protected. Staged additions become untracked. Git checks for
  conflicts against both commits using `core.ignorecase`. A conflict stops
  the change before tracked edits are discarded.
- Resolve conflicts from a merge, rebase or `git stash pop` first. A locked or
  unreadable index also stops the operation. A checkout with a `gitdir:` file
  in place of the `.git` directory supports ordinary updates only.
- The plugin repository keeps the discarded edits at `refs/clutch/discarded`.
  Run these commands **inside that plugin's checkout** to inspect the working
  tree, staged version and prior saves respectively.

```sh
git show refs/clutch/discarded
git show refs/clutch/discarded^2
git reflog refs/clutch/discarded
```

### Interrupted checkouts

An interrupted change can appear as both updated or restored and failed.
“Files partly changed” means the plugin stays unloaded and the run requests a
config reload. If the operation lost its lock or couldn't save its results,
the error also lists plugins already installed, updated, restored, removed or
built, including changes from earlier Sync steps.

- **Missing submodules.** Retry Update to set them up at the current update
  target. Restore returns to the pinned commit. If Update stopped during
  submodule setup, that pin still points to the previous version. The build
  waits for submodule setup to finish.
- **Ordinary checkout.** Fix the reported cause, then retry normally. If the
  files or index no longer match the target, save your work before using
  [a forced retry](#forced-updates-and-restores).
- **Forced checkout.** A plain retry leaves the plugin alone. After saving your
  work, retry with `force=true`, even if upstream has moved on. Recovery reclaims
  only files the stopped run could have created where no untracked file existed
  before, and only if their bytes still match Git's committed copy.
- **File in the way.** Move the named file outside the checkout before retrying.
  This can happen with a partial write, an edit, line ending conversion,
  `ident`, a smudge filter, `working-tree-encoding`, or an old startup file that
  became untracked or ignored when the target changed.

clutch.rex keeps the plugin on hold while `.git/clutch-discard-record` or the
submodule marker exists, even if unreadable. It also holds the plugin if it
can't search `.git` or read `.git/HEAD`. Already loaded modules keep working.
The loader checks again before reading a new module or `plugin/*.lua` file.

### Updating clutch.rex

Update, Check for Updates, Restore from Lockfile, Verify Integrity, Status,
and the lockfile all include clutch.rex. Use **Plugins: Update clutch.rex**
(`cmd=self-update`) to update just the manager. Install and Clean leave it alone.

clutch.rex updates itself last. It can replace its own checkout only if it's
a Git checkout directly inside the plugin root and has no uncommitted changes
or untracked files. Even `force=true` respects these checks. If you see “not in
the plugin root” for a checkout you chose with `REX_CLUTCH_PATH`, update that
checkout yourself with Git.

**Keep development branches and stashes elsewhere.** The replacement leaves
local branches and stashes behind. Update and Restore preserve the remote,
branch tracking and partial clone settings. They also keep the checkout's
Git ref format (`files` or `reftable`) even if Git now defaults to the other
format. clutch.rex prepares the new version in a hidden `.staging-*` directory
and checks any required signature. If preparation fails, the current checkout
stays in place.

A new version can need a newer Rex than the server the run reloads. Update and
Restore then remove the staged copy, leave the current checkout as it is, and
report clutch.rex as failed with the Rex version and API revision it needs. The
lockfile keeps recording the clutch.rex that is installed. Upgrade Rex and run
them again. Until you can, pin clutch.rex with the spec below: Update and Check
for Updates then leave it alone, and the message stops. Restore doesn't read the
pin. It puts clutch.rex at the lockfile's commit, so it reports the failure again
until you upgrade Rex or restore from a lockfile that pins an older clutch.rex.
A held Restore's target isn't kept: the next operation that writes the lockfile,
such as Update, records the installed commit again. Keep a copy of the lockfile
you restored from, and restore from it again after you upgrade Rex.

To swap versions, clutch.rex moves the old directory to `.old-clutch.rex-*`,
moves the new one into place, then removes the old one. If the run stops between
the moves, the next Install or Update tries to put the old checkout back.

If the new version fails to load, Rex keeps the previous config active.
Use **Plugins: Restore from Lockfile** with a known good lockfile. If the
manager can't run, check out the known good commit manually with
`git -C ~/.local/share/rex/clutch/clutch.rex checkout <commit>` on macOS or
Linux, then reload your config.

To keep the current version, add this spec.

```lua
return {
  -- Stay at the commit you have now.
  { "kevinswiber/clutch.rex", pin = true },
}
```

A spec for clutch.rex accepts `branch`, `tag`, `commit`, `version`, `pin`,
`verify_signature`, and `url` (to update from a fork). Other fields produce
a warning and are ignored. By default, clutch.rex follows the default branch
of [its repository](https://github.com/kevinswiber/clutch.rex).
`security.verify_signature` applies to the manager. `defaults.version` does not.

## Build steps

Git reftable checkouts support forced updates and build records. Management operations resolve
their current commit through Git. The build check at startup reads refs directly. Run Check or Build
to detect a commit moved outside Clutch when the build step itself has not changed.

A managed plugin's `build` runs after install and whenever Update or Restore
moves it to a different commit. A failed build, a different commit (even after
a manual `git pull`), or a change to the build command makes the plugin need
another build. If you edit the body of a Lua build function, request a rebuild
yourself. clutch.rex can only tell that the setting is still a function.

While the plugin needs a build, clutch.rex skips its modules, `init`, `setup()`,
actions, keys, settings and modes. The Rex log warns once per plugin at config
load. Status, Health Check, Verify Integrity and Check for Updates show the
reason and the last error. Missing submodules and [interrupted checkouts](#interrupted-checkouts)
can also hold back a plugin that has no build step.

If a command fails without printing anything, the report and saved error
give its step number and exit status. Check reports before sharing them.
Clutch can include output from the command itself, and the local
[build record](#build-records) can contain the configured command.

### Retrying a build

Run **Plugins: Build** to retry pending builds, or run the script in a terminal.

The result identifies a named build, pending builds across the installation,
or a forced rebuild. It names what ran, what was already built and which plugins were
missing or had no build step. A hold marked **Before operation** describes
what Clutch found while reading the config. Check the result and reload
at the end of the run. For one plugin, **Manage a Plugin…** offers **Build**
when needed or **Rebuild** to run a successful step again.

```sh
rex do ~/.local/share/rex/clutch/clutch.rex/bin/clutch.lua cmd=build
```

Add `plugin=NAME` to rebuild one plugin, even if it is current. Add
`force=true` without a name to rebuild all plugins with a build step.
**Plugins: Sync** finishes pending builds after installing, cleaning when permitted and
updating. With `install.missing = true`, config load can start a background
build once all plugins are installed. [Revision approval](#approving-plugin-revisions) disables this automation.

Build local plugins (`dir`, `dev`, or a symlink in the plugin root) yourself.
clutch.rex skips build tracking for them. The manager itself has no build step.

### Build records

The local file `~/.local/state/rex/clutch/builds.json` stores each build's
commit, spec, time, result and any error. It also counts the builds recorded
for each plugin. Keep this file on the machine where you built the plugins.
Share `clutch-lock.json` across machines.

With [revision approval](#approving-plugin-revisions), Clutch records the
grant digest in place of the command, and **a missing record always
requires Build** for a managed plugin with a build step. The older-install
rules below apply with revision approval off.

- **No record.** Existing installs from before build tracking count as built at
  their current commit. Install, Update, Restore, Clean, Sync or Build records
  that commit on the next run.
- **Interrupted build.** Before publishing a fresh install or starting a build,
  clutch.rex records the plugin as pending. Failure to save this record stops
  the operation. If the final result can't be saved, the build counts as failed
  and the plugin stays on hold.
- **Unreadable file.** This includes a file that isn't valid JSON and one with
  a number, a string or a boolean where a plugin's record should be. Plugins
  that require a recorded build stay on hold, and clutch.rex never writes over
  the file. Restore read access or a valid backup. Moving the file aside resets
  **all** build history. If you must do this, run `cmd=build force=true` before
  reloading or existing installations will count as built.

## Shell hooks

A plugin can ship startup scripts for zsh, bash, fish and PowerShell.
By default you approve individual versions of those scripts. clutch.rex
leaves your shell's startup files alone.

1. Choose **Plugins: Shell Hooks**, select a plugin, then open **Review Hooks**.
   Check the file paths, contents and SHA-256 digests. If a file exceeds 400
   lines, open it to read the remaining lines.
2. If you trust the scripts, choose **Approve All Hooks** for that plugin.
   To approve just one shell, use a command such as
   `rex do clutch_shell action=approve plugin=NAME shell=powershell`.
3. Select your shell in the approval result, or reopen **Plugins: Shell Hooks →
   Overview and Setup**. Copy the line for your shell into its startup file
   once. Use the line shown there so it includes your configured root and the
   correct quoting. Open a new shell to try it. **Approved** means the loader
   has a pinned copy. Clutch cannot tell whether your current shell loaded it.

| Shell | Startup file |
| --- | --- |
| zsh | `~/.zshrc` |
| bash | `~/.bashrc` |
| fish | `~/.config/fish/config.fish` |
| PowerShell 7 or Windows PowerShell 5.1 | `$PROFILE` for each host. Keep the leading dot and space in the [PowerShell setup line](windows.md#powershell-hooks). |

After an install or update, **Plugins: Last Background Run** and the terminal
summary list hooks awaiting approval. Use `shell = false` to disable all of a
plugin's hooks, or `shell = { powershell = false }` for one shell.

### What approval covers

Review Hooks saves a record per plugin under `shell-reviewed/` in the state
directory. It computes the digest from the same bytes it displays. Approval
fails if a hook has changed, a new one appeared, a file couldn't be read or
hashed, or the saved record is unreadable. A review that found no hooks still
counts. If you skip review entirely, approval covers the current files.

If the review reports that the record couldn't be written, **review again
before approving**. Approval is blocked in that config until a review succeeds.
After a reload the last saved record applies. If there was never a saved
record, approval can cover the current files without a prior review.

The default approval stores SHA-256 digests in `shell-trust.json`. Loaders
source verified copies from `shell/hooks/<sha256>.<extension>` under the plugin
root. A changed hook stays out until you approve it again. If a hook cannot be
read or copied, or a loader cannot be written, the operation reports failure
and the previous loaders stay in place. Approval, revocation and loader
generation use the same [operation lock](#one-operation-at-a-time) as updates.

### Trusting future changes

These shortcuts apply to managed Git plugins only when
[revision approval](#approving-plugin-revisions) is off.

Set `shell = true` to trust all of a plugin's current and future hooks, or
`shell = { powershell = true }` for its PowerShell hooks alone. These settings
take precedence over saved approvals and revocations. Enabled zsh, bash and
fish hooks run directly from the checkout. PowerShell refreshes its checked
copy whenever loaders sync. Remove the setting to return to pinning.

PowerShell scripts must be ASCII or valid UTF-8 with a byte order mark (BOM).
Windows PowerShell 5.1 can interpret unmarked non-ASCII text as different
commands. **Review Hooks** reports an encoding problem and approval refuses the
script on every system. A leading UTF-8 BOM and CRLF line endings appear as
format notes. A lone carriage return still appears as `\x0d` with a warning.

## Security

A plugin's Lua code runs with access to Rex, your files, and your programs.
Only install plugins you trust. The sandbox below applies specifically to
plugin metadata. Clutch can't limit what a plugin does once it runs.
[Per-plugin permissions](plugin-permissions.md) says why, and what Rex would
need to do it.

### Plugin metadata and names

clutch.rex evaluates `clutch.lua` in an empty sandbox without globals or
bytecode. The allowed fields are `name`, `main`, `dependencies`, `opts` and
`shell`. Metadata cannot supply builds, lifecycle callbacks, settings, keys
or actions. These restrictions apply at every depth of the dependency tree.
Your spec wins for the same plugin. A plugin can't configure clutch.rex itself.

Plugin names must be single directory names containing only letters, digits,
`.`, `_` and `-`. Names starting with `.`, ending in `.cloning`, or matching
reserved names are rejected. A user spec for `clutch.rex` configures
[self-updates](#updating-clutchrex). See [letter case in names](#letter-case-in-names).

Shell hook paths may not contain control characters. The loader percent-encodes
labels in its comments. See [what approval covers](#what-approval-covers).

### Choosing a metadata format

Clutch reads Lua metadata by default. To try the experimental
[data-only format](writing-plugins.md#writing-a-json-manifest), choose one
of these settings in the options passed to `setup`.

| Setting | What Clutch reads |
| --- | --- |
| `pkg = { format = "lua" }` | The first file in `pkg.files` that exists. This is the default. |
| `pkg = { format = "prefer_json" }` | `clutch.json` first. Only if it is absent can a file in `pkg.files` run. |
| `pkg = { format = "json" }` | Only `clutch.json`. Clutch checks for Lua metadata without running it. |
| `pkg = { enabled = false }` | No metadata, in any format. |

If JSON is present but invalid, unreadable or too large, Clutch reports why
and stops there. It never falls back to Lua in that case. Strict lockfile
checks also apply to the JSON file, including its spelling and committed bytes.

**When switching formats**, keep any custom Lua filenames in `pkg.files`.
In either JSON mode, Clutch still looks for `clutch.json` with an empty list.
If neither the JSON file nor any configured Lua file exists, Clutch checks
for `clutch.lua` and `rex-plugin.lua`. An excluded file never runs. If the
only metadata is a Lua file Clutch cannot run, Clean and Sync keep unclaimed
checkouts and pins. With `security.explicit_dependencies = true`, Clutch also
skips that plugin and its dependents. Choose a plugin version with a valid
manifest or select a Lua file you trust, reload and preview **Clean Unused**
again.

Clutch cannot detect a custom filename you removed from the list.
Disabling metadata with `pkg.enabled = false` also disables these checks.
Declare any helpers you want to keep before making either change. A helper
missing from the selected manifest can also become eligible for cleanup.

JSON lets you read defaults without evaluating a Lua metadata program. It can
still request dependencies. To control the install list, also enable
[explicit dependencies](#requiring-explicit-dependencies). Plugin code,
builds and approved shell hooks still run with their usual permissions.

### Requiring explicit dependencies

By default, plugin metadata can add a helper to the install list. To choose
every helper yourself, try the experimental `security.explicit_dependencies`
option. For example, if a plugin asks for `shared-helper.rex`, you can choose
your own fork and keep it lazy.

```lua
require("clutch").setup({
  { "owner/my-plugin.rex" },
  { "my-fork/shared-helper.rex", lazy = true, opts = {} },
}, {
  security = { explicit_dependencies = true },
})
```

Your imports and nested dependency specs count. A disabled or unmatched
optional declaration, a checkout or a lockfile pin alone grants no permission.
Clutch uses your source, including a local override. A unique matching source
can identify a renamed helper. If the name and source point to different
plugins, resolve the conflict in your spec.

Each plugin can supply only its own defaults. Copy the settings you want
from a parent's dependency entry into your helper spec. A bare declaration
can load the helper without calling `setup()`. Include `opts = {}` to call
it with no options. Set `lazy = true` to load the helper when needed. A
plugin that starts immediately can still load its lazy helpers at startup.

1. Open **Plugins: Status**. Each supplier lists its outstanding requests,
   including nested ones. For a simple `owner/repo` request you'll see
   that name. For a URL or a local directory, inspect the supplier's
   metadata to check the source. **Plugins: Health** also shows which
   options and source overrides Clutch used.
2. Declare each helper you trust once, even if several plugins request it.
   Clutch skips the requester and its dependents, including initialization
   and triggers, while a request is unresolved. The same declarations
   govern background installs.
3. Install missing checkouts and reload. Check Status again. Declaring a
   helper makes Clutch read its own metadata, which can reveal another
   dependency. Repeat for any additional helpers.

While discovery is incomplete, Clean keeps unclaimed pins and directories.
With explicit dependencies, Sync always skips cleanup, even if metadata is
disabled or `pkg.files` is empty. Preview **Clean Unused** separately after
reloading.

You can combine this setting with [strict checks](#lockfile-integrity).
`pkg.enabled = false` switches off metadata discovery altogether. The policy
controls what Clutch installs and loads through metadata. You still trust
plugin code, configured builds and any shell hooks you enable.

### Git and staged installs

For plugin operations, clutch.rex disables Git hooks, filesystem monitoring and
the `ext` protocol. It uses `NUL` for the hooks path on Windows because Git for
Windows can treat `/dev/null` as a real directory on the current drive.
`http://` and `git://` URLs are rejected by default.

clutch.rex sets `core.autocrlf=false` to keep hook digests consistent across
machines. A plugin's own `.gitattributes` still applies. A checkout previously
converted to CRLF can show local changes. Read the
[forced update precautions](#forced-updates-and-restores) before rewriting it.

Installs clone into a hidden `.staging-*` directory under the plugin root,
check out the selected revision and verify any required signature before
moving the checkout into place. An existing directory, file or symlink blocks
the move, even if the directory is empty. On macOS and Linux the move first
claims a directory with an exclusive `mkdir`. That is Rex's own from
1.1.0-preview.3 on, and the system's before. On Ubuntu 25.10 and later,
clutch.rex uses GNU's `gnumkdir` or Perl instead of the system's. On Windows
the move fails if the destination already exists. Install and Update sweep
staging directories left by interrupted runs.

### One operation at a time

Install, Update, Clean, Restore, Sync and Build use an OS lock on
`<root>/.oplock`. The helper uses `flock`, `lockf` or Perl on macOS and Linux,
and `cmd.exe` on Windows. A second caller gets “another clutch.rex operation
is running”. If the helper dies, the operation stops before its next change
with “clutch.rex lost the operation lock”. The OS releases the lock when the
holder exits. **Leave the lock file in place.**

### Lockfile integrity

By default, Install uses the full commit SHA recorded in `clutch-lock.json`
(`security.lockfile_install = true`). If the URL in the spec changes, Install
ignores the old pin and Verify Integrity reports the mismatch. [Restore from
Lockfile](#restoring-from-the-lockfile) still requests the locked commit.
Set `security.verify_signature = true` globally or `verify_signature = true`
on one plugin to require signed commits or tags.

With `security.strict_lockfile = true`, a remote plugin must match its locked
commit at startup, during `clutch.load` and on a lazy `require()`. Modified
tracked files, unreadable working trees, and untracked or ignored Lua files
reported by Git prevent loading.

Clutch checks metadata even for lazy plugins and in background runs. It checks
the [selected format](#choosing-a-metadata-format) and tries Lua files in
`pkg.files` order when allowed, including custom filenames. Use plain relative paths and
the exact spelling in Git. The first file must be a regular file in the locked
commit and match it byte for byte. A deleted or unreadable first choice stops
discovery. Clutch never runs a later file to replace it. Local directories,
development checkouts and links to local plugins keep their usual trust model.

**If Clean is deferred**, read the reason in the preview or run summary.
A missing checkout, rejected metadata or a checkout changed during the run
can hide a dependency. Before removing directories or pruning pins, Clutch
checks whether the selected metadata changed since it read the spec.
It keeps unclaimed directories and lockfile entries until it can read the spec again. Install missing plugins or repair
the checkout, reload and preview Clean again. If a helper added by metadata
has its own metadata, declare that helper in your spec so Clutch can check
its dependencies before cleaning. Use `lazy = true` to keep it on demand.
After repairing a plugin, reload and run **Restore from Lockfile** again if
a helper from its metadata is still at the wrong commit.

During repair, a previously active, approved shell hook can stay active if its
file still matches the approved digest. Clutch checks the repaired metadata
before using its shell paths. Revoke approval to stop using the hook.

With strict lockfile checks or revision approval, HEAD must still match the
verified commit on the first read of each module or `plugin/*.lua` file.
During config load, Clutch checks each directory between the plugin's own
root and that file. A `.git` file, a `.git` directory or an inconclusive
answer stops the read. Keep Lua that Clutch loads in the plugin's own
repository. A submodule used for other purposes can stay in place.

After config load or in a coroutine, the loader checks that the file is a
regular file in the verified commit and runs the exact bytes
it checked. This includes a coroutine that calls `setup()` itself.
Staged edits, tracked symlinks and converted line endings fail this check. It
costs one Git process per file plus one per plugin.

## Where files live

The table uses the default macOS and Linux paths. `XDG_CONFIG_HOME`,
`XDG_DATA_HOME` and `XDG_STATE_HOME` move the corresponding directories.
`REX_CONFIG` selects a config file and its parent becomes the config directory.
See [Windows paths](windows.md#files-and-builds) for the Windows defaults.

| Path | Contents |
| --- | --- |
| `~/.config/rex/init.lua` | Rex config and the clutch.rex bootstrap |
| `~/.config/rex/plugins/` | Plugin specs imported with `{ import = "plugins" }` |
| `~/.local/share/rex/clutch/clutch.rex/` | clutch.rex itself (set `REX_CLUTCH_PATH` to use another checkout) |
| `~/.local/share/rex/clutch/<name>/` | Installed plugins |
| `~/.local/share/rex/clutch/shell/` | Generated shell hook loaders, and snapshots of approved hooks under `hooks/` |
| `~/.config/rex/clutch-lock.json` | Lockfile |
| `~/.local/state/rex/clutch/` | Shell hook and revision approvals and other state |
| `~/.local/state/rex/clutch/shell-reviewed/` | SHA-256 digests of the last review, used to check that the hooks you approve match what you read |
| `~/.local/state/rex/clutch/builds.json` | Which commit each plugin's `build` last ran for, and whether it worked |
| `~/.local/state/rex/clutch/config-load/` | Digests of loaded plugins and registrations, kept so older Rex servers notice key changes. Safe to delete |
| `~/.local/state/rex/clutch/jobs/` | `last.json` names the latest run. Files in `locks/` identify background runs holding the operation lock |
| `~/.local/state/rex/clutch/jobs/runs/` | Status, log and process ID for each active run and the latest 20 finished runs |

## Letter case in names

Plugin names are case-insensitive on every system. `shell` and `clutch.rex`
are reserved in any case. If two specs use names that differ only in case,
clutch.rex reports an error, ignores the second declaration, and preserves
its directory and lockfile entry. Give one plugin a different `name`.

**Before renaming a plugin**, move any work you want to keep out of its
checkout. A new name normally means a fresh clone without the previous
lockfile pin. The next Clean can remove the old directory.

If you change only the case, the result depends on the filesystem.

- **Case-sensitive** filesystems treat this as a regular rename.
- **Case-insensitive** filesystems, the usual macOS and Windows defaults, keep
  the same directory and commit. Run **Plugins: Install** to write the new
  spelling to the lockfile. With `security.strict_lockfile`, the plugin stays
  unloaded until that entry exists. Builds, revision grants and shell approvals also use the
  exact spelling, so expect a new build and fresh approval requests.

Clean keeps a differently capitalized directory if there's no exact match
for the configured name. It could be the active checkout.

[Back to the README](../README.md)
