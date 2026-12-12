# AGENTS.md

Notes for anyone, human or agent, changing clutch.rex itself. To use clutch.rex, read [README.md](README.md); to write a plugin, read [docs/writing-plugins.md](docs/writing-plugins.md).

## Runtime constraints

- Code runs in Rex's GopherLua, which is Lua 5.1. Don't use `goto`, integer division `//`, bitwise operators, `table.unpack` without a fallback, or `utf8`.
- Tests also run under LuaJIT and Lua 5.4, so code must work in all three.
- Rex blocks `os.execute` and `io.popen`. Run external commands through `clutch.core.process` (which uses `rex.exec` inside Rex), never directly.
- Nothing may call `rex.call()` while the config loads: it never reaches a server there. Under `rex config check` it returns nil and "script API invoker is not configured" whatever `REX_SERVER` or `--server` says (and the report gets a warning); in a server's own config load it returns nil and "there is no client in scope". It doesn't raise, so a `pcall` around it succeeds; check the result instead. Under `rex do` it reaches the server the CLI connects to.
- In an action, `rex.call`, `rex.session`, and `rex.block` go to the server that owns the action's session. That is another server when `ctx.server` is set: Rex for Mac and Rex for Windows run every action from their bundled server, also when the focused session is on a remote host. The client relays the call, the answer describes the other machine, and a client that relays nothing (`rex api call`) leaves the action blocked. `rex.exec` and `rex.client.<method>` stay on the server running the Lua. Don't ask a server about itself (`server.status`) when `ctx.server` is set.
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
| `lua/clutch/core/platform.lua` | What differs between operating systems: whether this is Windows, the home directory, absolute paths |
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
| `lua/clutch/actions.lua`, `lua/clutch/ui.lua` | `clutch_*` Rex actions, Command Palette pickers, and opening the floating pane |
| `lua/clutch/watch.lua` | The run viewer (`cmd=watch`): follows a background run's log and status in a terminal; the floating pane runs it |
| `lua/clutch/report.lua` | The report viewer (`cmd=report`): asks the server's actions for a read-only report (status, health, verify, profile, log, clean dry run) and shows it; the floating pane runs it |
| `lua/clutch/pane.lua` | What both viewers share: the pane's terminal setup, cleaning, wrapping and coloring lines, keys, focus, and the screen that scrolls |
| `lua/clutch/manage/progress.lua` | The steps an operation reports while it runs (`Progress.emit`), printed as `> ` lines the run viewer turns into its status line |
| `lua/clutch/types.lua` | lua-language-server annotations for specs; never loaded at runtime |
| `meta/` | lua-language-server stubs for Rex's Lua API, never loaded at runtime: `rex_api.lua` is written by hand from the Lua reference, `rex_methods.lua` is generated |
| `tools/` | `update-rex-meta.sh` and `rex_meta.lua`, which generate `meta/rex_methods.lua` from `rex api list --json` |
| `tests/` | Test suites (see below) |
| `examples/` | Example plugins and spec files; tests load some of them |

## Rules that are easy to break

- Plugin names are validated in `core/spec.lua` (`validate_name`). Never build a path under the plugin root from anything else.
- Entries in the plugin root that start with `.` (`.oplock`, `.staging-*`, `.old-clutch.rex-*`, and the old `.lock*` directories the sweep removes) belong to clutch.rex. `update_state` skips them; keep it that way. Never delete or rename `.oplock`: it is a `flock` file, and replacing it would let two processes hold the lock.
- Installs clone into a `.staging-*` directory and are moved into place only after checkout and signature checks pass. Don't check out or build in the final directory before that move. The move (`promote`) goes through `Fs.rename_noreplace`, which never replaces or deletes an existing destination; don't swap it for `os.rename` or remove the destination first.
- Public operations that change the plugin root go through `Oplock.with_lock` (see the bottom of `manage/init.lua`). New ones should too. A new destructive step inside an operation (removing, moving, or rewriting a checkout, or a file other processes read) calls `Oplock.ensure()` first, so an operation that lost the lock stops before it (docs/decisions.md 25).
- Spec fields: when you add one, add it to `SCALAR_FIELDS` or `SPEC_FIELDS` (and `FIELD_TYPES`) in `core/spec.lua`, to `lua/clutch/types.lua`, and to the Fields table in the README. Otherwise users get "unknown field" warnings for it.
- `clutch.lua` files inside plugins run in a sandbox with an allowlist (`PKG_ALLOWED_FIELDS`). Don't widen it without a reason.
- Every git command must go through `git.lua`, which adds the hardening flags and `core.autocrlf=false` (docs/decisions.md 26).
- Code that depends on the operating system asks `core/platform.lua`: `home()` for the home directory and `is_abs()` for an absolute path. Don't read `HOME` or test a path for a leading `/` anywhere else: Windows has `USERPROFILE` and drive letters. `bootstrap.lua` is the exception, since it runs before the library can be loaded.
- clutch.rex's own entry (`Config.me_plugin`) is never in `Config.plugins`, so it is never loaded, installed, or cleaned. Operations that should include it (update, check, restore, verify, status, health, log, `Lock.update`) add it explicitly, last, and only change it when `Me.manageable` says so.
- clutch.rex never checks out over its own running checkout. Updates and restores stage the new version in a `.staging-*` clone, then swap directories with `Fs.swap_dir` (old one aside to `.old-clutch.rex-*`, new one in, old one removed), passing `Oplock.ensure` as its guard so each of those steps is fenced; `Me.recover`, run by the staging sweep at the start of install and update, renames the old one back if a run died between the renames. Keep it that way.
- A new module under `lua/clutch/` must be added to `Me.MODULES` in `manage/me.lua`, so `Me.preload()` loads it before the swap; `tests/self_update_spec.lua` fails until it is.
- Code that runs a plugin's `build` goes through `run_build` in `manage/init.lua`, which records the result in `builds.json`. A build that isn't recorded leaves the plugin held back or wrongly marked as built.
- An action that starts a background run passes its `ctx` to `Job.start` (`{ ctx = ctx }`), and so does every picker in `ui.lua` an action opens. `Job.start` asks `server.status` for this server's address unless `ctx.server` is set (or `at_load` is); then the run gets `$REX_SERVER` or the CLI's default (docs/decisions.md 3). Without the context it can't tell a session on another server, and the call blocks or returns that machine's address. `tests/job_server_spec.lua` checks each action and picker; add a new one there.
- The same context goes to whatever opens the floating pane (`UI.show_started`, `UI.show_job`, `UI.report`, down to `UI.open_run` and `UI.open_report`). With `ctx.server` set no pane opens and the pickers answer: `rex.session.new_layer` would open it in the session, on the other server's machine, while the viewer's command, the run's files, and this server's actions are here.
- A slow step of an operation (a clone, fetch, checkout, build, or removal) calls `Progress.emit(verb, what)` just before it starts, so the run pane has something to show. A step line only says what started: the pane hides it behind its status line, so anything the user must read (a result, a failure) goes in the operation's summary, never through `Progress.emit`. Summary lines never start with `> ` (`Progress.PREFIX`).
- The run viewer (`clutch.watch`) only reads a run's files. Nothing in an operation may wait for it, write to it, or behave differently because it is open: runs start at config load and from terminals with no pane at all, and closing the pane must never stop a run.
- The viewers (`clutch.watch`, `clutch.report`) print text that plugins control (commit subjects, git's messages, error text) into a terminal. Everything they show goes through `Pane.clean`, which drops control characters (C0, DEL, and C1) and bytes that aren't well-formed UTF-8 (`Pane.layout` and `Pane.view` do it for a report's lines); keep it that way.
- A report's action (`clutch_status`, `clutch_health`, `clutch_verify`, `clutch_profile`, `clutch_log`, `clutch_clean dry_run=true`) opens the pane only for the palette or a key (`UI.is_interactive`) and answers every other caller with its data. The report viewer is such a caller: it asks the action from its pane (`rex.invoke`, where `ctx.origin` is `api`). An action that opened the pane for every caller would open panes without end.
- A new report goes in `Report.REPORTS` (its action, the arguments it passes, how the answer becomes lines) and gets a picker fallback in `UI.report`, for `ui.pane = false`.
- A picker is for choosing; what there is to read goes in a report. Don't add rows to a picker that only say something (a path, an error, a state): they are cut off and can't be copied. A row's `icon` is one of the 16 names Rex documents (`document`, `folder`, `branch`, `terminal`, `code`, `server`, `database`, `package`, `globe`, `link`, `person`, `tag`, `clock`, `star`, `gear`, `plus`); any other gets no icon and a warning.
- Per-plugin work at config load should read files rather than start processes, since every process counts against the 5-second limit. `Git.head_commit` reads the checked-out commit straight from `.git` for that reason; `Git.info` runs git twice.

## Tests

```sh
tests/run.sh rex && tests/run.sh luajit && tests/run.sh lua5.4   # every tests/*_spec.lua
tests/run.sh rex tests/update_spec.lua                           # one file
tests/run.sh -j 1 luajit                                         # one file at a time, in order
luajit tests/bootstrap_spec.lua                                  # the bootstrap, standalone Lua only
python3 tests/ci/test-runner.py                                   # the runner: closed-pipe cleanup (with Rex, scratch server shutdown); each file runs once
python3 tests/ci/test-meta-cleanup.py                             # type generator cleanup when its log pipe closes
python3 tests/ci/test-rex-types.py                                # expected LuaLS diagnostics for the Rex API examples
```

`tests/run.sh` runs every `tests/*_spec.lua` except the bootstrap (or the files you name) and lists the ones that failed at the end; CI runs the same three commands, each in a job of its own. It runs several files at a time: as many as the machine has CPUs, up to 8, or the number given with `-j N` or `CLUTCH_TEST_JOBS`. Each file's output is printed in one piece when the file finishes; with `-j 1` files run in order and print as they go. With more than one job each file runs in a session of its own, without a terminal, so that stopping the runner (Ctrl-C, `kill`) stops every running file together with the commands it started; a process that a test moves to another session is not stopped. Files must not share state for this to work: each builds its fixtures in a temp directory of its own (`tests/helpers/build.lua`), and a test that needs a Rex server other than the runner's scratch one starts its own with `tests/helpers/server.lua` (under a standalone interpreter; inside Rex such a test is skipped). The bootstrap runs only under a standalone interpreter (CI runs it on its own, with LuaJIT and Lua 5.4) and refuses to run inside Rex: its own work (fixture repos, clones, waiting for the reload) is orchestration, and the config loads it starts with `rex config check` are what Rex's 5-second limit applies to. Under Rex's GopherLua a test file runs in one of two ways:

- **Config load** (`rex config check`): files whose header has the line `-- clutch-test: config-load`. These test what happens while Rex loads a config and guard its 5-second limit: `strict_load`, `strict_read`, `strict_read_lazy`, `build_load`, `script_spec` (`install.missing`), and `clutch_spec` (spec parsing, the loader, and handlers, which all run at config load). Anything that depends on `Loader.in_config_load()` seeing the test file as the config chunk belongs here; in a `rex do` file, nothing counts as the config load.
- **`rex do` script**: every other file, which is all the management work (git, install, update, restore, build, locks, shell hooks, self-update, jobs). That is how this code runs for real: `bin/clutch.lua` runs detached under `rex do`. The runner starts one scratch Rex server (temp socket, state, HOME, and XDG dirs), runs each file with `rex do` against it, and stops it. The script environment is the same as a config load's (Lua 5.1, `rex.exec`, no `io.popen` or `os.execute`), with no time limit; the script runs in the `rex` CLI process with the caller's environment, and its `rex.call` goes to the scratch server. The runner points `REX_SERVER` at that server and unsets `REX_BLOCK`, `REX_SESSION`, `REX_CLIENT`, and `REX_CONFIG`, so neither a test nor the runner ever reaches the Rex server you are working in.

A new test file goes in the `rex do` group unless it tests config-load behavior; then add the marker line. Only config-load files have a time budget: each must finish in 2 seconds or less on a dev Mac. Rex stops a config load after 5 seconds, and the macOS CI runner is about 2x slower (up to 2.5x), so 2 seconds locally is already 4 to 5 seconds there. `tests/run.sh rex` prints each file's time, and runs the config-load files one at a time before the rest, so no other test file loads the machine while Rex times them (running another runtime's suite at the same time does, and can push them past the budget). When a config-load file gets close, split its independent tests into a new `*_spec.lua` (shared setup goes in `tests/helpers/`), or run slow tests only outside Rex (`type(rex) ~= "table"`). Files in the `rex do` group have no time limit, so they are laid out one file per topic rather than by size; keep each under about 15 seconds locally (under any runtime, measured with `-j 1`: a file takes longer while others run beside it) so a failed file is quick to rerun, and keep the whole suite quick. The one exception is `tests/action_timeout_spec.lua`, which runs a real Rex action past the 30-second action limit (about 30 seconds); it runs only under LuaJIT, against a scratch server of its own, and skips under Lua 5.4 and Rex (or with `CLUTCH_TEST_NO_SERVER=1`). Fixture git goes through `tests/helpers/git.lua`, which isolates git from your own config. A test's temp directory comes from `tests/helpers/tmp.lua` (`root(label)`), never a literal `/tmp`: git and Lua read `/tmp` as different directories on Windows. Tests build local `file://` repos in a temp directory and never touch `~/.local/share/rex`. Add a test with each behavior change, and run all three runtimes before committing.

## Conventions

- Commits and PR titles use Conventional Commits without a scope: `feat: ...`, `fix: ...`, `chore: ...`.
- Lua is formatted with StyLua and linted with Luacheck (`stylua.toml`, `.luacheckrc`). Run `stylua .` and `luacheck .` before committing; CI fails on a formatting difference or a warning. Silence a warning inline (`-- luacheck: ignore NNN`) only where the code is right as written, and say why in a comment.
- Lua is type-checked with lua-language-server (`.luarc.json`). Run `lua-language-server --check . --checklevel=Warning` before committing; CI fails on any finding. Fix a finding by making the annotation true (`---@param`, `---@return`, `---@class`); where the code is right and the checker can't follow it, use `---@cast` or `---@diagnostic disable-next-line: <code>` with a comment saying why, never a file-wide `---@diagnostic disable`.
- Don't edit `meta/rex_methods.lua`: run `tools/update-rex-meta.sh` after a Rex update. A Rex function that isn't a `rex.session` or `rex.client` method goes in `meta/rex_api.lua` by hand, from the Lua reference.
- Keep docs in step with code: user-visible behavior goes in the README, plugin-author behavior in `docs/writing-plugins.md`.
- Record design decisions and the limitations they accept in [docs/decisions.md](docs/decisions.md). A change that makes such a decision adds an entry; one that reverses it or hits its "Revisit if" trigger updates the existing entry.
