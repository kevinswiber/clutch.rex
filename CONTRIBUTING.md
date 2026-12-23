# Contributing to clutch.rex

If you want to build a plugin, start with the [plugin authoring guide](docs/writing-plugins.md).
For changes to the manager itself, see [AGENTS.md](AGENTS.md) for the code layout,
runtime constraints and conventions. The [decision log](docs/decisions.md) explains
why the project works this way.
For work on the plugin API, see the [design exploration for plugins that span hosts](docs/plugin-api.md).

## Reporting a problem

[Open an issue](https://github.com/kevinswiber/clutch.rex/issues) with your OS, Rex
version, a small config that reproduces the problem, and what you expected to happen.
Include the relevant lines from **Plugins: Health Check** or **Plugins: Last Background
Run**. Remove credentials, private URLs and any sensitive paths from configs and logs.

## Running a local checkout

Clone the repository, then set `REX_CLUTCH_PATH` to its absolute path in the
environment that starts Rex. The [README bootstrap](README.md#installation)
will use that checkout. Update it with Git. Keep your work outside the managed
plugin directory so a self-update cannot replace it.

For a checkout in `~/projects/clutch.rex` on macOS or Linux, you can also use
this block in place of the bootstrap in `init.lua`.

```lua
local clutchpath = os.getenv("REX_CLUTCH_PATH") or (assert(os.getenv("HOME")) .. "/projects/clutch.rex")
package.path = clutchpath .. "/lua/?.lua;" .. clutchpath .. "/lua/?/init.lua;" .. package.path
require("clutch").setup({ { import = "plugins" } })
```

## Running tests

### Windows

Run `python tests/run-windows.py` with Python 3.9 or newer, Git for Windows
and `rex.exe` on PATH. Use `--list` to see the Windows CI selection, or name files to run them
individually, for example `python tests/run-windows.py tests/win_fs_spec.lua`.
The default is serial. Use `python tests/run-windows.py -j 3` to match CI.
Config checks, promotion and the Windows bootstrap run alone first. Up to three workers
run the other scripts, each with a private Rex server, named pipe and scratch directory.
On failure the runner prints the directory containing the logs and fixtures. Tests use the tools
bundled with Git for Windows. `win_bootstrap_spec.lua` exercises the Windows guide against a local Git repository
and the private server. The Windows suite leaves out the Unix bootstrap and action timeout tests
and the Unix-specific mkdir and lock handshake tests.

### macOS and Linux

Put `rex` and `luajit` on your PATH. Run a focused
test first, then both suites before committing. Run the suites one at a time
so that other test processes don't compete with Rex's config load time limit.

```sh
# One file
tests/run.sh rex "$PWD/tests/update_spec.lua"
tests/run.sh luajit "$PWD/tests/win_spec.lua"

# Both runtimes
tests/run.sh rex && tests/run.sh luajit

# The README bootstrap has its own test
env CLUTCH_BOOTSTRAP_REQUIRE_REX=1 luajit tests/bootstrap_spec.lua
```

Use absolute paths for individual tests to match the full runner. For example,
the Windows pane test expects the manager's checkout to have an absolute path
when it builds the log viewer command.

By default each suite runs several files in parallel. Use `tests/run.sh -j 1 luajit`
to run one file at a time in order.

With Docker running, use `sh tests/ci/test-alpine.sh` from the repository root
to run the Alpine CI job locally. It runs ten specs as an unprivileged user under
LuaJIT, with BusyBox's `test` in `/usr/bin` only. They cover tool
discovery, exclusive directory creation, background jobs, locking, plugin name
case, checkout promotion, shell hooks, updates, and the README bootstrap with
the Lua shim. The job then installs the checksum-verified musl build of Rex,
runs the full Rex suite, and repeats the bootstrap
with real Rex required.

| To test | Where to look |
| --- | --- |
| First install | [bootstrap_spec.lua](tests/bootstrap_spec.lua) exercises the README snippet against a local clone with a temporary home directory. It runs under a standalone interpreter and tests both Rex config loads and a Lua shim. |
| Config loads and actions | [Runner notes](AGENTS.md#tests) explain which files run as a config load and which use `rex do` against a scratch server. |
| Script reloads | [script_spec.lua](tests/script_spec.lua) and [script_reload_spec.lua](tests/script_reload_spec.lua) cover the CLI and a failed reload. |
| Self-updates | [self_update_spec.lua](tests/self_update_spec.lua) and the other `self_update_*` tests use a disposable checkout. |
| Update previews | [preview_spec.lua](tests/preview_spec.lua) compares local Git commits. [preview_target_spec.lua](tests/preview_target_spec.lua) checks source selection and agreement with Update. [branch_selector_spec.lua](tests/branch_selector_spec.lua) covers custom fetch mappings and inferred branches. [source_mapping_spec.lua](tests/source_mapping_spec.lua) checks tracking refs across repository moves. [tracking_conflict_spec.lua](tests/tracking_conflict_spec.lua) covers conflicting paths and safe pruning before a source switch. [dangling_ref_spec.lua](tests/dangling_ref_spec.lua) checks symbolic refs that Git omits when their targets disappear. [ref_alias_spec.lua](tests/ref_alias_spec.lua) checks tag and tracking names that share a path on some filesystems. [commit_selector_spec.lua](tests/commit_selector_spec.lua) checks ambiguous IDs and collisions with tags. [update_source_spec.lua](tests/update_source_spec.lua) exercises partial clones and source changes. [source_checkout_spec.lua](tests/source_checkout_spec.lua) checks linked worktrees and pins across checkout failures. [source_recovery_spec.lua](tests/source_recovery_spec.lua) checks Clean and Restore after a source rollback. [update_transfer_spec.lua](tests/update_transfer_spec.lua) covers missing files after a repository moves. [job_server_spec.lua](tests/job_server_spec.lua) checks named jobs through Rex. [preview_script_spec.lua](tests/preview_script_spec.lua) checks what a job saves. [capture_spec.lua](tests/capture_spec.lua) checks byte limits and command failures. |
| Answers from Rex or the system | [rex_fs_spec.lua](tests/rex_fs_spec.lua) compares `rex.fs` with `test` and `find` on a tree of links, odd names and closed directories. It needs a Rex that has `rex.fs`. [process_which_spec.lua](tests/process_which_spec.lua) covers the system's own tools, and [fs_mkdir_spec.lua](tests/fs_mkdir_spec.lua) races for a directory, with the system's `mkdir` and with Rex's. |
| Plugin trust | [trust_spec.lua](tests/trust_spec.lua) covers metadata, shell loaders and locking. The `strict_metadata*`, `strict_load*` and `strict_read*` tests cover metadata, loading and later module reads. [strict_together_spec.lua](tests/strict_together_spec.lua) covers a check whose Git commands run at the same time. [revision_recheck_spec.lua](tests/revision_recheck_spec.lua) covers edits made by `cond` and `init` during a config load. [checkout_timing_spec.lua](tests/checkout_timing_spec.lua) checks the time Profile and Health report for overlapping and refused checks. `metadata_preservation_spec.lua` covers Clean and pins in management runs. `explicit_*` covers the opt-in policy and migration. `manifest*` covers bounded JSON, selection, cleanup and verified reads. `config_hash_spec.lua` checks JSON bindings with a scratch server. |

## Formatting, linting, and types

CI checks formatting with [StyLua](https://github.com/JohnnyMorganz/StyLua),
lints with [Luacheck](https://github.com/lunarmodules/luacheck), and checks
types with [lua-language-server](https://github.com/LuaLS/lua-language-server).

```sh
stylua .     # use stylua --check . for a read-only check
luacheck .
lua-language-server --check . --checklevel=Warning
python3 tests/ci/test-rex-types.py  # check which example calls LuaLS accepts and rejects
```

The type checker reads Rex's Lua API from stubs in `meta/`. Rex never loads
these files at runtime. Update `meta/rex_api.lua` by hand from the
[Lua reference](https://www.superlogical.com/rex/docs/reference/lua).
After a Rex update, regenerate `meta/rex_methods.lua` using the `rex` on your `PATH`.
It has the types of the session and client methods, `rex.call`, and the methods of blocks.

```sh
tools/update-rex-meta.sh
```

The script starts a scratch Rex server, reads `rex api list --json` from it, and stops it. Your running server stays separate.

It then compares `meta/rex_api.lua` with that Rex and lists each function or option
that only one of them has. Fix the stubs and run it again until they match. The Lua
reference can be behind a snapshot, so the list may name things it doesn't describe.

The check can't see positional arguments, results, callback arguments or
descriptions, so take those from the reference or try the function. It can also miss
a new option or a new method of a handle: it finds both by trying the names in the Rex
binary, and a few aren't stored there as separate words.

For those, the script also updates `meta/rex_api_strings.txt`, which lists the names that each
function of the Lua API uses, and prints what each function gained or lost since the last
update. A gain says where to look, not what changed: try the function in Rex before you change
the stubs. This part reads only Rex for macOS on Apple silicon; with any other Rex the file
stays as it was.

## Pull requests

- Add a test for each behavior change. Update the [README](README.md) for user-facing
  changes and the [plugin authoring guide](docs/writing-plugins.md) for plugin authors.
- Sign your commits. Use scope-free Conventional Commits for commit subjects and PR
  titles, for example `fix: handle empty plugin lists`.
- Describe the change, how to try it, and which checks you ran.
