# clutch.rex

A plugin manager for [Rex](https://www.superlogical.com/rex/docs). You list plugins in Lua files under your Rex config; clutch.rex clones them from git, pins them in a lockfile, and loads them when Rex starts or when you first use them. It is modeled on [lazy.nvim](https://github.com/folke/lazy.nvim) and written in plain Lua 5.1 for Rex's GopherLua runtime.

- **Declare plugins in Lua.** `"owner/repo"` for GitHub, a git URL, or a local directory. Split specs across files and import them.
- **Reproducible installs.** `clutch-lock.json` records the exact commit of every plugin; commit it with your config and restore it anywhere.
- **Lazy loading.** A plugin can load on first `require()`, first use of one of its actions, or first press of one of its keys.
- **Safe by default.** Installs are staged and verified before they land, git runs with hooks disabled, plugin shell hooks need your approval, and optional signature checks are supported.
- **Commands in Rex.** Everything is in the Command Palette under **Plugins:** and scriptable with `rex do clutch_* --json`. Long operations run in the background, outside Rex's time limits, and show their progress and result in a floating pane, where the reports (health, integrity, logs) open too; `bin/clutch.lua` runs them from a terminal.

## Requirements

- Rex on macOS, Linux, or [Windows](docs/windows.md).
- `git` on the machine that runs the Rex server.

## Quick start

On Windows, use the [Windows bootstrap](docs/windows.md#automatic-install) or [clone manually](docs/windows.md#manual-install). The bootstrap below uses a Unix shell.

**1. Add the bootstrap to `~/.config/rex/init.lua`.** On first start it clones clutch.rex in the background and reloads the config when the clone is done; after that it loads your plugin specs from `~/.config/rex/plugins/`. Keep your existing `init.lua` content; add this to it.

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

**2. Add a plugin.** Create `~/.config/rex/plugins/session-names.lua`:

```lua
return {
  "kevinswiber/session-names.rex",
  opts = { dir_roots = { "~/projects" } },
}
```

**3. Install it.** Run **Plugins: Sync** from the Command Palette. It runs in the background: it clones missing plugins, writes `~/.config/rex/clutch-lock.json`, and reloads your config so they load. A floating pane shows what it is doing and how it ended; **Plugins: Last Background Run** opens it again.

From a terminal, run the same operation and watch its results:

```sh
rex do ~/.local/share/rex/clutch/clutch.rex/bin/clutch.lua cmd=sync
```

(Use `$XDG_DATA_HOME/rex/clutch/clutch.rex` if you set `XDG_DATA_HOME`.) Plugins are never cloned while Rex loads its config; see [Time limits](#time-limits) for why.

**4. Check it worked.** **Plugins: Status** (`rex do clutch_status --json`) lists each plugin and whether it is installed and loaded. **Plugins: Health Check** reports spec mistakes, git problems, and lockfile drift.

## Plugin specs

A spec file returns one spec or a list of specs. Every file in `plugins/` is imported (`plugins/*.lua` and `plugins/<group>/init.lua`), and helper modules next to them can be required as `require("plugins.<group>.helper")`. A Neovim-style `lua/plugins/` directory works too.

```lua
return {
  -- Remote GitHub plugin ("owner/repo" expands via git.url_format)
  {
    "kevinswiber/session-names.rex",
    opts = {
      dir_roots = { "~/projects" },
    },
  },

  -- Local plugin in development (resolves under dev.path, default ~/projects)
  {
    "kevinswiber/session-names.rex",
    dev = true,
    opts = {},
  },

  -- Lazy plugin loaded on first action invocation or key press
  {
    "owner/my-tool.rex",
    lazy = true,
    actions = {
      {
        name = "my_tool_open",
        title = "Open My Tool",
        category = "Custom",
        method = "open", -- calls require(main).open(ctx, args)
      },
    },
    keys = {
      { "cmd+shift+t", "my_tool_open" },
    },
  },

  -- Virtual spec for organizing settings, modes, and bindings
  {
    name = "my-keymap",
    virtual = true,
    modes = {
      resize = { exclusive = true },
    },
    keys = {
      { "resize/left", "pane.resize", args = { direction = "left" } },
      { "resize/right", "pane.resize", args = { direction = "right" } },
    },
  },
}
```

### Fields

| Field | Type | What it does |
| --- | --- | --- |
| `[1]` | string | `"owner/repo"` (GitHub), a git URL, or a local path starting with `/`, `~/`, or `./` |
| `name` | string | Directory name under the plugin root. Defaults to the repo name. Letters, digits, `.`, `_`, `-`. Two plugins can't have names that differ only in letter case |
| `url` | string | Git URL, if not given as `[1]` |
| `dir` | string | Use a local directory instead of cloning |
| `dev` | boolean | Use your local copy under `dev.path` instead of the remote |
| `virtual` | boolean | A spec with no code, for grouping `settings`, `modes`, and `keys` |
| `main` | string | Module whose `setup(opts)` is called. Inferred from the repo name when omitted |
| `opts` | table or function | Passed to `setup()`. `setup()` is only called when a spec has `opts` (even `{}`) or `config`; without either the plugin is only put on the module path |
| `config` | function or boolean | Replace the default `require(main).setup(opts)` call |
| `init` | function | Runs at startup before any plugin loads, even for lazy plugins |
| `lazy` | boolean | Load on first `require()`, action, or key instead of at startup |
| `priority` | number | Load order for plugins that load at startup (higher first, default 50) |
| `dependencies` | list | Plugins to load before this one |
| `enabled` / `cond` | boolean or function | `enabled = false` turns the plugin off (**Plugins: Clean** then deletes it); `cond = false` keeps it installed but doesn't load it |
| `optional` | boolean | Only applies if another spec also declares this plugin |
| `branch` / `tag` / `commit` | string | Track a branch, or check out a tag or commit |
| `version` | string | Semver range over the repo's tags, e.g. `"^1.0"` or `"*"` |
| `pin` | boolean | Never update |
| `submodules` | boolean | Clone submodules and set them up after every update or restore (default true). If that fails after the checkout moved (or the run stops before it gets there), the run reports the plugin as both changed and failed, the plugin isn't loaded or built until its submodules are set up, and the next update or restore finishes them and then runs its `build` |
| `build` | string, list, or function | Runs after install and update: a shell command, an argv list, or a Lua function. The plugin doesn't load until its build has succeeded for the commit it's on (see [Build steps](#build-steps)) |
| `actions` | list or function | Rex actions to register (Command Palette and `rex do`) |
| `keys` | list or function | Key bindings: `{ "cmd+shift+t", "action_name", args = {...} }` |
| `settings` / `modes` | table or function | Rex settings and key modes |
| `shell` | boolean or table | Configure the plugin's shell hooks (see [Shell hooks](#shell-hooks)) |
| `verify_signature` | boolean | Require signed commits or tags for this plugin |

When several specs name the same plugin, they merge: `opts`, `settings`, and `modes` deep-merge, `keys`, `actions`, and `dependencies` combine, and other fields take the last value.

### Letter case in names

A plugin's name is one name in any letter case, on every system: macOS and Windows keep `Example.rex` and `example.rex` in one directory, and a spec should mean the same on every machine.

- Two plugins whose names differ only in letter case are an error, and the second one is ignored until one of them gets another `name`. Nothing of the ignored plugin is removed meanwhile: **Clean** leaves its directory alone and its lockfile entry stays. (Such a pair used to work on a Linux filesystem that tells the names apart. Giving one of them a new `name` is a rename: it is cloned again under that name, and its old directory then goes at the next Clean, so move any work you keep there first.)
- `shell` and `clutch.rex` are reserved in any letter case.
- **Clean** never removes a directory whose name is a configured plugin's in other letter case while there is no directory spelled like the plugin's name. Where the filesystem ignores case (macOS and Windows, by default) that directory is the plugin's checkout.
- Changing only the case of a plugin's name keeps its checkout, on its commit, where the filesystem ignores case. The lockfile, build records, and shell hook approvals go by the name as written, though: the next operation that writes the lockfile (**Plugins: Install** will do) records the checkout's commit under the new spelling, a `build` runs again, and shell hooks ask for approval again. With `security.strict_lockfile` the plugin isn't loaded until the lockfile has that entry. Where the filesystem tells names apart, the new spelling is another directory, so this is a rename like any other: a new clone, at the commit a plugin with no lockfile entry gets rather than the locked one, and the old directory goes at the next Clean.

clutch.rex checks every spec as it loads. An unknown field is a warning with a suggestion (``unknown field `opt` (did you mean `opts`?)``), and a field of the wrong type is an error. Both appear in the Rex log and in **Plugins: Health Check**. For the same checks while you edit, put `---@type ClutchSpec` above the `return` and add clutch.rex's `lua/` directory to lua-language-server's `workspace.library`; the annotations are in `lua/clutch/types.lua`.

## Options

Pass options as the second argument to `setup`, or put the spec under `spec` in one table:

```lua
require("clutch").setup({ { import = "plugins" } }, {
  defaults = { lazy = true },
  security = { strict_lockfile = true },
})
```

| Option | Default | What it does |
| --- | --- | --- |
| `root` | `~/.local/share/rex/clutch` | Where plugins are cloned |
| `lockfile` | `~/.config/rex/clutch-lock.json` | Lockfile path |
| `install.missing` | `false` | When the config loads with plugins missing, start a background install (as **Plugins: Install**) that reloads the config when it's done. The load itself never waits for git. The same set of missing plugins is tried at most once every 10 minutes, and not while another operation runs, so a plugin that fails to install doesn't cause a reload loop. When nothing is missing but some plugins [need a build](#build-steps), it starts a background build instead, under the same limits. `REX_CLUTCH_NO_INSTALL=1` skips both for one run |
| `defaults.lazy` | `false` | Make every plugin lazy unless its spec says otherwise |
| `defaults.version` | none | Default `version` for every plugin, e.g. `"*"` for the latest release tag |
| `concurrency` | `8` | Parallel git and build processes |
| `git.url_format` | `"https://github.com/%s.git"` | How `"owner/repo"` becomes a URL |
| `git.filter` | `true` | Use partial clones (`--filter=blob:none`) |
| `git.timeout` | `120` | Seconds before a git command is stopped |
| `git.submodules` | `true` | Default for each plugin's `submodules` |
| `dev.path` | `"~/projects"` | Where `dev = true` plugins are looked up (a string, or a function of the plugin) |
| `dev.patterns` | `{}` | URL substrings that turn on `dev` automatically |
| `dev.fallback` | `false` | Use the remote when the local copy is missing |
| `security.lockfile_install` | `true` | Install the exact commits in the lockfile (Restore from Lockfile always does) |
| `security.strict_lockfile` | `false` | Refuse to load a plugin whose checkout differs from the lockfile or has local edits |
| `security.verify_signature` | `false` | Require signed commits or tags for every plugin |
| `security.allow_insecure_urls` | `false` | Allow `http://` and `git://` URLs |
| `actions.enabled` | `true` | Register the **Plugins:** commands |
| `actions.key` | `false` | Key for the **Plugins: Manage…** picker, e.g. `"cmd+shift+p"` |
| `ui.pane` | `{ bounds = { 0.15, 0.15, 0.7, 0.7 } }` | The [floating pane](#the-floating-pane) background operations and reports show in. `bounds` is `{ x, y, width, height }` as fractions of the window. `false` reports in the Command Palette instead |

`XDG_CONFIG_HOME`, `XDG_DATA_HOME`, and `XDG_STATE_HOME` move the default paths, and `REX_CONFIG` sets the config directory. On Windows the defaults are under `%AppData%` and `%LocalAppData%` (see [Windows](#windows)).

## Commands

| Command Palette | CLI (`rex do ...`) | Description |
| --- | --- | --- |
| **Plugins: Manage…** | `rex do clutch --json` | Interactive hub in the Command Palette: everything below, and **Manage a Plugin…** to install, update, restore, build, or inspect one plugin |
| **Plugins: Status** ² | `rex do clutch_status --json` | Every plugin in one table: loaded, lazy, missing, held back, or failed; what it is checked out at; load times; disabled plugins and unused directories |
| **Plugins: Sync** ¹ | `rex do clutch_sync --json` | Install missing, clean unused, update installed, then run builds that still need to run |
| **Plugins: Install** ¹ | `rex do clutch_install --json` | Clone missing plugins and run `build` hooks |
| **Plugins: Update** ¹ | `rex do clutch_update --json` | Fetch and update non-pinned plugins, then clutch.rex itself |
| **Plugins: Update clutch.rex** ¹ | `rex do clutch_self_update --json` | Update only clutch.rex (see [Updating clutch.rex](#updating-clutchrex)) |
| **Plugins: Check for Updates** ¹ | `rex do clutch_check --json` | Check remotes without modifying checkouts |
| **Plugins: Clean Unused** ¹ | `rex do clutch_clean dry_run=true --json` | Remove unmanaged directories from plugin root (`dry_run=true` ² lists them and answers at once) |
| **Plugins: Restore from Lockfile** ¹ | `rex do clutch_restore --json` | Checkout exact commits from `clutch-lock.json` |
| **Plugins: Build** ¹ | `rex do clutch_build --json` | Run `build` steps that haven't succeeded for the plugin's current commit (`force=true`: all of them) |
| **Plugins: Last Background Run** | `rex do clutch_job --json` | Output and result of the last ¹ operation, in [the floating pane](#the-floating-pane); it follows a run that is still going |
| **Plugins: Log** ² | `rex do clutch_log plugin=foo --json` | Recent commits of every plugin, or of one (`limit=N`: how many) |
| **Plugins: Health Check** ² | `rex do clutch_health --json` | Diagnose git, specs, dirty repos, lockfile drift |
| **Plugins: Verify Integrity** ² | `rex do clutch_verify --json` | Verify lockfile SHAs, allowed URLs, dirty trees, and signatures |
| **Plugins: Shell Hooks** | `rex do clutch_shell --json` | Read, approve, or revoke the shell hooks plugins ship. **Overview and Setup** and a plugin's **Review Hooks** open in [the floating pane](#the-floating-pane) (`action=review plugin=foo`: one plugin's hooks with their text) |
| **Plugins: Startup Profile** ² | `rex do clutch_profile --json` | Inspect setup and per-plugin load timings |
| **Plugins: Reload Rex Config** | `rex do clutch_reload --json` | Run `rex config reload` |

¹ Runs in the background (see [Time limits](#time-limits)). The action returns `{ "started": true, "log": "..." }` right away. When the operation changes plugins it reloads your Rex config; pass `reload=false` to skip that. Its output goes to the run's log, `~/.local/state/rex/clutch/jobs/runs/<id>/output.log`, which [the floating pane](#the-floating-pane) follows from the Command Palette or a key. If the run exits before it reports in (for example because the Rex server went away while it was connecting), it shows as failed with its exit code; a run that hasn't reported in after a minute and hasn't exited shows as never having reported in. While an operation that changes plugins runs (install, update, clean, restore, sync, build), these actions start nothing and report that it's busy (see [The floating pane](#the-floating-pane)).

² A report: it changes nothing. From the Command Palette or a key it opens in [the floating pane](#the-floating-pane); run any other way, the action returns the report as data.

After a reload, a Rex app fetches its keys again only when a Lua file that the config loaded has changed, and Rex counts only the files `require` reads. clutch.rex makes your spec files and your plugins' files count as well, along with what it registers for each plugin (a plugin's declared keys start to work when it is installed). If you split your own config into files, load them with `require`, not `dofile`: Rex doesn't notice a change to a file loaded with `dofile`, and the app keeps its old keys until you reload the config from the app.

### The floating pane

On Windows, [pane commands](docs/windows.md#floating-panes) use Enter. The same controls apply if `stty` fails on macOS or Linux. Otherwise, use the single-key controls below.

Started from the Command Palette or a key, a ¹ operation opens a floating pane over the active window. While the run works, one status line shows the step it is on (cloning, fetching, checking out, building) and how long it has run. When it ends, the pane shows the result, with failures in full and text you can select and copy, and then `✓ Done` or `✗ Failed` with the path of the log. Press any key to close it then; while the run works, `q` or Ctrl-C closes it.

Operations that change plugins run one at a time (see "One operation at a time" under [Security](#security)). When you start a ¹ operation while one of those is going, yours doesn't start. If the one in the way is a background run, the pane opens on it and says in its first line that yours didn't start, so you see what is running and when it is done; start yours again then. If it is something else (an operation another program called through the Lua API, or a run recorded in another state directory), the Command Palette says that another operation is running and names the lock file. **Check for Updates** only fetches, so one started with `rex do bin/clutch.lua cmd=check` can run beside an operation; it is never shown as the one in the way.

The pane only follows the run. Closing it, or switching away, never stops the operation: it keeps going in the background, Rex shows its state as it does for any program that reports one (a spinner on a tab you aren't looking at, a mark in the session picker once it is done), and **Plugins: Last Background Run** opens the pane again, for a run that is still going or one that has finished. `ui.pane = false` turns the pane off, and so does a Rex that can't open one; the Command Palette then says that the run started, and Last Background Run lists its summary there. The same goes for a session on another Rex server (a remote host): a pane would open on that machine, where the run isn't, so the Command Palette answers instead.

A ² report opens in the same pane: every line in full and wrapped to the pane, problems first, then a line that says what it comes to (`✓ No problems`, `✗ 1 plugin has issues`). A report that fits closes on any key. A longer one scrolls: the arrow keys or `j`/`k` move a line, Space and `b` (or Page Down and Page Up) a page, `g` and `G` to either end, and `q` or Esc closes it. Without the pane, a report is a list in the Command Palette, as before.

On Windows, **Plugins: Log** normally runs Git inside the [floating pane](docs/windows.md#floating-panes) so each checkout can use the same console without opening a separate window.

Windows background operations such as **Plugins: Sync** can briefly open a console when reserving a run. The optional [windowless.rex](https://github.com/kevinswiber/windowless.rex) launcher hides the second console that can stay open until the operation finishes. See [detached job launchers](docs/writing-plugins.md#detached-job-launchers) for the plugin API.

**Plugins: Status** is one row per plugin: its state, its name, and what it is checked out at, with `pinned`, `dirty`, and its load time where they apply. Plugins that failed to load, are missing, or are held back come first, each with what is wrong under it and, for an unfinished checkout, how to finish it. A plugin stays held back until the config reloads, also once its build has run or its checkout is whole again; Status then says that a reload is all it needs. **Plugins: Manage… > Manage a Plugin…** is where you choose one plugin and what to do with it; a plugin that needs attention says so at the end of its row (`not installed`, `needs build`, `incomplete`, `held back`, `error`). A plugin's **Details** opens that plugin's status in the pane: why it loaded and how long that took, its commit and the locked one, where it comes from and where it is, what it requires, its last build, and a load error in full with Lua's traceback.

**Plugins: Shell Hooks** is where you choose what to do about the [shell hooks](#shell-hooks) plugins ship, and what there is to read opens in the pane. **Overview and Setup** lists every hook with its state (those that wait for your approval first), says what each state means for your shells, and ends with the line each shell's startup file needs, to select and copy. Choose a plugin and then **Review Hooks** to read what its hooks run before you approve them: each hook with its state, its file, its SHA-256, and its text with line numbers. Characters that don't show are written out, so that nothing in a hook goes unseen: an escape sequence as `\x1b[2K`, a carriage return as `\x0d`, a right-to-left override as `\u{202e}`, a zero-width space as `\u{200b}`; the view says how many there were. A hook longer than 400 lines is cut there, with how many lines are left to read in the file.

Both views run in any terminal too, as plain text. `cmd=watch` returns when the run ends (exit status 1 when it failed). `cmd=report` asks the running Rex server for the report, so it shows what Rex has loaded, and exits with status 1 when the report found something wrong:

```sh
rex do ~/.local/share/rex/clutch/clutch.rex/bin/clutch.lua cmd=watch          # the latest run
rex do ~/.local/share/rex/clutch/clutch.rex/bin/clutch.lua cmd=watch job=ID   # one run, by the id in its log's path
rex do ~/.local/share/rex/clutch/clutch.rex/bin/clutch.lua cmd=report report=health   # or status, verify, profile, log, clean, shell
rex do ~/.local/share/rex/clutch/clutch.rex/bin/clutch.lua cmd=report report=status plugin=NAME   # one plugin in detail
rex do ~/.local/share/rex/clutch/clutch.rex/bin/clutch.lua cmd=report report=shell plugin=NAME    # one plugin's shell hooks, to read
```

A **Plugins:** action manages the Rex server that loaded your config, whichever session is focused. In Rex for Mac and Rex for Windows that is the app's own server, also while you work in a session on another host. When the session is on another server, the background run finds its server through `$REX_SERVER`, else the CLI's default; a server you started yourself on a custom `--listen`, without `REX_SERVER` set in its environment, isn't found then (the same holds for runs started while the config loads).

### From a terminal

`bin/clutch.lua` runs the same operations in your terminal. It prints each slow step as it starts, on a line beginning with `> ` (not with `json=true`), then the results:

```sh
rex do ~/.local/share/rex/clutch/clutch.rex/bin/clutch.lua cmd=sync
rex do ~/.local/share/rex/clutch/clutch.rex/bin/clutch.lua cmd=update plugin=session-names.rex
rex do ~/.local/share/rex/clutch/clutch.rex/bin/clutch.lua cmd=check json=true
rex do ~/.local/share/rex/clutch/clutch.rex/bin/clutch.lua cmd=self-update
```

| Argument | What it does |
| --- | --- |
| `cmd=` | `sync`, `install`, `update`, `self-update`, `clean`, `restore`, `build`, `check`, `status`, `verify`, or `health`; `watch` follows a background run and `report` shows one of the server's reports (see [The floating pane](#the-floating-pane)) |
| `plugin=NAME` | Only these plugins (comma-separated). `build` builds the plugins you name even if they don't need it |
| `force=true` | `update`, `restore`, `sync`: discard uncommitted changes to tracked files in plugin checkouts, even when the checkout is already at its target commit. Untracked and ignored files, and files you staged as new (also with `git add -N`), are never removed or overwritten: git checks each one (respecting `core.ignorecase`), and when one is in the way of the current or new commit, that plugin's update or restore fails and nothing in it changes, tracked edits included. Files staged as new end up untracked. A checkout in the middle of a merge, rebase, or `stash pop` with unresolved conflicts fails with nothing changed: finish or abort it first. The discarded changes are kept as a commit in `refs/clutch/discarded` in the plugin's repo, as `git stash` keeps them: `git show refs/clutch/discarded` shows the working-tree version of the latest, `git show refs/clutch/discarded^2` what was staged, and `git reflog refs/clutch/discarded` lists earlier ones. While another git command holds the repo's `.git/index.lock` (or one left it behind), or the index can't be read in full, the plugin fails with nothing changed. If a forced update or restore stops after it started changing files, it is reported as updated or restored with "files partly changed" (so the config reloads) as well as failed, and the plugin is held back: an update or restore without `force=true` fails and leaves it alone, and a later run with `force=true` finishes the job, also when upstream has moved on since. When an operation raises partway (it lost the operation lock, or saving its results failed), the error lists every plugin it had already installed, updated, restored, removed, or built, or whose files may have changed (also across Sync's steps), and a background run still records those changes and reloads. The later run takes back only files the stopped run could have created (where nothing untracked was before) and only when their bytes are exactly the file as committed upstream, which git already has; a file the checkout converted on the way out (line endings, `ident`, a smudge filter, `working-tree-encoding`) never is, nor is one you edited or one the run had only half written. Then that run fails with nothing changed and names the file: move it out of the plugin and run it again. While the record of an unfinished run (`.git/clutch-discard-record`) or the submodule mark is there, even when it can't be read, or while the plugin's `.git` can't be searched or its `.git/HEAD` read, the plugin stays held back. A checkout whose `.git` is a `gitdir:` file updates normally but can't be forced. An update puts a branch at the commit it resolved and checked, even if a fetch moves the remote branch meanwhile, and sets up the branch's tracking (also on a later update, if a stopped run left it unset; an update with nothing to do sets it only when the branch tracks nothing, so tracking you chose stays). Doesn't apply to clutch.rex itself. `build`: rebuild every plugin, not only those that need it |
| `dry_run=true` | `clean`: list what would be removed |
| `json=true` | Print the result as JSON |
| `reload=false` | Don't reload the Rex config after a change |
| `config=PATH` | The Rex config file to read plugin specs from. Default: `$REX_CONFIG`, else `init.lua` in Rex's config directory: `~/.config/rex` (or `$XDG_CONFIG_HOME/rex`), on Windows `%AppData%\rex` |

The script reads your plugin specs by running your Rex config file: when the config calls `require("clutch").setup()`, clutch.rex reads the spec and options from that call and stops the config there, before any plugin loads. Specs and options therefore match what Rex loads, including `root`, `lockfile`, and spec functions. The script exits with status 1 when an operation fails (2 for a usage error), and runs `rex config reload` against the server it is connected to when anything a config load reads may have changed: it compares what a load reads about each plugin (whether its directory is there, its checkout's commit, whether it would be held back for an unfinished update, missing submodules, or a build, and with `strict_lockfile` its lockfile pin) before and after the operation, and it counts any step that may have written a plugin's files (a checkout, a forced discard, submodule setup, a build, a removal, moving a new checkout into place) as a change once it has started, even if it then failed. That holds whether the operation succeeded, failed, or raised partway; an operation with nothing to do doesn't reload. The status lists such changes as "touched", "changed", "held back", or "pinned" when no other line shows them, and the API returns them in the summary's `changes` (or, when an operation raises, in the error: `Git.partially_changed(err)`). A reload whose diagnostics include an error (the config failed to load, and Rex kept the previous one) counts as a failure: the script prints the diagnostic, exits with status 1, and **Plugins: Last Background Run** shows it.

## Time limits

Rex limits how long Lua may run:

- **Config load** (server start, `rex config reload`, `rex config check`): 5 seconds in total. A load that runs longer fails with "context deadline exceeded"; on reload, Rex keeps the previous config.
- **Actions** (Command Palette, `rex do <action>`): 30 seconds, whatever `rex --timeout` says. At the deadline Rex stops the commands the action started, and the rest of its Lua never runs.
- **Scripts** (`rex do <file>.lua`): no limit.

Cloning and updating plugins over the network, and running their `build` steps, can take longer than either limit. So clutch.rex never waits on git while the config loads, and the **Plugins:** actions that fetch, clone, or build start `bin/clutch.lua` as a detached background process (`rex.exec.start` with `detach = true`) and return at once. The script holds the same lock as any other operation, writes its output to a log, and reloads the config when it is done. [The floating pane](#the-floating-pane) is a second, separate process that reads that log, so the operation never depends on it. Read-only actions (Status, Health Check, Verify Integrity, Log, Startup Profile) answer directly.

## Keeping plugins up to date

- **Plugins: Check for Updates** shows what would change without touching anything. It fetches each plugin's spec URL into a ref namespace of its own (`refs/clutch/check/<run>/*`) and removes it afterwards (a check that is killed leaves its namespace behind; other checks never remove it, since they can't tell it from one that is still running), so it never changes `origin`, its remote-tracking branches, tags, `FETCH_HEAD` (with git 2.29 or later), or the checkout, even when the spec now points at a fork, and two checks running at once don't see each other's results. A `branch` that doesn't exist on the remote is reported as an error.
- **Plugins: Update** fetches and checks out new commits for plugins that aren't pinned, then rewrites the lockfile. When a spec's URL changed, update points `origin` at the new URL first. If a plugin's `build` fails after its checkout moved, the run reports both the update and the failure, exits with status 1, and still reloads the config, so the plugin is held back until it builds.
- Commit `clutch-lock.json` with your Rex config. On another machine, **Plugins: Restore from Lockfile** installs missing plugins and checks out exactly those commits, checking signatures first where `verify_signature` is on. It installs a missing plugin at its locked commit even with `security.lockfile_install = false` or when the lockfile's URL differs from the spec's, and fails that plugin rather than install another commit when the clone doesn't have the locked one. A lockfile entry is kept while its plugin is configured but clutch.rex can't read a commit from its checkout (say, its clone failed or left an empty directory), so a retry still gets the locked commit. An entry that isn't an object with a full 40-character `commit` (say, a branch with no commit, or a short SHA) fails its plugin in install and restore, clutch.rex's own restore included, before anything is cloned or checked out, as does a `branch` or `url` that is `null` or not a string, and an entry that is `null`. Such an entry is written back exactly as it is whenever the lockfile is rewritten, also while its plugin (or clutch.rex) is installed, so it keeps failing until you fix or remove it by hand, or update that plugin by name (`rex do bin/clutch.lua cmd=update plugin=NAME`, **Update NAME** in the plugin's picker, `clutch.update({ plugins = { "NAME" } })`, or a sync that names it, `cmd=sync plugin=NAME`; for clutch.rex's own entry, **Plugins: Update clutch.rex** or `cmd=self-update`), which records the commit it lands on. **Plugins: Update** and **Plugins: Sync** of everything don't touch such a plugin: they leave its checkout and its entry as they are, don't run its build, and report it as failed, so a broken or tampered pin never disappears behind a routine update. That includes a plugin with `pin = true` (and a pinned clutch.rex), which is reported even by an update that names it: a pinned plugin is never updated, so fix or remove its entry by hand, or unpin it and update it by name. Clean, Install, Build, and Restore leave the entry alone too.
- A symlink in the plugin root named after a configured plugin is treated like a `dir` plugin: clutch.rex loads it but never updates, restores, checks, cleans, locks, or tracks builds for the checkout it points to. A symlink whose target is missing shows as a broken symlink, not installed; clutch.rex leaves it in place and doesn't install over it, so remove or fix it yourself.
- clutch.rex updates itself along with your plugins. See below.

### Updating clutch.rex

clutch.rex manages its own checkout the way lazy.nvim does. It appears in **Plugins: Status** as `clutch.rex`, and Update, Check for Updates, Restore from Lockfile, Verify Integrity, and the lockfile include it. It is never installed, cleaned, or disabled: it is already running. **Plugins: Update clutch.rex** (`cmd=self-update`) updates only clutch.rex.

clutch.rex changes its own checkout only when all of these hold:

- it is a git checkout,
- it is directly in the plugin root, where the bootstrap clones it (`~/.local/share/rex/clutch/clutch.rex`),
- it has no uncommitted changes and no untracked files (an update replaces the whole directory). `force=true` doesn't override this.

Otherwise it is left alone and the results say why, for example "not in the plugin root" for a checkout you picked with `REX_CLUTCH_PATH`. Update that one with git yourself.

It updates after every plugin. The new version is prepared in a hidden `.staging-*` directory in the plugin root: a local copy of your checkout that keeps its git settings (remotes, branch tracking), fetched, checked out, and signature-checked when you require signatures. If any step fails, the staging directory is removed and your checkout isn't touched. Otherwise the old checkout is renamed to `.old-clutch.rex-*`, the new one is renamed into place, and the old one is removed. If the run stops between those two renames, the next operation renames the old checkout back. Local branches and stashes in the old checkout are not carried over.

The run then reloads your config so the new version loads. If the new version fails to load, Rex keeps running the previous config. **Plugins: Restore from Lockfile** puts clutch.rex back at the commit in your lockfile; if that can't run, `git -C ~/.local/share/rex/clutch/clutch.rex checkout <commit>` does the same.

To pin clutch.rex, add a spec for it in your plugin specs:

```lua
return {
  -- Stay at the commit you have now.
  { "kevinswiber/clutch.rex", pin = true },
}
```

A spec for clutch.rex may set `branch`, `tag`, `commit`, `version`, `pin`, `verify_signature`, and `url` (to update from a fork). Other fields don't apply to it and are ignored with a warning. Without a spec, clutch.rex follows the default branch of `https://github.com/kevinswiber/clutch.rex.git`; `defaults.version` doesn't apply to it. `security.verify_signature` does.

## Build steps

A plugin's `build` runs after it is installed, after an update moves it to a new commit, and after a restore checks out a different commit. clutch.rex remembers the result in `~/.local/state/rex/clutch/builds.json`: the commit that was built, the `build` spec, whether it succeeded, when, and the error if it failed. That file belongs to this machine and stays out of `clutch-lock.json`, which you share between machines.

A plugin **needs a build** when it declares `build` and

- its last build failed,
- it is now on a different commit than the one last built (for example after a `git pull` you ran yourself), or
- you changed its `build` since the last build. A `build` function counts as unchanged as long as it stays a function.

A plugin that needs a build is **not loaded**: none of its modules, `init`, `setup()`, actions, keys, settings, or modes. The Rex log gets one warning per plugin when the config loads, and **Plugins: Status**, **Plugins: Health Check**, **Plugins: Verify Integrity**, and **Plugins: Check for Updates** show the reason and the last error. clutch.rex never runs builds while the config loads. To build, run **Plugins: Sync** or **Plugins: Build**, or from a terminal:

```sh
rex do ~/.local/share/rex/clutch/clutch.rex/bin/clutch.lua cmd=build
```

`cmd=build` (and **Plugins: Build**) only builds plugins that need it; add `force=true` to rebuild all of them, or `plugin=NAME` to build one. **Plugins: Sync** builds whatever still needs it after installing and updating. With `install.missing = true`, the config load starts that build in the background for you.

A plugin whose submodules aren't set up for its checkout (an update or restore moved it and then failed to set them up, or stopped before it got that far), or whose update or restore stopped partway through changing its files, is held back the same way, with or without a `build`, and its build doesn't run: not from **Plugins: Build**, nor in **Plugins: Sync**'s final build step. **Plugins: Update** or **Plugins: Restore** sets the submodules up and then builds the plugin; an unfinished forced one needs `force=true` again. An ordinary one that git stopped after writing the files (for example, another git process left `.git/refs/heads/main.lock` behind) is reported as changed and failed; once the cause is gone, a plain update or restore finishes it when the files still match its target, and otherwise it needs `force=true`. If a retry goes to an older or different target, a startup file left by the interrupted checkout can become untracked or ignored. Update or Restore names the file and keeps the plugin held back. Move the file outside the checkout, then retry. This is checked again whenever a plugin is about to read a module or `plugin/*.lua` file for the first time, so a plugin that was already loaded when an update or restore started on its checkout reads nothing new from it; modules it already loaded keep working.

If `builds.json` exists but cannot be read or decoded, plugins that require a recorded build stay held back. Restore read access or a valid backup, then retry. Removing this file resets the build history for **all** installed plugins. If you need to start over, move the damaged file aside and run `cmd=build force=true` before reloading so every configured build runs. Otherwise clutch adopts existing installations as already built.

Exceptions:

- Plugins from a local directory (`dir`, `dev`) and symlinks in the plugin root are never held back. clutch.rex doesn't manage their checkouts, so their builds are up to you.
- clutch.rex itself has no `build` and is never held back.
- A plugin with no build record at all, such as one installed before clutch.rex tracked builds, counts as built at the commit it is on. The next operation (sync, install, update, restore, clean, or build) records that commit, and from then on the rules above apply. An install records a new plugin as not yet built before moving its checkout into place, and every build marks the plugin as not yet built while it runs, so an install or build interrupted halfway leaves the plugin held back rather than counted as built. If that record can't be saved, the install or build fails instead. If the build's result can't be saved afterwards, the build is reported as failed too: the plugin stays held back until a build is recorded.

## Shell hooks

Plugins that ship shell integration (`shell/zsh/*.zsh`, `shell/bash/*.bash`, `shell/fish/conf.d/*.fish`, `shell/powershell/*.ps1`) are **never enabled silently**. Add one loader line once to your shell's startup file. **Plugins: Shell Hooks > Overview and Setup** shows the line for your configuration, to copy; with the default `root` and no `XDG_DATA_HOME` it is:

- **zsh** (`~/.zshrc`): `source "$HOME/.local/share/rex/clutch/shell/init.zsh"`
- **bash** (`~/.bashrc`): `source "$HOME/.local/share/rex/clutch/shell/init.bash"`
- **fish** (`~/.config/fish/config.fish`): `source "$HOME/.local/share/rex/clutch/shell/init.fish"`

For **PowerShell 7** or **Windows PowerShell 5.1**, copy the PowerShell line from **Overview and Setup** into `$PROFILE` for each host you use. It dot-sources `init.ps1` so hook functions stay available in new sessions. clutch.rex never edits your profile. See [PowerShell setup](docs/windows.md#powershell-hooks).

The loaders are in `shell/` under the plugin root, so with `root` set, or with `XDG_DATA_HOME`, the line names that directory instead.

Read a plugin's hooks before you approve them: in **Plugins: Shell Hooks**, choose the plugin and then **Review Hooks** (see [The floating pane](#the-floating-pane)). Review Hooks records what it showed you (in `shell-reviewed/` in the state directory), and from then on an approval covers the hooks of that record, as it has them, and nothing else. It fails, and tells you to read them again, if a hook changed since (an update ran meanwhile, say), if the plugin has a hook that wasn't there when you read them (also when it had none then), or if a hook couldn't be read or its SHA-256 computed. The SHA-256 shown beside a hook is of exactly the text shown. Hooks of a plugin you never opened in Review Hooks are approved as they are.

The one case this doesn't cover: the record couldn't be written (a full disk, say). The view then says so in red, and approving that plugin's hooks fails, but only until the Rex config reloads. After a reload an approval is held to the last review that was recorded; if none ever was, the plugin counts as never reviewed and its hooks are approved as they are. So when the view says it couldn't record what you read, open **Review Hooks** again, and approve once it shows no such error.

Approve hooks in **Plugins: Shell Hooks** after an install or update brings them in (**Plugins: Last Background Run** and the script's output list hooks that wait for approval; SHA-256 pinned in `~/.local/state/rex/clutch/shell-trust.json`, automatically paused if an update modifies the hook), or disable hooks in your plugin spec with `shell = false` or, for one shell, `shell = { powershell = false }`.

**Approve All Hooks** pins the current hooks for every shell, including PowerShell. To approve just the PowerShell hooks after reviewing them, run `rex do clutch_shell action=approve plugin=NAME shell=powershell`.

Set `shell = true` to trust all of a plugin's current and future hooks, or `shell = { powershell = true }` to trust just its PowerShell hooks. These settings take precedence over saved approvals. PowerShell refreshes its checked copy whenever loaders sync. Enabled zsh, bash and fish hooks run directly from the checkout. Remove the setting to return to pinning or use `false` to turn hooks off.

PowerShell scripts must be ASCII or valid UTF-8 with a byte order mark (BOM). Windows PowerShell 5.1 can interpret unmarked non-ASCII text as different commands. **Review Hooks** reports an encoding problem and approval refuses the script on every system. A leading UTF-8 BOM and CRLF line endings appear as format notes. A lone carriage return still appears as `\x0d` with a warning.

An approved hook isn't sourced from the plugin's checkout. When clutch.rex writes the loaders, it copies each approved hook to `~/.local/share/rex/clutch/shell/hooks/<sha256>.<extension>`, checks the copy's SHA-256 against your approval, and sources the copy, so the loader runs exactly the bytes you approved even if the hook file is edited afterwards. A hook that changed since approval is left out until you approve it again. If a hook or its copy can't be hashed or written, the loaders are left as they were and the operation fails with the error; an approved hook is never dropped because it couldn't be read.

Approving, revoking, and regenerating the loaders hold the same lock as install and update (see "One operation at a time" under [Security](#security)), so they never interleave with an operation that is writing the loaders. While an operation runs, they fail with "another clutch.rex operation is running"; try again when it finishes. If a hook's snapshot or a loader can't be written, the approval or revocation is reported as failed and the previous loaders and snapshots stay in place.

## Security

- **`clutch.lua` sandboxing:** Plugin self-metadata runs in an empty Lua sandbox (no globals, no bytecode) with an explicit allowlist (`name`, `main`, `dependencies`, `opts`, `shell`). Plugins cannot inject `build`, `init`, `config`, `settings`, `keys`, or `actions`. The same rules apply to every dependency it declares, at any depth: those specs are filtered by the same allowlist, never override your own spec for the same plugin, and can't configure clutch.rex itself.
- **Plugin names:** A plugin's `name` (explicit, derived from its URL, or set by its own `clutch.lua`) must be a single directory name of letters, digits, `.`, `_`, and `-`. Names starting with `.`, ending in `.cloning`, or reserved by clutch.rex (`shell`, `clutch.rex`) are rejected, so no spec can place a plugin outside the plugin root. Letter case doesn't make a name another name (see [Letter case in names](#letter-case-in-names)): the reserved names are reserved in any case, two plugins whose names differ only in case are an error, and **Clean** never removes a directory that may be a configured plugin's under another spelling. A spec whose repo is named `clutch.rex` configures clutch.rex itself (see [Updating clutch.rex](#updating-clutchrex)); a plugin's `clutch.lua` can't.
- **Shell hooks:** Approvals pin SHA-256 snapshots. A spec opt-in trusts future changes too (see [Shell hooks](#shell-hooks)). Hook paths with control characters are refused, and the labels in loader comments are percent-encoded.
- **Git hardening:** All git commands run with `-c core.hooksPath=/dev/null -c core.fsmonitor=false -c protocol.ext.allow=never` (on Windows the hooks path is `NUL`: Git for Windows reads `/dev/null` as the directory `\dev\null` of the current drive and runs hooks it finds there); `http://` and `git://` URLs are rejected by default (`security.allow_insecure_urls = false`).
- **Line endings:** All git commands also run with `-c core.autocrlf=false`, so plugin files are checked out byte for byte as committed, whatever your git configuration says, and a shell hook has the same SHA-256 on every machine. A plugin's own `.gitattributes` still applies. A checkout whose files git wrote with CRLF under `core.autocrlf=true` counts as having uncommitted changes; an update with `force=true` rewrites it.
- **Staged installs:** A plugin is cloned, checked out at its locked or configured revision, and signature-checked in a hidden `.staging-*` directory under the plugin root, then moved into place. The move never replaces or deletes anything already at the plugin's directory (a directory, even an empty one, a file, or a symlink): that install fails with `<dir> already exists; not replacing it` instead. A clone that fails any step leaves nothing behind, so an unverified or wrong-revision checkout is never loaded. On macOS and Linux the move claims the plugin's directory with a `mkdir` that only one caller can win; on Ubuntu 25.10 and later, whose own `mkdir` doesn't guarantee that, clutch.rex uses GNU's (`gnumkdir`) or perl's, both of which Ubuntu installs. On Windows the move is a rename that the system refuses when the name is taken. Leftover staging directories from an interrupted install or update are removed by the next install or update. clutch.rex's own updates are staged the same way (see [Updating clutch.rex](#updating-clutchrex)).
- **One operation at a time:** Install, update, clean, restore, sync, and build hold an OS file lock on `<root>/.oplock`, taken by a small helper process that lives exactly as long as the operation: `flock(1)` where it is installed (most Linux systems, including BusyBox), else `lockf` (macOS, BSD), else `perl`. A second caller gets a "another clutch.rex operation is running" error instead of racing the first. The lock is never judged stale or taken over: it is freed the moment the operation ends or its process dies, so there is nothing to delete by hand. If an operation loses the lock anyway (its helper was killed from outside), it stops with "clutch.rex lost the operation lock" before its next change. Operations that change the plugin root need one of those three tools; every macOS and nearly every Linux system has at least one.
- **Lockfile integrity:** `clutch_install` honors exact 40-char SHAs in `clutch-lock.json` by default (`security.lockfile_install = true`). Each entry also records the plugin's URL; a locked commit is ignored if the spec now points at a different URL (except by Restore from Lockfile), and `clutch_verify` reports the mismatch. Set `security.strict_lockfile = true` to refuse loading remote plugins whose `HEAD` or working tree diverges from `clutch-lock.json` (at startup, through `clutch.load`, and when a `require()` would lazy-load the plugin): a modified tracked file, or an untracked or ignored `.lua` file anywhere in the checkout, refuses it. Every module or `plugin/*.lua` file a plugin reads for the first time is checked too: HEAD must still be the verified commit, and once the config load is over (in actions, keys, and event handlers, including a `require()` that lazy-loads a plugin and the modules that plugin reads while it loads) the file must also be a regular file in the locked commit with exactly the bytes it has there (a staged edit, a tracked symlink, or line endings converted on checkout don't pass), and clutch.rex runs the bytes it checked, at the cost of one git process per file plus one per plugin. A working tree git can't read counts as modified. Set `verify_signature = true` (global or per-plugin) to require valid GPG/SSH git signatures.

## Where files live

| Path | Contents |
| --- | --- |
| `~/.local/share/rex/clutch/clutch.rex/` | clutch.rex itself (set `REX_CLUTCH_PATH` to use another checkout) |
| `~/.local/share/rex/clutch/<name>/` | Installed plugins |
| `~/.local/share/rex/clutch/shell/` | Generated shell hook loaders, and snapshots of approved hooks under `hooks/` |
| `~/.config/rex/clutch-lock.json` | Lockfile |
| `~/.local/state/rex/clutch/` | Shell hook approvals and other state |
| `~/.local/state/rex/clutch/shell-reviewed/` | One file per plugin: the SHA-256 of each of its shell hooks as **Review Hooks** last showed it, which an approval is held to |
| `~/.local/state/rex/clutch/builds.json` | Which commit each plugin's `build` last ran for, and whether it worked |
| `~/.local/state/rex/clutch/config-load/` | A small file named after a SHA-256 of what the last load of the config did for each plugin (the actions and keys registered, the plugins loaded). clutch.rex has Rex read it, so that Rex apps fetch their keys again when that changes. It holds nothing but the SHA-256, and is safe to delete |
| `~/.local/state/rex/clutch/jobs/` | One directory per run under `runs/` (the newest 20 finished runs, plus any run whose process is still going) with its status, log, and process id, `last.json` naming the latest run, and, while a background run holds the operation lock, a file under `locks/` naming it |

## Windows

See [Rex on Windows](docs/windows.md) for installation, paths, build commands, pane controls, and detection of interrupted background runs.

## Writing a plugin

A plugin is a git repo with a Lua module that exposes `setup(opts)`. The recommended layout keeps library code under `lua/`:

```text
my-plugin.rex/
├── clutch.lua              -- optional metadata: dependencies, default opts
├── lua/
│   └── my_plugin/
│       └── init.lua        -- exposes M.setup(opts)
├── plugin/                 -- optional *.lua run when the plugin loads
└── shell/                  -- optional zsh, bash, fish and PowerShell hooks
```

A single `my_plugin.lua` at the repo root also works. A repo that also ships Neovim code under `lua/` can put its Rex modules in `rex/lua/` instead; when `rex/lua/` exists, clutch.rex loads modules only from there. clutch.rex strips `.rex` and `rex-` from the repo name to guess `main`.

The [plugin authoring guide](docs/writing-plugins.md) covers loading, actions, keys, shell hooks, and testing. Runnable examples are in [examples/](examples/):

- [minimal-plugin](examples/minimal-plugin): one file at the repo root
- [structured-plugin](examples/structured-plugin): `lua/<module>/` with `clutch.lua` metadata
- [config-specs](examples/config-specs): example `~/.config/rex/plugins/` specs

## Developing clutch.rex

[AGENTS.md](AGENTS.md) has the rules for changing clutch.rex, and [docs/decisions.md](docs/decisions.md) records the design decisions behind it and the limitations they accept.

To run Rex against a local checkout, use this in `init.lua` instead of the bootstrap:

```lua
local clutchpath = os.getenv("REX_CLUTCH_PATH") or (assert(os.getenv("HOME")) .. "/projects/clutch.rex")
package.path = clutchpath .. "/lua/?.lua;" .. clutchpath .. "/lua/?/init.lua;" .. package.path
require("clutch").setup({ { import = "plugins" } })
```

See [AGENTS.md](AGENTS.md) for the code layout and conventions.

### Running tests

On Windows, run `python tests/run-windows.py` with Python 3.9 or newer, Git for Windows
and `rex.exe` on PATH. Use `--list` to see the Windows CI selection, or name files to run them
individually, for example `python tests/run-windows.py tests/win_fs_spec.lua`.
The runner starts a private Rex server on a unique named pipe. It prints the scratch directory
on failure so you can inspect the log and fixtures. Tests use the tools bundled with Git
for Windows. `win_bootstrap_spec.lua` exercises the Windows guide against a local Git repository
and the private server. The Windows suite leaves out the Unix bootstrap and action timeout tests
and the Unix-specific mkdir and lock handshake tests.

On macOS and Linux:

```sh
# Inside Rex's GopherLua 5.1 runtime: config-load tests with `rex config check`, the rest with
# `rex do` against a scratch Rex server that the runner starts and stops (see AGENTS.md)
tests/run.sh rex

# Standalone LuaJIT / Lua
tests/run.sh luajit && tests/run.sh lua5.4

# Files run several at a time; -j 1 (or CLUTCH_TEST_JOBS=1) runs them one at a time, in order
tests/run.sh -j 1 luajit

# One file
tests/run.sh rex tests/update_spec.lua

# The bootstrap test as CI runs it: both modes, failing if `rex` is missing
CLUTCH_BOOTSTRAP_REQUIRE_REX=1 luajit tests/bootstrap_spec.lua
```

`tests/bootstrap_spec.lua` runs the Quick start bootstrap from this README against a local copy of your working tree, under a temporary `HOME`, both with `rex config check` and with plain Lua. It runs only under a standalone interpreter (as CI runs it), so only the config loads it starts count against Rex's 5-second limit, and `tests/run.sh` leaves it out. The top of that file lists its options. `tests/script_spec.lua` tests `bin/clutch.lua`; under plain Lua it also starts a scratch Rex server (temporary socket and directories) and runs the script with `rex do` against it; `tests/script_reload_spec.lua` does the same with a config that breaks on reload. `tests/self_update_spec.lua` and the other `tests/self_update_*_spec.lua` files cover clutch.rex updating itself, using a fake clutch.rex checkout in a temporary plugin root. `tests/trust_spec.lua` covers what plugin metadata may change, the shell hook loaders (running them in whichever of zsh, bash, and fish are installed), and the operation lock; `tests/strict_load*_spec.lua` and the `tests/strict_read*_spec.lua` files cover `strict_lockfile` when a plugin loads and when it reads modules afterwards.

### Formatting, linting, and types

Lua is formatted with [StyLua](https://github.com/JohnnyMorganz/StyLua), linted with [Luacheck](https://github.com/lunarmodules/luacheck), and type-checked with [lua-language-server](https://github.com/LuaLS/lua-language-server). CI runs all three checks.

```sh
stylua .     # format; `stylua --check .` only reports
luacheck .
lua-language-server --check . --checklevel=Warning
python3 tests/ci/test-rex-types.py  # check which example calls LuaLS accepts and rejects
```

The type check reads Rex's Lua API from the stubs in `meta/`, which are never loaded at runtime. `meta/rex_api.lua` is written by hand from the [Lua reference](https://www.superlogical.com/rex/docs/reference/lua). `meta/rex_methods.lua` holds the arguments and result of each `rex.session.<method>` and `rex.client.<method>`, generated from the API description of the `rex` on your `PATH`. After a Rex update, regenerate it:

```sh
tools/update-rex-meta.sh
```

The script starts a scratch Rex server, reads `rex api list --json` from it, and stops it; it never talks to your own server.

## Example plugins

- [kevinswiber/session-names.rex](https://github.com/kevinswiber/session-names.rex): named sessions, automatic directory naming on first `cd`, and a session picker at launch.
- [kevinswiber/workspaces.rex](https://github.com/kevinswiber/workspaces.rex): open sessions from workspace files (tabs, splits, startup commands), with per-session shell history.

## License

Apache License 2.0. See [LICENSE](LICENSE). Inspired by [folke/lazy.nvim](https://github.com/folke/lazy.nvim).
