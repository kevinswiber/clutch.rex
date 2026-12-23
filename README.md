<h1 align="center">
  <img src="docs/brand/first-use.svg" alt="clutch.rex" width="520">
</h1>

<p align="center">
  <a href="https://github.com/kevinswiber/clutch.rex/actions/workflows/ci.yml"><img src="https://github.com/kevinswiber/clutch.rex/actions/workflows/ci.yml/badge.svg?branch=main" alt="CI on main"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache--2.0-blue.svg" alt="Apache License 2.0"></a>
</p>

**clutch.rex is a Lua plugin manager for [Rex](https://www.superlogical.com/rex/docs).**
Declare plugins in your Rex config and load them when you need them.
If you use Rex on more than one machine, you can manage your desktop
and remote plugins from the same window. Clutch works on macOS, Windows,
and Linux.

## Features

- Install, build, and update plugins in the background from the Command Palette or terminal.
- Load plugins at startup or on demand with a key binding, action, or `require()`.
- Choose [which host to manage](#local-and-remote-plugins) from a remote pane.
- Restore the same plugin versions on another machine with `clutch-lock.json`.
- Opt into [reviewing plugin revisions and builds](docs/operations.md#approving-plugin-revisions) before installing or updating.
- Review and approve [shell hooks](docs/operations.md#shell-hooks) before enabling them.
- [Develop a plugin locally](docs/writing-plugins.md#try-a-local-plugin) without publishing it.

## Requirements

On each machine where you install Clutch, you’ll need both tools on your `PATH`.

- **Rex** (includes Lua) — run `rex version` to check.
- **Git** ([Git for Windows](docs/windows.md) on Windows) — run `git --version` to check.

[Installation](#installation) · [Example plugins](#example-plugins) · [Commands](#commands) · [Plugin specs](#plugin-specs) · [Options](#options) · [Write a plugin](docs/writing-plugins.md)

## Installation

### Find your Rex config

Run `rex config check` in a local pane on the machine running your Rex server.
Check `path:` for the config file and `exists:` to see whether you need to create it.
If the server was started with an explicit `--config` path, check that
file with `rex config check PATH`.

| Platform | Default [Rex config file](https://www.superlogical.com/rex/docs/customize/config) |
| --- | --- |
| macOS and Linux | `~/.config/rex/init.lua` |
| Windows | `%APPDATA%\rex\init.lua` |

On macOS and Linux, `XDG_CONFIG_HOME` replaces `~/.config` when set.
`REX_CONFIG` selects a different file. Clutch uses its parent directory for
plugin imports by default. See [where files live](docs/operations.md#where-files-live)
for custom paths.

### Quick start

On **macOS and Linux**, follow the steps below. For **Windows**,
use the [Windows setup guide](docs/windows.md).

Try [session-names.rex](https://github.com/kevinswiber/session-names.rex)
to name a new session and pick its working directory.

**1. Set up clutch.rex.** Add this block to the config file you found above,
creating the file if needed. On first load, it clones clutch.rex in the
background and asks Rex to reload. Later loads read your plugin specs.

```lua
local home = assert(os.getenv("HOME"))
local data = os.getenv("XDG_DATA_HOME")
if not data or data == "" then data = home .. "/.local/share" end
local clutchpath = os.getenv("REX_CLUTCH_PATH") or (data .. "/rex/clutch/clutch.rex")

local f = io.open(clutchpath .. "/lua/clutch/init.lua", "r")
if f then
  f:close()
  package.path = clutchpath .. "/lua/?.lua;" .. clutchpath .. "/lua/?/init.lua;" .. package.path
  require("clutch").setup({
    { import = "plugins" },
  })
else
  -- First start: clone clutch.rex in the background, then reload this config.
  -- Rex stops a config load after 5 seconds, so nothing here waits for git.
  rex.exec.start({ "/bin/sh", "-c",
    'exec >/dev/null 2>&1; git clone --filter=blob:none "$1" "$2" && exec /bin/sh "$2/bin/reload"',
    "sh", "https://github.com/kevinswiber/clutch.rex.git", clutchpath,
  }, { detach = true, env = { GIT_TERMINAL_PROMPT = "0" } })
end
```

**2. Add your first plugin.** Create a `plugins/` folder beside the config
file and save this as `session-names.lua` inside it. Change `~/projects` to a directory you use.

```lua
return {
  "kevinswiber/session-names.rex",
  opts = { dir_roots = { "~/projects" } },
}
```

**3. Start Rex or run `rex config reload`.** Once **Plugins: Install** appears in
the Command Palette, run it. It installs missing plugins, records their commits
in `clutch-lock.json` beside your config, and reloads Rex. You can close the
progress pane while it runs.

**4. Check the result.** Open **Plugins: Status** and look for
`session-names.rex`. In a local session, try **New Session…** in the Command
Palette. If the plugin didn't load, open **Plugins: Health Check** or
**Plugins: Last Background Run**.

For automatic naming on the first `cd` and the session picker at launch,
[set up shell hooks](docs/operations.md#shell-hooks) for session-names.rex.

**Approval alone leaves your shell profile unchanged.** After **Approve All Hooks**,
select a row to open **Overview and Setup**. Copy your shell's loader line
to its startup file (for example, `~/.zshrc` for zsh), then open a new pane.

Commit `clutch-lock.json` alongside your Rex config. On another machine, use
**Plugins: Restore from Lockfile** to install those exact commits.

## Example plugins

| Plugin | What you can do |
| --- | --- |
| [kevinswiber/session-names.rex](https://github.com/kevinswiber/session-names.rex) | Name a session, pick a local or remote project directory, or let your first `cd` name the session with a shell hook. |
| [kevinswiber/panes.rex](https://github.com/kevinswiber/panes.rex) | Rotate a split, pull a pane from another window in the same session, or find a pane by title, directory, or program. |
| [kevinswiber/workspaces.rex](https://github.com/kevinswiber/workspaces.rex) | Open tabs, splits, and floating panes from a workspace file on macOS. Keep shell history separate per session. |

## Local and remote plugins

**Where should I install a plugin?** Start on your desktop for Command Palette
actions and key bindings. Rex for Mac and Windows load them there, even when
you’re working in a remote session. A desktop plugin can use Rex’s session
API to move a pane or rename a tab on the remote host.

Some features also need code on the machine running the session. For example,
with **session-names.rex** on your Mac, you can type a name for a new Ubuntu
session. To pick from Ubuntu’s project directories, install the plugin there
too and [enable project sharing on Ubuntu](docs/writing-plugins.md#a-remote-project-picker).
Sharing is off by default.

**Which installation am I managing?** Each host keeps its own plugin specs,
checkouts, lockfile, and shell hook approvals. With an Ubuntu session focused,
try **Plugins: Status**. By default, Clutch
[asks which host to manage](docs/operations.md#choosing-a-host) for palette
commands and key bindings. Choose **ubuntu** to see Ubuntu’s plugins or
**This Mac** (**This PC** on Windows) to see your desktop’s. Updates and
approvals apply only to the host you choose.

The remote option needs a version of Clutch with host selection and actions
enabled on both machines. Local panes skip the question, and so does a pane
that a local session runs on another host (`rex split --host`).

## Commands

Open **Plugins: Manage…** in the Command Palette to manage all plugins or
choose one. From a terminal, commands use the Rex server you connect to.
For example, `rex -S ubuntu do clutch_status --json` selects Ubuntu directly.

| Command Palette | Terminal | What it does |
| --- | --- | --- |
| **Plugins: Status** | `rex do clutch_status --json` | Show installed versions, load times, and errors. |
| **Plugins: Install** | `rex do clutch_install --json` | Install missing plugins and run their builds. |
| **Plugins: Check for Updates** | `rex do clutch_check --json` | Preview available updates without changing checkouts. |
| **Plugins: Review Plugin Revisions…** | `rex do clutch_revision plugin=NAME action=review target=update --json` | [Review an exact revision and build](docs/operations.md#approving-plugin-revisions) on the selected host when enabled. |
| **Manage a Plugin… → Preview Update** | `rex do clutch_check plugin=NAME preview=true --json` | [Compare one plugin's commits](docs/operations.md#previewing-one-update) before updating. The run saves selected file excerpts. |
| **Plugins: Update** | `rex do clutch_update --json` | Update unpinned plugins and clutch.rex. |
| **Plugins: Restore from Lockfile** | `rex do clutch_restore --json` | Return to the commits in `clutch-lock.json`. |
| **Plugins: Sync** | `rex do clutch_sync --json` | Install missing plugins, remove unused directories when permitted, update plugins, and finish pending builds. |

With revision approval enabled, **Plugins: Review Plugin Revisions…**
shows remaining reviews, builds and approved changes on this host.
After a decision, use `n` for the next review or a task's number to
inspect it. You can come back to a build later. An approved Install,
Update or Restore still needs a [separate action](docs/operations.md#review-and-decide).

**Before cleaning**, run `rex do clutch_clean dry_run=true --json` to see which
directories **Clean Unused** or **Sync** would remove. **Sync** normally cleans the whole
plugin directory even when you name one plugin. With explicit dependencies
enabled, run **Clean Unused** separately after reloading. Use **Install** if you only
want to add missing plugins. With [strict lockfile checks](docs/operations.md#lockfile-integrity),
Clutch defers cleanup if it cannot tell which dependencies you still need.

By default, plugins can request additional helpers through their metadata.
To choose each helper yourself, enable [explicit dependencies](docs/operations.md#requiring-explicit-dependencies).
**Plugins: Status** lists requests that need a decision. The requesting
plugin and its dependents wait until you declare the helper, install it
and reload.

### From a terminal

Actions such as `clutch_install` start a background run. Save the returned
ID. `rex do clutch_job --json` shows the latest run and its log, which can
belong to a later command. The [agent guide](docs/agent-workflow.md) shows
how to follow one run, select a literal plugin name and verify an update
with a person reviewing it.

To wait for the result in a terminal or script, run `bin/clutch.lua`
directly. This example uses the default macOS and Linux paths.

```sh
rex do ~/.local/share/rex/clutch/clutch.rex/bin/clutch.lua cmd=install
```

If you set `XDG_DATA_HOME`, replace `~/.local/share` with its value.
The [operations guide](docs/operations.md) covers all actions, CLI flags,
[the floating pane](docs/operations.md#the-floating-pane), and
[recovery after an interrupted update](docs/operations.md#interrupted-checkouts).

## Plugin specs

A spec tells clutch.rex where to find a plugin and how to load it. Each file in
`plugins/` can return one spec or a list. For example, add `plugins/panes.lua`
next to your first spec, reload the config, and run **Plugins: Install**.

```lua
return { "kevinswiber/panes.rex", opts = {} }
```

An empty `opts` table calls the plugin's `setup()` with its defaults. Use
`lazy = true` for a plugin you can load on demand. Declare its action or key in
the spec so Rex knows the trigger before the plugin loads. Calling `require`
from the config loads the module right away, even inside a coroutine.
If `rex keymap` shows the new key but the app still uses the old one, see
[config reloads](docs/operations.md#config-reloads).

To work on a plugin locally, set `dir` to its checkout or add `dev = true` to
use the copy under `dev.path`. The [sample specs](examples/config-specs/plugins/example.lua)
show lazy actions, keys, a virtual plugin for key bindings, and an experimental
block plugin.
You can also group specs in
`plugins/<group>/init.lua`, put helper modules alongside it, or use a Neovim-style
`lua/plugins/` directory. Load helpers with `require("plugins.<group>.helper")`.

### Fields

<details>
<summary>Plugin fields, types, and defaults</summary>

| Field | Type | What it does |
| --- | --- | --- |
| `[1]` | string | `"owner/repo"` (GitHub), a Git URL, an absolute path, or a path starting with `~/` or `./` |
| `import` | string or function | Load specs from a module or directory such as `"plugins"`. A function that returns specs also needs a `name` |
| `name` | string | Directory name under the plugin root. Defaults to the repo name. Letters, digits, `.`, `_`, `-`. Two plugins can't have names that differ only in letter case |
| `url` | string | Git URL, if not given as `[1]`. When a repository moves, [Update honors the checkout's tracking mappings](docs/operations.md#keeping-plugins-up-to-date) and checks for ref conflicts before checkout, including dangling symbolic refs and names that share a path on disk. Use full source names in mappings with exclusions |
| `dir` | string | Use a local directory instead of cloning |
| `dev` | boolean | Use your local copy under `dev.path` instead of the remote |
| `virtual` | boolean | A spec with no code, for grouping `settings`, `modes`, and `keys` |
| `main` | string | Module whose `setup(opts)` is called. [Inferred from the plugin name](docs/writing-plugins.md#how-clutchrex-finds-the-entry-point) when omitted |
| `opts` | table or function | Pass options to the plugin's `setup()` function. Use `{}` for defaults |
| `config` | function or boolean | Set `true` to call `setup()` without specifying `opts`, `false` to skip it, or supply your own `config(plugin, opts)` |
| `init` | function | Runs at startup before any plugin loads, even for lazy plugins |
| `lazy` | boolean | Load on first `require()`, action, or key instead of at startup |
| `event` | reserved | Marks the plugin lazy by default. Events do not currently trigger loading |
| `priority` | number | Load order for plugins that load at startup (higher first, default 50) |
| `dependencies` | string or list | Plugins to load before this one |
| `enabled` / `cond` | boolean or function | `enabled = false` removes a plugin from the config, so **Clean Unused** can delete it. `cond = false` keeps it installed without loading it |
| `specs` | string or table | Declare additional top-level specs alongside this plugin |
| `deactivate` | function | Run when the loader deactivates this plugin |
| `optional` | boolean | Only applies if another spec also declares this plugin |
| `branch` / `tag` / `commit` | string | Use the source's branch or tag name, even with [custom Git fetch mappings](docs/operations.md#keeping-plugins-up-to-date). `commit` requires a full hexadecimal ID or an unambiguous prefix of at least four digits. [Check and Update](docs/operations.md#previewing-one-update) require a commit reachable from the source's branches or tags |
| `version` | string or `false` | Select an upstream release tag with a semver range such as `"^1.0"` or `"*"`. Use `false` to opt out of `defaults.version` |
| `pin` | boolean | Never update |
| `submodules` | boolean | Set up Git submodules (default `true`). A plugin with incomplete submodules waits for a successful update or restore before building or loading |
| `build` | string, list, or function | Run a shell command, argument list or Lua function after install or a change of commit. The plugin doesn't load until its build has succeeded for the commit it's on (see [Build steps](docs/operations.md#build-steps)) |
| `block` | string, table, or `false` | Experimental, Rex 1.1. Run a program in the plugin's checkout as a Rex block plugin (see [Block plugins](#block-plugins-experimental)) |
| `actions` | list or function | Rex actions to register (Command Palette and `rex do`) |
| `keys` | list or function | Key bindings such as `{ "cmd+shift+t", "action_name", args = {...} }` |
| `settings` / `modes` | table or function | Rex settings and key modes |
| `shell` | boolean or table | Configure the plugin's shell hooks (see [Shell hooks](docs/operations.md#shell-hooks)) |
| `verify_signature` | boolean | Require signed commits or tags for this plugin |

</details>

When specs name the same plugin, clutch.rex merges nested `opts`, `settings`,
and `modes`, combines `keys`, `actions`, and `dependencies`, and takes the last
value for other fields. **Plugins: Health Check** reports misspellings and
invalid types. For editor checks, put `---@type ClutchSpec` above `return` and add
clutch.rex's [lua/](lua/) directory to the Lua language server's `workspace.library`.

### Block plugins (experimental)

Rex 1.1 can run a plugin's program next to the server as a block plugin. Rex
hasn't documented this yet, so the field may change. Set `block` to the
program's path inside the plugin's checkout, as the plugin's README says:

```lua
return {
  "owner/weather.rex",
  build = "make",
  block = { program = "bin/weather", args = { "--units", "metric" } },
}
```

`block = "bin/weather"` is short for `{ program = "bin/weather" }`. The table
also takes `env` (names and string values) and `settings` (plain data for the
program). The path has no leading `/` or `~`, no `.`, `..` or `.git`, and no
backslashes.

clutch.rex declares the program to Rex while the config loads, under the name
`clutch.` and the plugin's name in lower case. Rex takes a name of at most 64
bytes, so the plugin's name can have at most 57. It does that only when the
plugin may load: installed, not held back, `cond` not false, and passing the
checks of `security.strict_lockfile` and `security.require_revision_approval`
when those are on. With revision approval, the program and its arguments [need
an approval too](docs/operations.md#review-and-decide). A lazy plugin's
program runs too. A plugin with `build` also needs a successful build that
clutch.rex ran on this machine, with the build step it has now and for the
commit it is on (a reftable checkout is an exception, see below). If
**Plugins: Status** says its build was assumed (not run by clutch.rex), choose
**Rebuild** once from **Manage a Plugin…**. A local checkout (`dir` or
`dev = true`) needs no build record, so its program runs whether or not you
have built it.

When a run installs, updates, or builds the plugin, the reload at its end
restarts the program. Rex also restarts it within about a minute when the
program file changes. A local checkout's program restarts only at a reload
after its commit changes, or when the program file changes.

A checkout in Git's reftable format changes two of these rules, since
clutch.rex can't read its commit from `.git` while the config loads. For a
plugin with `build`, the build is compared with the checkout's commit only
when `security.strict_lockfile` or `security.require_revision_approval` is
on, since their checks read the commit another way. With neither on, a
successful build with the current build step counts, whatever commit it was
for. The program of a plugin without `build` restarts only when the program
file changes.

**Plugins: Status** says whether clutch.rex declared the program, and why not.
**Plugins: Health Check** asks Rex whether it runs, and warns about one that
crashes, that Rex can't start, that Rex gave up on, or that couldn't be
declared. Rex starts a crashed program again a few times, with longer and
longer pauses, so the answer is about that moment. Check again if it says the
program is starting. In a terminal, use `rex do clutch_health --json` or
`rex server status`. The script's `cmd=health` can't tell, since it doesn't
run in the server that loaded your config.

On Windows and on a Rex without block plugins, such as 1.0.1, clutch.rex
declares no block, the plugin's Lua loads as usual, and Health Check notes it.

Names that start with `clutch.` belong to clutch.rex. Rex keeps the first
entry with a name. So an entry of your own under such a name wins when your
config makes it before `setup()`, and Status and Health Check can't tell. If
you declared the plugin's program with `rex.plugin` under another name, remove
that entry when you add `block`, or two copies run. Rex gives each block a
state directory named after it, so renaming the plugin starts its program with
an empty one. clutch.rex doesn't check symbolic links in the checkout or
whether the program is executable. If Rex can't start the program, Health
Check says so.

### Letter case in names

Plugin names are unique regardless of case. The names `shell` and `clutch.rex`
are reserved. Before renaming a plugin, see
[how renames affect checkouts, pins, and approvals](docs/operations.md#letter-case-in-names).

## Options

Pass options as the second argument to the existing `setup` call in `init.lua`.
You can also pass one table with the plugin specs under `spec`. This example
checks managed checkouts against the lockfile and sets a key for **Plugins: Manage…**.

```lua
require("clutch").setup({ { import = "plugins" } }, {
  actions = { key = "cmd+shift+p" },
  security = { strict_lockfile = true },
})
```

<details>
<summary>Configuration options and defaults</summary>

| Option | Default | What it does |
| --- | --- | --- |
| `root` | `~/.local/share/rex/clutch` | Where clutch.rex clones plugins |
| `config_dir` | `~/.config/rex` | Where to find spec imports |
| `state_dir` | `~/.local/state/rex/clutch` | Build records, revision and shell approvals, and background jobs |
| `lockfile` | `~/.config/rex/clutch-lock.json` | Lockfile path |
| `spec` | none | Plugin specs or a module name when passing a single options table to `setup` |
| `install.missing` | `false` | At config load, start a background install for missing plugins or [build](docs/operations.md#build-steps) pending ones if all are installed. Skip while busy and retry the same set at most once every 10 minutes. Set `REX_CLUTCH_NO_INSTALL=1` to skip both for one run |
| `defaults.lazy` | `false` | Set to `true` to defer loading by default. Dependencies and plugins with declared keys or actions already default to lazy loading. Virtual plugins default to startup |
| `defaults.cond` | none | Default loading condition for plugins that omit `cond` |
| `defaults.version` | none | Default `version` for every plugin, e.g. `"*"` for the latest release tag |
| `concurrency` | `8` | Parallel Git and build processes |
| `native` | `false` | Use an optional [native helper](docs/native-helper.md) for filesystem and process work in place of `find`, `mkdir`, `cmd` and the like. `true` for the one native.rex installs, or the absolute path of another |
| `git.url_format` | `"https://github.com/%s.git"` | How `"owner/repo"` becomes a URL |
| `git.filter` | `true` | Use partial clones (`--filter=blob:none`) |
| `git.timeout` | `120` | Timeout in seconds for each Git or build command |
| `git.log` | `{ "-8" }` | Arguments for Git history when no limit is specified |
| `git.submodules` | `true` | Default for each plugin's `submodules` |
| `dev.path` | `"~/projects"` | Where `dev = true` plugins are looked up (a string, or a function of the plugin) |
| `dev.patterns` | `{}` | URL substrings that turn on `dev` automatically |
| `dev.fallback` | `false` | Use the remote when the local copy is missing |
| `pkg.enabled` | `true` | Read [plugin metadata](docs/writing-plugins.md#plugin-metadata-clutchlua) from installed plugins |
| `pkg.format` | `"lua"` | [Experimental JSON metadata](docs/operations.md#choosing-a-metadata-format). Use `"prefer_json"` to try JSON first or `"json"` to disable Lua metadata |
| `pkg.files` | `{ "clutch.lua", "rex-plugin.lua" }` | Lua metadata filenames, in order. In either JSON mode, an empty list still allows `clutch.json` and [protects cleanup](docs/operations.md#choosing-a-metadata-format) for standard Lua-only plugins |
| `security.lockfile_install` | `true` | Install the exact commits in the lockfile (Restore from Lockfile always does) |
| `security.explicit_dependencies` | `false` | [Experimental](docs/operations.md#requiring-explicit-dependencies). Require a user spec for every helper and leave cleanup to a separate Clean |
| `security.require_revision_approval` | `false` | [Review each managed Git plugin](docs/operations.md#approving-plugin-revisions), including existing installs, before its metadata, code or build can run. Disables automatic missing installs and self-updates |
| `security.strict_lockfile` | `false` | Check managed plugins against the lockfile before reading metadata and loading code |
| `security.verify_signature` | `false` | Require signed commits or tags for every plugin |
| `security.allow_insecure_urls` | `false` | Allow `http://` and `git://` URLs |
| `actions.enabled` | `true` | Register the **Plugins:** commands |
| `actions.category` | `"Plugins"` | Command Palette category for the built-in actions |
| `actions.key` | `false` | Key for the **Plugins: Manage…** picker, e.g. `"cmd+shift+p"` |
| `ui.host` | `"ask"` | In a remote session, [choose the host](docs/operations.md#choosing-a-host) or set `"current"` to use the focused session's server automatically |
| `ui.pane` | Enabled | Set to `false` to show reports and background runs in pickers on this installation |
| `ui.pane.bounds` | `{ 0.15, 0.15, 0.7, 0.7 }` | Position and size of the [floating pane](docs/operations.md#the-floating-pane) as fractions of the window, in the order x, y, width, height |
| `ui.pane.cross_host` | `"session"` | When you choose the desktop from a remote pane, reuse a Clutch session or set `"picker"` to show results in the palette |

</details>

The paths above use the macOS and Linux defaults. See
[where files live](docs/operations.md#where-files-live) for custom locations and
[Windows paths](docs/windows.md#files-and-builds).

## Keeping plugins up to date

Run **Plugins: Check for Updates**, review the changes, then run **Plugins: Update**.
Update checks for conflicting tag paths before publishing fetched refs, including
Unicode spellings that share a path when the source URL is unchanged. Resolve
the named conflict and retry. When changing a plugin's URL, use the source names
in a mapping conflict to check `remote.origin.fetch` for duplicate destinations.
A refused import preserves local edits and the pin.
Review the lockfile diff before committing it. **Plugins: Restore from Lockfile**
uses the lockfile currently on disk, so restore a previous copy first to roll back.

When clutch.rex updates or restores itself, it keeps the checkout's Git ref
format even if Git now uses a different default for new clones.

A new clutch.rex can need a newer Rex than the server that runs the update.
Update and Restore then keep the clutch.rex you have and report which Rex the new
one needs. Upgrade Rex and run them again. Until you can, [pin clutch.rex](docs/operations.md#updating-clutchrex)
so that Update and Check for Updates leave it alone. Restore ignores the pin and
follows the lockfile, so restore from one that pins an older clutch.rex instead.

- [Update or pin clutch.rex itself](docs/operations.md#updating-clutchrex)
- [Retry a failed build](docs/operations.md#build-steps). If the command prints
  nothing, the report gives its step number and exit status.
- [Review shell hooks](docs/operations.md#shell-hooks)
- [Check lockfile integrity and signatures](docs/operations.md#security)

To review each update first, set `security = { require_revision_approval = true }`
in your setup options. This also holds existing installs until you review them.
Open **Plugins: Review Plugin Revisions…** and choose a plugin. For an
approved, unpinned plugin, **Check for changes** shows whether there's
anything to review. If prompted, read the changes, then **Approve** and
confirm, **Skip this review**, or **Close**.
You can build an approved checkout or review the next plugin in the same
pane. For a proposed revision, run Install, Update or Restore separately.
See [migration and rollback](docs/operations.md#approving-plugin-revisions)
before enabling this on a working installation.

With strict lockfile checks or revision approval, keep a managed plugin's Lua
[inside its own repository](docs/operations.md#lockfile-integrity). Clutch
won't load modules or startup files from a nested checkout, including a Git
submodule.

Local Git checks count toward [Rex's five-second config limit](docs/operations.md#time-limits).
On one Windows 11 VM, [an approved plugin without metadata](docs/decisions.md#47-a-strict-check-starts-its-git-commands-together)
took about 235 ms to load at startup. To see how much of `clutch.setup()`
went to verifying your plugins, open **Plugins: Startup Profile** or
**Plugins: Health Check**. If a reload times out, both reports still
describe the last successful load.

Only install plugins you trust. Their Lua runs in Rex, and
[Clutch can't limit what it does](docs/plugin-permissions.md). Shell integration
is separate and requires approval by default.

## Writing a plugin

Start with the [single-file example](examples/minimal-plugin/hello.lua) or the
[structured plugin](examples/structured-plugin). The
[plugin authoring guide](docs/writing-plugins.md) explains how clutch.rex finds
your module, passes options, and registers actions and keys. See
[where plugin code runs](docs/writing-plugins.md#where-plugin-code-runs)
to build a feature that spans the desktop and a session host.

## Developing clutch.rex

[Report an issue](https://github.com/kevinswiber/clutch.rex/issues) or see
[Contributing](CONTRIBUTING.md) for local setup, tests, and pull requests.

## License

[Apache License 2.0](LICENSE). Inspired by [folke/lazy.nvim](https://github.com/folke/lazy.nvim).
