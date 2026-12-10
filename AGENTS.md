# AGENTS.md

Notes for anyone, human or agent, changing clutch.rex itself. To use clutch.rex, read [README.md](README.md); to write a plugin, read [docs/writing-plugins.md](docs/writing-plugins.md).

## Runtime constraints

- Code runs in Rex's GopherLua, which is Lua 5.1. Don't use `goto`, integer division `//`, bitwise operators, `table.unpack` without a fallback, or `utf8`.
- Tests also run under LuaJIT and Lua 5.4, so code must work in all three.
- Rex blocks `os.execute` and `io.popen`. Run external commands through `clutch.core.process` (which uses `rex.exec` inside Rex), never directly.
- Nothing may call `rex.call()` while the config loads; `rex config check` has no server.
- Rex stops a config load after 5 seconds in total and an action after 30 (killing the commands it started). Nothing in the config load may block on the network or on any command that can take more than a few milliseconds: no clones, fetches, or builds. Actions must finish well under 30 seconds; anything that may take longer starts `bin/clutch.lua` detached through `clutch.manage.job` (`Job.start`) and returns at once. `bin/clutch.lua`, run by `rex do`, has no time limit.
- A detached command must not write to inherited stdout or stderr: when the process that started it exits (e.g. `rex config check`), the write kills it with SIGPIPE. Redirect its output to a file or `/dev/null`.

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
| `lua/clutch/manage/builds.lua` | `builds.json`: which commit each plugin's `build` last ran for, and which plugins need a build |
| `lua/clutch/manage/oplock.lua` | Cross-process lock around operations that change the plugin root |
| `lua/clutch/manage/shell.lua` | Shell hook discovery, SHA-256 approvals, and the snapshots the loaders source |
| `lua/clutch/manage/me.lua` | clutch.rex managing its own checkout: when it is safe to change, `preload()`, recovering an interrupted swap |
| `lua/clutch/manage/job.lua` | Starting `bin/clutch.lua` in the background, its log and status file, the `install.missing` guard |
| `lua/clutch/script.lua`, `bin/clutch.lua` | The `rex do bin/clutch.lua cmd=...` script: loads the spec by running the user's config, runs one operation, reloads |
| `bin/reload` | Finds the `rex` CLI and reloads the config; the README bootstrap runs it after cloning |
| `lua/clutch/actions.lua`, `lua/clutch/ui.lua` | `clutch_*` Rex actions and Command Palette pickers |
| `lua/clutch/types.lua` | lua-language-server annotations for specs; never loaded at runtime |
| `tests/` | Test suites (see below) |
| `examples/` | Example plugins and spec files; tests load some of them |

## Rules that are easy to break

- Plugin names are validated in `core/spec.lua` (`validate_name`). Never build a path under the plugin root from anything else.
- Entries in the plugin root that start with `.` (`.oplock`, `.staging-*`, `.old-clutch.rex-*`, and the old `.lock*` directories the sweep removes) belong to clutch.rex. `update_state` skips them; keep it that way. Never delete or rename `.oplock`: it is a `flock` file, and replacing it would let two processes hold the lock.
- Installs clone into a `.staging-*` directory and are moved into place only after checkout and signature checks pass. Don't check out or build in the final directory before that move. The move (`promote`) goes through `Fs.rename_noreplace`, which never replaces or deletes an existing destination; don't swap it for `os.rename` or remove the destination first.
- Public operations that change the plugin root go through `Oplock.with_lock` (see the bottom of `manage/init.lua`). New ones should too. A new destructive step inside an operation (removing, moving, or rewriting a checkout, or a file other processes read) calls `Oplock.ensure()` first, so an operation that lost the lock stops before it (docs/decisions.md 25).
- Spec fields: when you add one, add it to `SCALAR_FIELDS` or `SPEC_FIELDS` (and `FIELD_TYPES`) in `core/spec.lua`, to `lua/clutch/types.lua`, and to the Fields table in the README. Otherwise users get "unknown field" warnings for it.
- `clutch.lua` files inside plugins run in a sandbox with an allowlist (`PKG_ALLOWED_FIELDS`). Don't widen it without a reason.
- Every git command must go through `git.lua`, which adds the hardening flags.
- clutch.rex's own entry (`Config.me_plugin`) is never in `Config.plugins`, so it is never loaded, installed, or cleaned. Operations that should include it (update, check, restore, verify, status, health, log, `Lock.update`) add it explicitly, last, and only change it when `Me.manageable` says so.
- clutch.rex never checks out over its own running checkout. Updates and restores stage the new version in a `.staging-*` clone, then swap directories with `Fs.swap_dir` (old one aside to `.old-clutch.rex-*`, new one in, old one removed); `Me.recover`, run by the staging sweep at the start of install and update, renames the old one back if a run died between the renames. Keep it that way.
- A new module under `lua/clutch/` must be added to `Me.MODULES` in `manage/me.lua`, so `Me.preload()` loads it before the swap; `tests/self_update_spec.lua` fails until it is.
- Code that runs a plugin's `build` goes through `run_build` in `manage/init.lua`, which records the result in `builds.json`. A build that isn't recorded leaves the plugin held back or wrongly marked as built.
- Per-plugin work at config load should read files rather than start processes, since every process counts against the 5-second limit. `Git.head_commit` reads the checked-out commit straight from `.git` for that reason; `Git.info` runs git twice.

## Tests

```sh
for t in tests/*_spec.lua; do rex config check "$t"; luajit "$t"; lua5.4 "$t"; done
```

`tests/bootstrap_spec.lua` runs the README's bootstrap block end to end, so changing that block or the install path can break it. `tests/script_spec.lua` covers `bin/clutch.lua` and `install.missing`; under plain Lua it also runs the script against a scratch Rex server. Each test file must finish in 2 seconds or less under `rex config check` on a dev Mac. That run is a config load, which Rex stops after 5 seconds, and the macOS CI runner is about 2x slower (up to 2.5x), so 2 seconds locally is already 4 to 5 seconds there. Time a file with `time rex config check tests/<file>`. When one gets close, split its independent tests into a new `*_spec.lua` (shared setup goes in `tests/helpers/`) and add it to all three runner blocks in `.github/workflows/ci.yml`, or run slow tests only outside Rex (`type(rex) ~= "table"`). Fixture git goes through `tests/helpers/git.lua`, which isolates git from your own config. Tests build local `file://` repos in a temp directory and never touch `~/.local/share/rex`. Add a test with each behavior change, and run all three runtimes before committing.

## Conventions

- Commits and PR titles use Conventional Commits without a scope: `feat: ...`, `fix: ...`, `chore: ...`.
- Keep docs in step with code: user-visible behavior goes in the README, plugin-author behavior in `docs/writing-plugins.md`.
- Record design decisions and the limitations they accept in [docs/decisions.md](docs/decisions.md). A change that makes such a decision adds an entry; one that reverses it or hits its "Revisit if" trigger updates the existing entry.
