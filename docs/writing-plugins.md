# Writing a Rex Plugin for `clutch.rex`

This guide covers how to structure, configure, and test a Lua plugin for [Rex](https://www.superlogical.com/rex/docs) managed by `clutch.rex`.

## Directory Layout

`clutch.rex` resolves modules from **both** `<plugin>/lua/` and the plugin repository root (`<plugin>/`).

### Recommended: `lua/<module>/`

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

Why `lua/<module>/` is recommended for plugin repositories:

- **Separates importable Lua modules** from non-library files (`tests/`, `shell/`, `bin/`, `README.md`, `LICENSE`).
- **Prevents module name collisions** with root-level files. In particular, `clutch.rex` reads an optional root `clutch.lua` file for plugin metadata — keeping library code under `lua/` ensures root files can never collide with `require("clutch")` or another plugin's module name.
- **Familiar** to anyone coming from `lazy.nvim` / Neovim.

> **Note for Rex user configs (`~/.config/rex/`):** Unlike Neovim, Rex is Lua-only and puts `~/.config/rex/` directly on `package.path`, so user plugin specs should live in `~/.config/rex/plugins/*.lua` (no `lua/` directory needed). `lua/plugins/` is also supported as a fallback.

### Flat Single-File Layout

For tiny single-file plugins without extra directories or a root `clutch.lua`, you can skip `lua/` and place the module directly at the repository root:

```text
hello.rex/
├── README.md
├── LICENSE
└── hello.lua                 # main module exposing M.setup(opts)
```

`clutch.rex` searches in this order:
1. `<plugin>/lua/<mod>.lua`
2. `<plugin>/lua/<mod>/init.lua`
3. `<plugin>/<mod>.lua`
4. `<plugin>/<mod>/init.lua`

### Repos shared with Neovim: `rex/lua/`

If one repository holds both a Neovim plugin (in `lua/`) and a Rex plugin, put the Rex modules in `rex/lua/`:

```text
smart-splits.nvim/
├── lua/smart-splits/       # Neovim code, ignored by clutch.rex
└── rex/lua/smart-splits-rex/
    └── init.lua            # Rex code
```

When `<plugin>/rex/lua/` exists, clutch.rex loads modules **only** from it (`rex/lua/<mod>.lua`, then `rex/lua/<mod>/init.lua`) and never falls back to `lua/` or the repo root, so the two plugins can't shadow each other. `main` inference and spec imports use `rex/lua/` too. Other Rex plugin managers (Amber, TaterDoge/lazy.rex) use the same convention.

## Entry Point & `main` Inference

When a user specifies `opts = { ... }` or `config = true`, `clutch.rex` requires the plugin's `main` module and calls `mod.setup(opts)` (falling back to `mod.register(opts)` if `setup` is absent).

If the user doesn't set `main = "..."`, `clutch.rex` infers it from the repository name by stripping `.rex`, `.lua`, `-rex`, `rex-`, and `rex_` affixes and converting `-` to `_` (or `.`):

| Repository name | Inferred `main` candidates tried |
| --- | --- |
| `session-names.rex` | `session_names`, `session-names`, `session.names`, ... |
| `rex-workspaces` | `workspaces`, `rex_workspaces`, `rex-workspaces`, ... |
| `hello.rex` | `hello`, ... |

If `<plugin>/lua/` contains exactly one top-level module, `clutch.rex` falls back to that module automatically.

### Best Practices for `M.setup(opts)`

- **Keep defaults immutable** and merge `opts` into a fresh table each time `setup()` runs so `rex config reload` resets removed options cleanly.
- **Never call `rex.call()` at top-level or inside `setup()`** — while the config loads it never reaches a server: it returns nil and an error (`rex config check` never connects, even with `REX_SERVER` set, and reports a warning; the server's own config load has no client in scope). It doesn't raise, so wrapping it in `pcall` hides the failure. Call `rex.call()` only inside `rex.action` `run(ctx, args)` callbacks.
- **Use `rex.exec` / `rex.exec.start`** instead of `os.execute` / `io.popen`, which Rex disables.
- **Load your Lua files with `require`** — after a config reload, a Rex app fetches its keys again only when a Lua file the config loaded has changed, and Rex counts the files `require` reads. `clutch.rex` makes your modules, your `plugin/*.lua` files, and `clutch.lua` count. A file you load yourself with `dofile`, `loadfile`, or `load` doesn't, and neither does a data file that `setup()` reads to decide keys or actions: after a change to only that file, the app keeps its old keys until the config is reloaded from the app.
- **Target Lua 5.1 (GopherLua)** — avoid LuaJIT-only APIs (`jit`, `ffi`), Lua 5.2+ syntax (`goto`, `//`, `table.unpack` without fallback), and C modules (`package.cpath` is empty).

## Plugin Lifecycle

1. **`init(plugin)`** (user spec) — Runs during `clutch.setup()`, even if `lazy = true`.
2. **Lazy triggers** — For `lazy = true` plugins, declarative `actions` and `keys` are registered upfront as wrappers that load the plugin on first use. Calling `require("<module>")` from anywhere also triggers lazy loading automatically.
3. **Load order** (when a plugin loads):
   1. `dependencies` load first.
   2. `<plugin>/plugin/*.lua` files (if any) are sourced in alphabetical order.
   3. Declarative `modes`, `settings`, `actions`, and `keys` are applied.
   4. `config(plugin, opts)` runs (or `require(main).setup(opts)` when `opts` is provided or `config = true`).

## Self-Metadata (`clutch.lua`)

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

`clutch.lua` runs in an empty sandbox and may only set `name`, `main`, `dependencies`, `opts`, and `shell`; anything else is ignored. User specs are always merged **after** `clutch.lua`, so user `opts` and settings override the plugin's defaults. The same holds for the specs in `dependencies`, at any depth: they're filtered by the same allowlist, a user's own spec for the same plugin overrides them, and they can't name or pin clutch.rex. If the user already declares a plugin, your metadata adds to it but can't rename it or change its URL or path. A dependency you declare is installed, but as a dependency it loads only when your plugin does.

## Shell Hooks

Users can read your hooks before they approve them (**Plugins: Shell Hooks > your plugin > Review Hooks**), with hidden characters written out (`\x1b`, `\u{200b}`) and counted as warnings. For PowerShell, a leading UTF-8 BOM and CRLF line endings appear as format notes. A lone carriage return still triggers a warning. Keep hooks short and plain: printable text and tabs, no raw control characters (write an escape the way your shell spells it, such as `$'\e'` or `\033`), and at most 400 lines, since the view stops there.

Hooks under `shell/zsh/*.zsh`, `shell/bash/*.bash`, `shell/fish/(conf.d/)?*.fish` and `shell/powershell/*.ps1` (or the paths your `clutch.lua` names in `shell`) need approval by default. Users can opt into future changes with `shell = true` or a per-shell setting. In that case zsh, bash and fish read the checkout directly and PowerShell gets a fresh snapshot on sync. An approved hook is sourced from a copy that clutch.rex keeps under its own data directory (`shell/hooks/<sha256>.<extension>`), not from your repository, so inside the hook `$0`, `${BASH_SOURCE[0]}`, and `status filename` name that copy. Don't locate sibling files relative to the hook; anything else it sources hasn't been approved by the user anyway. Hook paths may not contain control characters.

Put a PowerShell hook in `shell/powershell/` with a `.ps1` extension or declare a relative path in the plugin's `clutch.lua` as shown here.

```lua
return { shell = { powershell = "hooks/init.ps1" } }
```

The loader dot-sources the approved script in the profile's scope. Define functions there and avoid changing the caller's working directory or preferences. Inside the hook, `$PSScriptRoot` is the snapshots directory. Save scripts containing non-ASCII characters as UTF-8 with a BOM. ASCII scripts need no BOM. Approval enforces this on every platform because Windows PowerShell 5.1 can parse unmarked scripts differently from the text a user reviewed. clutch.rex preserves the approved bytes exactly.

## Build Hooks

If your plugin needs a post-install or post-update step (compiling a helper binary, generating completions, etc.), tell users to add `build` to their spec. A plugin's own `clutch.lua` can't declare it, because that would let a plugin run commands without the user writing them:

- Shell command string: `build = "make"` (runs in `plugin.dir` via `/bin/sh -c`; on Windows via the `sh` that Git for Windows ships, with its directory first on `PATH`, so `cp`, `ls`, and `sed` are found)
- Argv table: `build = { "cargo", "build", "--release" }` (the program is started directly, with no shell; on Windows this is how to run PowerShell: `{ "pwsh", "-File", "build.ps1" }`)
- Lua function: `build = function(plugin) ... end`

Build commands receive `REX_PLUGIN_DIR`, `REX_CONFIG_DIR`, `REX_DATA_DIR`, and `REX_STATE_DIR` in their environment.

A string is a POSIX shell command on every system, so one `build` works for all your users if it sticks to POSIX `sh` and the tools Git for Windows brings (no `make` or compiler there unless the user installed one). Plugin names that Windows reserves for devices (`nul`, `con`, `aux`, `prn`, `com1`…`com9`, `lpt1`…`lpt9`, with or without an extension) or that end in a dot can't be installed on Windows. A user can't install two plugins whose names differ only in letter case, on any system, so don't name a repo after another plugin in other case.

Builds run in clutch.rex's background script (`rex do bin/clutch.lua`), outside Rex, so they have no time limit, but a `build` function runs in that script and not in the Rex server: it can't call `rex.action`, `rex.ui`, or other config-only APIs. Each build command is still stopped after `git.timeout` seconds (default 120).

clutch.rex doesn't load a plugin until its build has succeeded for the commit it's on. If an update brings in a commit whose build fails, your plugin stays unloaded, with a warning in the Rex log, until a build succeeds; Rex never runs your plugin's code against a stale or half-finished build. A build command should therefore exit nonzero when it fails, and print the reason to stderr: the first part of that message is what users see in **Plugins: Status**. See [Build steps](../README.md#build-steps) in the README for the details.

While you develop a plugin from a local checkout (`dev = true` or `dir`), clutch.rex doesn't track its build or hold it back; run the build yourself.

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

## Testing Your Plugin

Test directly inside Rex's actual GopherLua 5.1 runtime with `rex config check`:

```sh
rex config check tests/my_plugin_spec.lua
```

See the runnable examples under [examples/](../examples/):
- [examples/minimal-plugin](../examples/minimal-plugin) — Flat single-file plugin (`hello.lua` at root).
- [examples/structured-plugin](../examples/structured-plugin) — Multi-file `lua/<mod>/` plugin with `clutch.lua` self-metadata.
- [examples/config-specs](../examples/config-specs) — Example `~/.config/rex/plugins/` specs (remote, lazy actions/keys, virtual key modes).
