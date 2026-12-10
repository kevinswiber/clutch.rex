# clutch.rex

A [lazy.nvim](https://github.com/folke/lazy.nvim)-inspired plugin manager for [Rex](https://www.superlogical.com/rex/docs), written in pure Lua 5.1 for Rex's GopherLua runtime.

## Features

- **Declarative plugin specs** — GitHub `"owner/repo"` shorthands, full git URLs, local `dir`, `dev` directories, and `virtual` config-only specs.
- **Modular spec imports** — Split plugins across `plugins/*.lua` (or `lua/plugins/*.lua`) using `{ import = "plugins" }` or `setup("plugins")`.
- **Fragment merging** — Multiple specs targeting the same plugin merge `opts` (tables and functions), `dependencies`, `keys`, `actions`, `settings`, and `modes`; supports `optional = true`, `enabled`, and `cond`.
- **Automatic lazy loading** — Custom `package.loaders` hook lazy-loads plugins on `require()`, plus lazy wrappers for declarative `actions` and `keys`.
- **Parallel git management** — Partial clones (`--filter=blob:none`) and parallel fetch/clone via `rex.exec.start`, with branch, tag, commit, pin, submodules, and full Semver range (`version = "^1.0"`) support.
- **Lockfile & security hardening** — `clutch-lock.json` lockfile-first installs, `clutch_verify` integrity checks, sandboxed `clutch.lua` metadata, safe git flags, and optional commit/tag signature verification.
- **Managed shell hooks** — Opt-in / SHA-256-pinned shell hooks (`zsh`, `bash`, `fish`) via one managed `source` line (`~/.local/share/rex/clutch/shell/init.*`).
- **Post-install/update builds** — `build` hooks (shell string, argv table, or Lua function).
- **Native Rex UI & CLI** — Interactive Command Palette menus via `rex.ui.pick` and JSON-returning CLI actions via `rex do clutch_* --json`.

## Installation

Add the bootstrap snippet below to `~/.config/rex/init.lua`:

### Bootstrap from Git

```lua
local home = assert(os.getenv("HOME"))
local data = os.getenv("XDG_DATA_HOME")
if not data or data == "" then data = home .. "/.local/share" end
local clutchpath = os.getenv("REX_CLUTCH_PATH") or (data .. "/rex/clutch/clutch.rex")

local f = io.open(clutchpath .. "/lua/clutch/init.lua", "r")
if f then
  f:close()
else
  local res, err = rex.exec({
    "git", "clone", "--filter=blob:none",
    "https://github.com/kevinswiber/clutch.rex.git", clutchpath,
  }, { timeout = 120, env = { GIT_TERMINAL_PROMPT = "0" } })
  if not res or not res.ok then
    error("Failed to clone clutch.rex: " .. tostring(err or (res and res.stderr)), 0)
  end
end

package.path = clutchpath .. "/lua/?.lua;" .. clutchpath .. "/lua/?/init.lua;" .. package.path
require("clutch").setup({
  { import = "plugins" },
})
```

### Local checkout (development)

```lua
local home = assert(os.getenv("HOME"))
local clutchpath = os.getenv("REX_CLUTCH_PATH") or (home .. "/projects/clutch.rex")
package.path = clutchpath .. "/lua/?.lua;" .. clutchpath .. "/lua/?/init.lua;" .. package.path

require("clutch").setup({
  { import = "plugins" },
})
```

## Plugin Spec Example (`~/.config/rex/plugins/example.lua`)

Because Rex's default `package.path` is `~/.config/rex/?.lua;~/.config/rex/?/init.lua`, modular specs (`plugins/*.lua`, `plugins/<group>/init.lua`) and sibling helper modules (`require("plugins.<group>.helper")`) work natively. Neovim-style `lua/plugins/` layouts are also supported automatically.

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

clutch.rex checks every spec as it loads. An unknown field is a warning with a suggestion (``unknown field `opt` (did you mean `opts`?)``), and a field of the wrong type is an error. Both appear in the Rex log and in **Plugins: Health Check** (`rex do clutch_health`). For checks while you edit, add `---@type ClutchSpec` above the `return` and point lua-language-server at clutch.rex's `lua/` directory (it ships annotations in `lua/clutch/types.lua`).

## Writing a Rex Plugin

A Rex plugin repository can follow either the recommended `lua/<module>/` layout (keeps importable Lua separate from `tests/`, `shell/`, and root `clutch.lua` metadata) or a flat single-file layout (`my_plugin.lua` at the root):

```text
my-plugin.rex/
├── README.md
├── clutch.lua                  -- optional self-metadata (dependencies, default opts)
├── lua/
│   └── my_plugin/
│       └── init.lua          -- exposes M.setup(opts) (or M.register(opts))
├── plugin/                   -- optional *.lua auto-sourced when plugin loads
└── shell/                    -- optional shell hooks (zsh, bash, fish)
```

Both `lua/<mod>` and root `<mod>` are resolved automatically, and `.rex` / `rex-` affixes are stripped when inferring `main`.

See the full [Plugin Authoring Guide](docs/writing-plugins.md) and runnable examples under [examples/](examples/):
- [examples/minimal-plugin](examples/minimal-plugin) — flat single-file plugin (`hello.lua` at root)
- [examples/structured-plugin](examples/structured-plugin) — multi-file `lua/<mod>/` plugin with `clutch.lua` self-metadata
- [examples/config-specs](examples/config-specs) — modular `~/.config/rex/plugins/` specs

## Commands (Command Palette & CLI)

| Command Palette | CLI (`rex do ...`) | Description |
| --- | --- | --- |
| **Plugins: Manage…** | `rex do clutch --json` | Interactive hub in the Command Palette |
| **Plugins: Status** | `rex do clutch_status --json` | List plugins, load times, commits, and cleanable dirs |
| **Plugins: Sync** | `rex do clutch_sync reload=true --json` | Install missing, clean unused, update installed |
| **Plugins: Install** | `rex do clutch_install --json` | Clone missing plugins and run `build` hooks |
| **Plugins: Update** | `rex do clutch_update --json` | Fetch and update non-pinned plugins |
| **Plugins: Check for Updates** | `rex do clutch_check --json` | Check remotes without modifying checkouts |
| **Plugins: Clean Unused** | `rex do clutch_clean dry_run=true --json` | Remove unmanaged directories from plugin root |
| **Plugins: Restore from Lockfile** | `rex do clutch_restore --json` | Checkout exact commits from `clutch-lock.json` |
| **Plugins: Build** | `rex do clutch_build --json` | Re-run declared `build` steps |
| **Plugins: Log** | `rex do clutch_log plugin=foo --json` | View recent commits |
| **Plugins: Health Check** | `rex do clutch_health --json` | Diagnose git, specs, dirty repos, lockfile drift |
| **Plugins: Verify Integrity** | `rex do clutch_verify --json` | Verify lockfile SHAs, allowed URLs, dirty trees, and signatures |
| **Plugins: Shell Hooks** | `rex do clutch_shell --json` | Inspect, approve, revoke, or view snippets for plugin shell hooks |
| **Plugins: Startup Profile** | `rex do clutch_profile --json` | Inspect setup and per-plugin load timings |
| **Plugins: Reload Rex Config** | `rex do clutch_reload --json` | Run `rex config reload` |

## Shell Hooks

Plugins that ship shell integration (`shell/zsh/*.zsh`, `shell/bash/*.bash`, `shell/fish/conf.d/*.fish`) are **never enabled silently**. Add one static loader line once to your shell rc:

- **zsh** (`~/.zshrc`): `source "${XDG_DATA_HOME:-$HOME/.local/share}/rex/clutch/shell/init.zsh"`
- **bash** (`~/.bashrc`): `source "${XDG_DATA_HOME:-$HOME/.local/share}/rex/clutch/shell/init.bash"`
- **fish** (`config.fish`): `source "$HOME/.local/share/rex/clutch/shell/init.fish"`

Approve hooks interactively when prompted after **Plugins: Sync** / **Plugins: Install** (SHA-256 pinned in `~/.local/state/rex/clutch/shell-trust.json`, automatically paused if an update modifies the hook), or opt in/out declaratively in your plugin spec (`shell = true`, `shell = false`, or `shell = { zsh = true, fish = true, bash = false }`).

## Security

- **`clutch.lua` sandboxing:** Plugin self-metadata runs in an empty Lua sandbox (no globals, no bytecode) with an explicit allowlist (`name`, `main`, `dependencies`, `opts`, `shell`). Plugins cannot inject `build`, `init`, `config`, `settings`, `keys`, or `actions`.
- **Plugin names:** A plugin's `name` (explicit, derived from its URL, or set by its own `clutch.lua`) must be a single directory name of letters, digits, `.`, `_`, and `-`. Names starting with `.`, ending in `.cloning`, or reserved by clutch.rex (`shell`, `clutch.rex`) are rejected, so no spec can place a plugin outside the plugin root.
- **Git hardening:** All git commands run with `-c core.hooksPath=/dev/null -c core.fsmonitor=false -c protocol.ext.allow=never`; `http://` and `git://` URLs are rejected by default (`security.allow_insecure_urls = false`).
- **Staged installs:** A plugin is cloned, checked out at its locked or configured revision, and signature-checked in a hidden `.staging-*` directory under the plugin root, then moved into place. A clone that fails any step leaves nothing behind, so an unverified or wrong-revision checkout is never loaded. Leftover staging directories from an interrupted install are removed on the next install.
- **One operation at a time:** Install, update, clean, restore, sync, and build hold a lock (`<root>/.lock`). A second caller gets a "another clutch.rex operation is running" error instead of racing the first. A lock older than 10 minutes (or three times `git.timeout`) is treated as abandoned and taken over.
- **Lockfile integrity:** `clutch_install` honors exact 40-char SHAs in `clutch-lock.json` by default (`security.lockfile_install = true`). Each entry also records the plugin's URL; a locked commit is ignored if the spec now points at a different URL, and `clutch_verify` reports the mismatch. Set `security.strict_lockfile = true` to refuse loading remote plugins whose `HEAD` or working tree diverges from `clutch-lock.json`, and `verify_signature = true` (global or per-plugin) to require valid GPG/SSH git signatures.

## Running Tests

```sh
# Inside Rex's GopherLua 5.1 runtime
rex config check tests/clutch_spec.lua
rex config check tests/git_spec.lua

# Standalone LuaJIT / Lua
luajit tests/clutch_spec.lua && luajit tests/git_spec.lua
```

## Example Plugins

- [kevinswiber/session-names.rex](https://github.com/kevinswiber/session-names.rex) — Interactive named session creation, automatic directory naming on first `cd`, and a launch-time session picker.

## License

Apache License 2.0. See [LICENSE](LICENSE). Inspired by [folke/lazy.nvim](https://github.com/folke/lazy.nvim).
