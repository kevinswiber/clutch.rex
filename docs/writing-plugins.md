# Writing a Rex plugin for clutch.rex

## Try a local plugin

After [installing clutch.rex](../README.md#installation), copy
[`hello.lua`](../examples/minimal-plugin/hello.lua) into a new directory named
`hello.rex`. Save this spec as `plugins/hello.lua` in your Rex config directory.
Change `dir` to point to the directory you just created.

```lua
return {
  dir = "~/projects/hello.rex",
  opts = { greeting = "Hello" },
}
```

Run `rex config reload` and choose **Examples: Say Hello** in the Command Palette.
You should see **Hello, world!** To pass a name from the terminal, run
`rex do hello name=Rex --json` and look for `"message": "Hello, Rex!"`.
Edit the greeting and reload to try a change. With `dir`, clutch.rex reads
your files directly, so you can skip the install step.

## Directory layout

For a plugin with several files, put your code in `lua/<module>/` and expose
`setup(opts)` from `init.lua`. Use a distinct module name so another plugin
doesn't claim the same `require()` path.

### A plugin with several modules

```text
my-plugin.rex/
├── README.md
├── LICENSE
├── clutch.lua                  # optional: plugin self-metadata (dependencies, default opts)
├── lua/
│   └── my_plugin/
│       ├── init.lua          # main module exposing M.setup(opts)
│       └── helpers.lua       # require("my_plugin.helpers")
├── plugin/                   # optional: *.lua auto-sourced when the plugin loads
├── shell/                    # optional: zsh/bash/fish/PowerShell hooks
└── tests/                    # optional: test suite
```

The [structured example](../examples/structured-plugin) keeps library code under
`lua/` and reserves the root `clutch.lua` for plugin metadata. Users keep their
own [plugin specs](../README.md#plugin-specs) in their Rex config directory.

### A single-file plugin

For a small plugin like the greeting example, the module can live at the root.

```text
hello.rex/
├── README.md
├── LICENSE
└── hello.lua                 # main module exposing M.setup(opts)
```

For each module, clutch.rex tries these paths in order.

1. `<plugin>/lua/<mod>.lua`
2. `<plugin>/lua/<mod>/init.lua`
3. `<plugin>/<mod>.lua`
4. `<plugin>/<mod>/init.lua`

### Sharing a repository with Neovim

If the Neovim plugin uses `lua/`, put the Rex modules in `rex/lua/`.

```text
smart-splits.nvim/
├── lua/smart-splits/       # Neovim code, ignored by clutch.rex
└── rex/lua/smart-splits-rex/
    └── init.lua            # Rex code
```

When `rex/lua/` exists, clutch.rex looks **only** in that directory. It tries
`<mod>.lua`, then `<mod>/init.lua`. The same rule applies to `main` inference
and spec imports.

Commit modules and `plugin/*.lua` files directly to the plugin repository.
With [strict lockfile checks or revision approval](operations.md#lockfile-integrity),
clutch.rex won't load them from a nested checkout or a Git submodule.

## How clutch.rex finds the entry point

With `opts` or `config = true`, clutch.rex calls `require(main).setup(opts)`.
If the module has no `setup`, it tries `register(opts)`. A custom
`config(plugin, opts)` function takes over this step. Setting `config = false`
skips it.

Set `main` explicitly or let clutch.rex infer it from the plugin name, which
defaults to the repository name. It tries the shorter name first, stripping
`.rex`, `.lua` or `-rex` suffixes and `rex-` or `rex_` prefixes.

| Plugin name | First candidates in lookup order |
| --- | --- |
| `session-names.rex` | `session-names`, `session_names`, `session.names` |
| `rex-workspaces` | `workspaces`, `rex-workspaces`, `rex_workspaces` |
| `hello.rex` | `hello`, `hello.rex` |

If no candidate matches and the module directory (`rex/lua/` or `lua/`)
contains exactly one top-level module, clutch.rex uses that module.

### Writing `M.setup(opts)`

- Merge `opts` into fresh defaults on every call so removing an option and
  reloading resets it.
- Save `rex.call()` for an action's `run(ctx, args)` callback. During config load,
  it returns `nil` and an error. A `pcall` can succeed even when the call failed.
  `rex config check` never connects to the server, even with `REX_SERVER` set.
  The server's own config load has no client in scope.
- Use `rex.exec` or `rex.exec.start` for commands. Rex disables `os.execute`
  and `io.popen`. Keep [config load times](operations.md#time-limits) short.
- Load modules with `require` for compatibility with older Rex servers. They
  can miss a key change if only a data file or a file read with `dofile`,
  `loadfile` or `load` changed. Servers that hash the resulting keymap see
  those bindings on [config reload](operations.md#config-reloads) too.
- Target Lua 5.1 (GopherLua). Avoid LuaJIT-only APIs like `jit` and `ffi`,
  newer syntax like `goto` and `//`, `table.unpack` without a fallback, and C
  modules. Rex leaves `package.cpath` empty.

## Plugin lifecycle

1. **Startup.** `clutch.setup()` runs each enabled plugin's `init(plugin)`,
   including lazy plugins. It skips plugins held back from loading or whose
   `cond` is false.
2. **Lazy loading.** For installed, eligible lazy plugins, clutch.rex registers
   the spec's `actions` and `keys` up front. Using one of these or calling
   `require("<module>")` loads the plugin. Actions registered inside `setup()`
   alone can't trigger this first load.
3. **Loading.** At startup or on first use, the order is the same.
   1. `dependencies` load first.
   2. `<plugin>/plugin/*.lua` files (if any) are sourced in alphabetical order.
   3. Declarative `modes`, `settings`, `actions`, and `keys` are applied.
   4. `config(plugin, opts)` runs (or `require(main).setup(opts)` when `opts` is provided or `config = true`).

## Where plugin code runs

Suppose you’re using Rex for Mac with an Ubuntu session focused. You want a
picker that lists projects on Ubuntu. If you run `rex.exec` to list directories
in your palette action, you’ll see files on the Mac.

In Rex for Mac and Windows, the desktop’s bundled Rex server loads the action
and runs its Lua. The **session host** owns the session you’re working in.
For a local session, the same server does both jobs. In an action’s
[`run(ctx, args)`](https://www.superlogical.com/rex/docs/customize/actions#the-run-function),
`ctx.server` names the session host when it differs from the server running
the action. Check it each time the action runs.

| What your action needs | Where it happens with the Ubuntu session focused |
| --- | --- |
| Show a picker with `rex.ui.pick` | The Mac app presents it. |
| Read a file with `io.open` or run a program with `rex.exec` | The Mac uses its own files and programs. |
| Move a pane with `rex.session.move_block` | Rex routes the call to Ubuntu. The desktop plugin alone is enough. |
| Ask another copy of your plugin for its configured projects | The desktop calls an action registered in Ubuntu’s Rex config. |

Clutch loads the specs on each machine independently. Its [host picker](operations.md#choosing-a-host)
applies to **Plugins:** commands. Your plugin gets the original Rex action
context and decides what to do with it. See [where Lua runs](https://www.superlogical.com/rex/docs/reference/lua#where-lua-runs)
for other clients and `rex do` scripts.

### A remote project picker

Keep the [quick start spec](../README.md#quick-start) for **session-names.rex**
on the Mac. From an Ubuntu pane, **New Session…** already lets you type a
name. To add project suggestions, [set up Clutch](../README.md#installation)
on Ubuntu as well.

**Sharing lets API callers see full directory paths.** It’s off by default.
If you want to share the directories under `~/src`, put this spec in
`plugins/session-names.lua` on Ubuntu. The example disables zoxide because
its history can include paths outside `dir_roots`.

```lua
return {
  "kevinswiber/session-names.rex",
  opts = {
    key = false,
    share_projects = true,
    dir_roots = { "~/src" },
    zoxide = false,
  },
}
```

Reload Ubuntu’s Rex config and run **Plugins: Install** on Ubuntu. Open
**New Session…** from the Ubuntu pane. If `~/src` contains a project named
`atlas`, choosing it starts a session in `~/src/atlas` on Ubuntu.

Here’s how [the plugin](https://github.com/kevinswiber/session-names.rex/blob/bd39c0aae164fb27ed6bd4081b1f02e694d03185/lua/session_names/init.lua#L643-L948)
splits the work.

1. **Discover projects.** The desktop verifies the app’s connection and
   uses `rex.server(ctx.server).call` with [`client.action`](https://www.superlogical.com/rex/docs/reference/api#clientaction)
   to request `session_names_projects`. It passes the session and block IDs
   explicitly. Ubuntu reads its own options and lists directories on demand.
2. **Offer a choice.** The desktop checks the reply’s version, server
   instance, client ID, and session ID before showing the list. If the
   host doesn’t share projects, you can still type a name.
3. **Create the session.** The desktop rechecks the connection after the
   picker closes. It asks Ubuntu to create the session with the selected
   path. If the reply is lost, check the sidebar before trying again.
4. **Show the session.** The plugin separately asks the initiating app to
   select the new session with [`client.perform`](https://www.superlogical.com/rex/docs/reference/api#clientperform).
   On Mac this step requires [Remote Control](https://github.com/kevinswiber/session-names.rex#how-rex-finds-the-right-app).
   A session can exist on Ubuntu even if the Mac doesn’t switch to it.

Choosing a project works without a shell hook. For **Name It Later** on
Unix, the host plugin creates the session and marks its first pane. The
hook in that pane names the session on the first `cd` to a directory other
than home. [Review and enable the hook](operations.md#shell-hooks) on the
session host and load it in the shell’s startup file. To offer naming
without listing paths, keep `share_projects = true` and `zoxide = false`
and set `dir_roots = {}`.

## Plugin metadata (`clutch.lua`)

A plugin repo can include a root `clutch.lua` (or `rex-plugin.lua`) to declare its own dependencies or default spec metadata:

```lua
-- clutch.lua at the root of your plugin repository
return {
  name = "my-plugin.rex",
  dependencies = {
    "owner/shared-helper.rex",
  },
  opts = {
    greeting = "Hello from my-plugin",
  },
}
```

`clutch.lua` runs in an empty sandbox. Only `name`, `main`, `dependencies`,
`opts`, and `shell` are allowed, including in nested dependencies. A user's
spec takes precedence. Your metadata can add defaults to a declared plugin
but can't rename it, change its URL or path, or name or pin clutch.rex.
Dependencies load on demand by default.

Commit the metadata as a regular file. Users with strict lockfile checks
need the exact committed bytes, even for a lazy plugin or a custom filename.
Only plugins declared in the user's spec supply metadata. Document any
helper that needs metadata of its own so users know to declare it too.

Users can [require explicit dependencies](operations.md#requiring-explicit-dependencies).
In that mode, a dependency in your metadata requests a loading order. Users
choose the source and options in their own spec. Document the helper's name,
why you need it and any options its setup requires. Your own defaults still
apply under a user-chosen alias. List additional dependencies that users
will discover when they declare and install a helper. A shared helper
needs only one user declaration, even if multiple plugins request it.
In this mode, an unnamed metadata record belongs to its own plugin even
inside a list. Clutch ignores list entries that target other plugins.

### Writing a JSON manifest

For users who opt in, put a UTF-8 `clutch.json` at the root of the checkout.
You can ship it alongside equivalent Lua metadata while users migrate. See
the [two versions of the scratchpad example](../examples/structured-plugin).
The [format setting](operations.md#choosing-a-metadata-format) selects one
file. Clutch never merges the two. Keep dependencies in sync across both
files so switching formats leaves the same helpers installed.

```json
{
  "name": "my-plugin.rex",
  "main": "my_plugin",
  "dependencies": [
    "owner/helper.rex",
    { "source": "owner/library.rex", "opts": { "quiet": true } }
  ],
  "opts": { "greeting": "Hello" },
  "shell": { "fish": "hooks/start.fish" }
}
```

Use one object. Its optional fields are `name`, `main`, `source`, `opts`,
`dependencies` and `shell`. Use `source` for the string that would come first in
a Lua spec. At the top level, `name` and `source` are descriptive. Clutch applies
the manifest to the checkout that supplies it, even under a user-chosen alias.
A dependency can be a single string or an array of strings and objects.
Each helper object needs a `source` or `name`. Options are an object
or array. Shell names map to relative paths and the usual review rules apply.
The same rules for user overrides, dependency sources and shell paths apply
to both formats.

Keep a file within 16 KiB, 16 nested containers, 1,024 JSON values (including
containers) and 128 dependencies in total. The decoder rejects duplicate
keys, unknown spec fields, `null`, non-finite numbers and invalid Unicode.
The combined budget for decoding and hashing JSON in one spec is 128 KiB,
processed by plugin name. Keep large data outside the manifest.

## Shell hooks

Keep hooks short enough to [review before approval](operations.md#shell-hooks).
**Plugins: Shell Hooks → Review Hooks** displays up to 400 lines. It spells
out hidden characters such as `\x1b` or `\u{200b}` and counts them as warnings.
Use printable text and tabs. If you need a control character, use shell syntax
such as `$'\e'` or `\033`. Hook paths cannot contain control characters.

| Shell | Default locations |
| --- | --- |
| zsh | `shell/zsh/*.zsh` |
| bash | `shell/bash/*.bash` |
| fish | `shell/fish/*.fish` and `shell/fish/conf.d/*.fish` |
| PowerShell | `shell/powershell/*.ps1` |

The default loader sources an approved copy under
`shell/hooks/<sha256>.<extension>`. Paths from `$0`, `${BASH_SOURCE[0]}`,
or `status filename` may refer to that copy. Keep hooks self-contained.
Sibling files may be missing and fall outside the user's approval.

Users can trust future revisions with `shell = true` or a per-shell setting.
In that case zsh, bash and fish read the checkout directly. PowerShell gets a
new snapshot when the loaders sync.

### Check shell hook status

In an action on the machine where the hook runs, you can check how Clutch
will treat it. Pass the plugin’s configured name and the shell you care about.

```lua
local active, state = require("clutch").shell.plugin_state("session-names.rex", "fish")
```

`active` is true for `enabled` or `approved`. Other states are `pending`,
`changed`, `disabled`, `error`, and `none`. This checks Clutch’s records and
hook files. Only the shell can confirm that it loaded the hook. Keep the
check out of `setup()` because it can start commands to hash files.

### PowerShell hooks

Put a PowerShell hook in `shell/powershell/` with a `.ps1` extension or declare a relative path in the plugin's `clutch.lua` as shown here.

```lua
return { shell = { powershell = "hooks/init.ps1" } }
```

The loader dot-sources the approved script in the profile's scope. Define
functions there and avoid changing the caller's working directory or preferences.
Inside the hook, `$PSScriptRoot` is the snapshots directory.

Save scripts containing non-ASCII characters as UTF-8 with a BOM. ASCII scripts
need no BOM. Approval checks this on every platform because Windows PowerShell
5.1 can parse unmarked scripts differently from the text a user reviewed.
Review Hooks notes a leading UTF-8 BOM and CRLF line endings. A lone carriage
return still triggers a warning. clutch.rex preserves the approved bytes exactly.

## Build hooks

If your plugin needs a build, document the command and its prerequisites.
Users add `build` to their own specs. A plugin's `clutch.lua` cannot set it.
List the scripts and other inputs that command uses. [Preview Update](operations.md#previewing-one-update)
shows changes to common build files, but it can't infer every input.

For [revision approval](operations.md#approving-plugin-revisions), provide
a shell command or an argument list. A Lua callback can depend on values
the user can't identify from the spec. Leave tracked files unchanged and
keep generated Lua outside the checkout. Commit any Lua your plugin loads
in the plugin repository itself.

| Form | Example | How it runs |
| --- | --- | --- |
| Shell command | `build = "make"` | In the plugin directory using `/bin/sh` on macOS and Linux or Git's `sh` on Windows |
| Argument list | `build = { "cargo", "build", "--release" }` | Starts the program directly. Use `{ "pwsh", "-File", "build.ps1" }` for PowerShell 7. |
| Lua function | `build = function(plugin) ... end` | In the `rex do` worker. Config APIs such as `rex.action` are unavailable. |

Build commands receive `REX_PLUGIN_DIR`, `REX_CONFIG_DIR`, `REX_DATA_DIR`, and
`REX_STATE_DIR`. Each command has a `git.timeout` limit of 120 seconds by
default. On Windows, Git's shell puts its tools first on PATH. It includes
`cp`, `ls`, and `sed`. Users need to install `make` or a compiler separately.

Exit with a nonzero status on failure and put the reason first on stderr.
**Plugins: Status** shows the start of the error. A managed plugin that fails
to build stays unloaded until its [build succeeds](operations.md#build-steps)
for the current commit. For a local checkout (`dir` or `dev = true`), run
builds yourself.

## Block programs (experimental)

Rex 1.1 can run a long-lived program as a block plugin. Rex hasn't documented
this yet, so it may change. Users opt in with the `block` field of their own
spec, as with `build`. Publish the one line they copy, for example
`block = "bin/weather"`, next to your build command.

- Keep the program's path inside the repository stable. Users write it in
  their specs.
- Commit the program with its executable bit set, or produce it from your
  build. clutch.rex declares it only after a successful build when the spec
  has `build`. A local checkout (`dir` or `dev = true`) needs no build first.
- The program starts in a state directory that Rex gives the block, not in
  the checkout. Find your other files relative to the program's own path.
- Rex starts the program directly, not through a shell. A script needs a `#!`
  line and Unix line endings.
- Rex counts an exit as a crash, even with status 0. Keep the program running.
- The program's environment has `CLUTCH_BLOCK_STAMP`. Treat its value as
  opaque. It changes when the checkout changes and with every build
  clutch.rex records, which makes the reload after a run restart the program.
  A plugin without `build` whose checkout uses Git's reftable format has none.
- Don't put `block` in `clutch.lua` or `clutch.json`. A program only runs when
  the user's spec names it. `clutch.lua` ignores the field with a warning, and
  `clutch.json` rejects the whole manifest.

## Detached job launchers

An eager plugin can call `require("clutch").set_job_launcher(path)` in its
`setup` with the absolute path of a trusted executable. The last registration
wins. Passing `nil` restores the default, as does the next `clutch.setup`.
Automatic installation of missing plugins happens before eager plugins load.
Skip registration if the executable is missing. Never build or download it
during config load.

Only detached jobs use the executable. Its first argument is the shell to run,
followed by that shell's arguments. Preserve the environment, working directory
and streams. On Unix, pass the arguments directly to `/bin/sh` as an argument
vector. On Windows, process creation takes a single command line. Use standard
Windows argument quoting (for example Go's `os/exec`). Every argument after
the `cmd.exe` path is nonempty and contains no whitespace or double quotes,
so this reconstructs the fixed command without adding quotes. The executable
path itself can contain spaces. Values travel in environment variables. Leave
the variable references and redirection operators intact on the command line.
Do not add another shell or expand the variables yourself.

The wrapper should wait for the shell and return its status. The shell handles
logging and exit recording. **Only if the shell could not start**, write a
diagnostic to `CLUTCH_JOB_LOG` and then a nonzero decimal code to
`CLUTCH_JOB_EXIT`. Both are unquoted file paths. If Rex cannot start the
wrapper, clutch.rex records a failed run. It never retries a launch.

On Windows a [native helper](native-helper.md) starts background runs itself,
with no shell in between. A launcher registered here still comes first.

## Testing your plugin

Use `rex config check` to check your config in Rex's Lua 5.1 runtime. If you
write a test config, pass its path, for example
`rex config check tests/my_plugin_spec.lua`. To test an action that needs a
live session, reload your config and invoke it in Rex.

Before publishing, check [Windows filename restrictions](windows.md#files-and-builds)
and [plugin name collisions](operations.md#letter-case-in-names). Include a
working spec in your README so users can try the plugin.

[Sample specs](../examples/config-specs) · [Operations guide](operations.md) · [Back to the README](../README.md)
