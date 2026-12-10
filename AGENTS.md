# AGENTS.md

Notes for anyone, human or agent, changing clutch.rex itself. To use clutch.rex, read [README.md](README.md); to write a plugin, read [docs/writing-plugins.md](docs/writing-plugins.md).

## Runtime constraints

- Code runs in Rex's GopherLua, which is Lua 5.1. Don't use `goto`, integer division `//`, bitwise operators, `table.unpack` without a fallback, or `utf8`.
- Tests also run under LuaJIT and Lua 5.4, so code must work in all three.
- Rex blocks `os.execute` and `io.popen`. Run external commands through `clutch.core.process` (which uses `rex.exec` inside Rex), never directly.
- Nothing may call `rex.call()` while the config loads; `rex config check` has no server.

## Layout

| Path | What's there |
| --- | --- |
| `lua/clutch/init.lua` | `setup()`, the public API |
| `lua/clutch/core/spec.lua` | Parsing, merging, and checking plugin specs; scanning the plugin root |
| `lua/clutch/core/loader.lua` | `package.loaders` hook, startup loading, lazy loading |
| `lua/clutch/core/handlers.lua` | Registering plugin actions, keys, settings, and modes with Rex |
| `lua/clutch/core/config.lua` | Defaults and option handling |
| `lua/clutch/manage/init.lua` | install, update, clean, restore, sync, build, verify, health |
| `lua/clutch/manage/git.lua` | Git commands, URL validation, safe git flags |
| `lua/clutch/manage/lock.lua` | `clutch-lock.json` |
| `lua/clutch/manage/oplock.lua` | Cross-process lock around operations that change the plugin root |
| `lua/clutch/manage/shell.lua` | Shell hook discovery and SHA-256 approvals |
| `lua/clutch/actions.lua`, `lua/clutch/ui.lua` | `clutch_*` Rex actions and Command Palette pickers |
| `lua/clutch/types.lua` | lua-language-server annotations for specs; never loaded at runtime |
| `tests/` | Test suites (see below) |
| `examples/` | Example plugins and spec files; tests load some of them |

## Rules that are easy to break

- Plugin names are validated in `core/spec.lua` (`validate_name`). Never build a path under the plugin root from anything else.
- Entries in the plugin root that start with `.` (`.lock`, `.staging-*`) belong to clutch.rex. `update_state` skips them; keep it that way.
- Installs clone into a `.staging-*` directory and are moved into place only after checkout and signature checks pass. Don't check out or build in the final directory before that move.
- Public operations that change the plugin root go through `Oplock.with_lock` (see the bottom of `manage/init.lua`). New ones should too.
- Spec fields: when you add one, add it to `SCALAR_FIELDS` or `SPEC_FIELDS` (and `FIELD_TYPES`) in `core/spec.lua`, to `lua/clutch/types.lua`, and to the Fields table in the README. Otherwise users get "unknown field" warnings for it.
- `clutch.lua` files inside plugins run in a sandbox with an allowlist (`PKG_ALLOWED_FIELDS`). Don't widen it without a reason.
- Every git command must go through `git.lua`, which adds the hardening flags.

## Tests

```sh
rex config check tests/clutch_spec.lua   # inside Rex's runtime
rex config check tests/git_spec.lua
luajit tests/clutch_spec.lua && luajit tests/git_spec.lua
lua5.4 tests/clutch_spec.lua && lua5.4 tests/git_spec.lua
```

Tests build local git repos with `file://` URLs in a temp directory and never touch `~/.local/share/rex`. Add a test with each behavior change, and run all three runtimes before committing.

## Conventions

- Commits and PR titles use Conventional Commits without a scope: `feat: ...`, `fix: ...`, `chore: ...`.
- Keep docs in step with code: user-visible behavior goes in the README, plugin-author behavior in `docs/writing-plugins.md`.
