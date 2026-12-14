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
- Load modules with `require`. Rex uses changes to loaded Lua files to decide
  when to fetch new key bindings. clutch.rex includes modules, `plugin/*.lua`
  and `clutch.lua` in that check. If only a data file or a file you read with
  `dofile`, `loadfile` or `load` changes, reload from the Rex app to refresh keys.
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

## Call an action on a remote server

Rex for Mac and Rex for Windows [run your plugin's actions on the desktop](https://www.superlogical.com/rex/docs/reference/lua#where-lua-runs)
even when a pane on another machine has focus. If the plugin needs data
from that machine, register a Lua action in the remote server's config.
An action supplied by a plugin needs that plugin installed and enabled there.

For example, load the [hello plugin](#try-a-local-plugin) on the remote
server. In your desktop plugin's `setup()`, register this action. Focus a
remote pane and choose **Ask the Remote Server** in the Command Palette.

```lua
local clutch = require("clutch")
rex.action({
  name = "ask_remote",
  title = "Ask the Remote Server",
  run = function(ctx)
    local reply, err = clutch.remote_action(ctx, "hello", { name = "Rex" })
    if not reply then
      error(err, 0)
    end
    rex.log("info", reply.result.message)
    return reply.result
  end,
})
```

The desktop server logs `Hello, Rex!` with the example's greeting.
`clutch.remote_action(ctx, name [, args])` sends one
[`client.action`](https://www.superlogical.com/rex/docs/reference/api#clientaction)
request through `rex.server(ctx.server)`. Pass the action's context, a
configuration action name such as `hello`, and optionally a table of named
arguments. Dotted names refer to client or block operations and are rejected.

- The helper forwards `session_id` and `block_id` when present. The app must
  already be attached to the session. The remote handler sees origin `api`
  and the app's client ID on that server. Keep prompts in the desktop action.
- Check `reply` for success. `reply.result` can be `false` or absent. If the
  remote action used `rex.client.queue`, inspect `reply.client_actions` as data.
  clutch.rex never runs those requests. Let the desktop plugin decide which
  UI action, if any, to perform.
- On Rex for Mac build 2402, the remote handler returned data with
  **Remote Control** on and off. A separate `client.perform` asking the
  app to switch sessions required Remote Control. See the
  [Mac to Linux test](decisions.md#37-remote-actions-return-the-full-rex-reply).
- Call from an action after config load. A missing `ctx.server`, an unknown
  action or a failed request returns `nil, err`. There is no local fallback
  or automatic retry. After a timeout, check whether the remote work took
  effect before asking for it again.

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

## Testing your plugin

Use `rex config check` to check your config in Rex's Lua 5.1 runtime. If you
write a test config, pass its path, for example
`rex config check tests/my_plugin_spec.lua`. To test an action that needs a
live session, reload your config and invoke it in Rex.

Before publishing, check [Windows filename restrictions](windows.md#files-and-builds)
and [plugin name collisions](operations.md#letter-case-in-names). Include a
working spec in your README so users can try the plugin.

[Sample specs](../examples/config-specs) · [Operations guide](operations.md) · [Back to the README](../README.md)
