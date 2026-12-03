# lazy.rex

A [lazy.nvim](https://github.com/folke/lazy.nvim)-inspired plugin manager for [Rex](https://www.superlogical.com/rex/docs), written in pure Lua 5.1 for Rex's GopherLua runtime.

## Features

- **Declarative plugin specs** — GitHub `"owner/repo"` shorthands, full git URLs, local `dir`, `dev` directories, and `virtual` config-only specs.
- **Modular spec imports** — Split plugins across `plugins/*.lua` (or `lua/plugins/*.lua`) using `{ import = "plugins" }` or `setup("plugins")`.
- **Fragment merging** — Multiple specs targeting the same plugin merge `opts` (tables and functions), `dependencies`, `keys`, `actions`, `settings`, and `modes`; supports `optional = true`, `enabled`, and `cond`.
- **Automatic lazy loading** — Custom `package.loaders` hook lazy-loads plugins on `require()`, plus lazy wrappers for declarative `actions` and `keys`.
- **Parallel git management** — Partial clones (`--filter=blob:none`) and parallel fetch/clone via `rex.exec.start`, with branch, tag, commit, pin, submodules, and full Semver range (`version = "^1.0"`) support.
- **Deterministic lockfile** — `lazy-lock.json` for reproducible installs and `lazy_restore`.
- **Post-install/update builds** — `build` hooks (shell string, argv table, or Lua function).
- **Native Rex UI & CLI** — Interactive Command Palette menus via `rex.ui.pick` and JSON-returning CLI actions via `rex do lazy_* --json`.

## Installation

Add the bootstrap snippet below to `~/.config/rex/init.lua`:

### Bootstrap from Git

```lua
local home = assert(os.getenv("HOME"))
local data = os.getenv("XDG_DATA_HOME")
if not data or data == "" then data = home .. "/.local/share" end
local lazypath = os.getenv("REX_LAZY_PATH") or (data .. "/rex/lazy/lazy.rex")

local f = io.open(lazypath .. "/lua/lazy/init.lua", "r")
if f then
  f:close()
else
  local res, err = rex.exec({
    "git", "clone", "--filter=blob:none",
    "https://github.com/kevinswiber/lazy.rex.git", lazypath,
  }, { timeout = 120, env = { GIT_TERMINAL_PROMPT = "0" } })
  if not res or not res.ok then
    error("Failed to clone lazy.rex: " .. tostring(err or (res and res.stderr)), 0)
  end
end

package.path = lazypath .. "/lua/?.lua;" .. lazypath .. "/lua/?/init.lua;" .. package.path
require("lazy").setup({
  { import = "plugins" },
})
```

### Local checkout (development)

```lua
local home = assert(os.getenv("HOME"))
local lazypath = os.getenv("REX_LAZY_PATH") or (home .. "/projects/lazy.rex")
package.path = lazypath .. "/lua/?.lua;" .. lazypath .. "/lua/?/init.lua;" .. package.path

require("lazy").setup({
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

## Writing a Rex Plugin

A Rex plugin repository can follow either the recommended `lua/<module>/` layout (keeps importable Lua separate from `tests/`, `shell/`, and root `lazy.lua` metadata) or a flat single-file layout (`my_plugin.lua` at the root):

```text
my-plugin.rex/
├── README.md
├── lazy.lua                  -- optional self-metadata (dependencies, default opts)
├── lua/
│   └── my_plugin/
│       └── init.lua          -- exposes M.setup(opts) (or M.register(opts))
├── plugin/                   -- optional *.lua auto-sourced when plugin loads
└── shell/                    -- optional shell hooks (zsh, bash, fish)
```

Both `lua/<mod>` and root `<mod>` are resolved automatically, and `.rex` / `rex-` affixes are stripped when inferring `main`.

See the full [Plugin Authoring Guide](docs/writing-plugins.md) and runnable examples under [examples/](examples/):
- [examples/minimal-plugin](examples/minimal-plugin) — flat single-file plugin (`hello.lua` at root)
- [examples/structured-plugin](examples/structured-plugin) — multi-file `lua/<mod>/` plugin with `lazy.lua` self-metadata
- [examples/config-specs](examples/config-specs) — modular `~/.config/rex/plugins/` specs

## Commands (Command Palette & CLI)

| Command Palette | CLI (`rex do ...`) | Description |
| --- | --- | --- |
| **Plugins: Manage…** | `rex do lazy --json` | Interactive hub in the Command Palette |
| **Plugins: Status** | `rex do lazy_status --json` | List plugins, load times, commits, and cleanable dirs |
| **Plugins: Sync** | `rex do lazy_sync reload=true --json` | Install missing, clean unused, update installed |
| **Plugins: Install** | `rex do lazy_install --json` | Clone missing plugins and run `build` hooks |
| **Plugins: Update** | `rex do lazy_update --json` | Fetch and update non-pinned plugins |
| **Plugins: Check for Updates** | `rex do lazy_check --json` | Check remotes without modifying checkouts |
| **Plugins: Clean Unused** | `rex do lazy_clean dry_run=true --json` | Remove unmanaged directories from plugin root |
| **Plugins: Restore from Lockfile** | `rex do lazy_restore --json` | Checkout exact commits from `lazy-lock.json` |
| **Plugins: Build** | `rex do lazy_build --json` | Re-run declared `build` steps |
| **Plugins: Log** | `rex do lazy_log plugin=foo --json` | View recent commits |
| **Plugins: Health Check** | `rex do lazy_health --json` | Diagnose git, specs, dirty repos, lockfile drift |
| **Plugins: Startup Profile** | `rex do lazy_profile --json` | Inspect setup and per-plugin load timings |
| **Plugins: Reload Rex Config** | `rex do lazy_reload --json` | Run `rex config reload` |

## Running Tests

```sh
# Inside Rex's GopherLua 5.1 runtime
rex config check tests/lazy_spec.lua

# Standalone LuaJIT / Lua
luajit tests/lazy_spec.lua
```

## Example Plugins

- [kevinswiber/session-names.rex](https://github.com/kevinswiber/session-names.rex) — Interactive named session creation, automatic directory naming on first `cd`, and a launch-time session picker.

## License

Apache License 2.0. See [LICENSE](LICENSE). Inspired by [folke/lazy.nvim](https://github.com/folke/lazy.nvim).
