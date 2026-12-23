# Native helper

clutch.rex is plain Lua. Rex 1.0's Lua can open files and run programs, and
that's all it can do with the system it runs on, so anything else (listing a
directory, creating one exclusively, hashing a file) starts `find`, `mkdir`,
`shasum` or a `cmd` line. Rex 1.1 can also say what is at a path and what is in
a directory, and create a directory exclusively (`rex.fs`). On macOS and Linux
clutch.rex asks it first, with or without a helper
([why only that](decisions.md#50-ask-rexfs-what-is-there-and-create-one-directory-with-it)).

A **native helper** is one optional program that answers those questions from
the operating system instead. clutch.rex starts it once per config load, action
or background run and asks it everything over a pipe. Nothing depends on it:
without a helper, or with one that doesn't work, clutch.rex does what it has
always done.

## Turn it on

[native.rex](https://github.com/kevinswiber/native.rex) is a helper written in
Go. It builds from source, so you need Go 1.25 or newer where Rex runs.

```lua
require("clutch").setup({
  native = true,
  spec = {
    { "kevinswiber/native.rex", build = "go run ./cmd/install", lazy = true },
    -- your plugins
  },
})
```

Run **Plugins: Sync**. The build puts the program in
`clutch-native/v1/clutch-native` (`clutch-native.exe` on Windows) beside the
plugin root, outside the checkout, so an update never replaces a file that is
running. clutch.rex uses it from the next config load on.

| `native` | What happens |
| --- | --- |
| `false` (default) | Pure Lua. |
| `true` | The helper at `clutch-native/v1/` beside the plugin root, when there is one. |
| `"/path/to/helper"` | That program. The path must be absolute or start with `~/`. |

`REX_CLUTCH_NATIVE=0` in the environment turns the helper off, and an absolute
path there picks one, whatever the config says. **Plugins: Health** says which
helper is in use, or why there is none.

Any executable that speaks the protocol below works. It runs with your
account's rights, like `git` does, and `strict_lockfile` doesn't cover it.

## What it changes

| clutch.rex needs | Without a helper | With one |
| --- | --- | --- |
| What is at a path (macOS, Linux), when Rex can't say | one `test` each | `fs.stat` |
| A directory's entries, when Rex can't say | one `test` and up to four `find`, or one `cmd` line | `fs.list` |
| A directory only one caller creates, when Rex can't | `mkdir`, GNU `mkdir` or perl | `fs.mkdir` |
| A move that never replaces anything | `mkdir`, rename, `rmdir`, rename | `fs.rename`, one atomic step |
| Removing a tree | `rm -rf` or `rmdir /s` | `fs.remove` |
| A SHA-256 | `shasum`, `sha256sum` or `certutil` | `hash.sha256` |
| The operation lock | `flock`, `lockf`, perl or `cmd` | `lock` |
| Whether a run's process is alive | `sh` and `ps`, or Windows PowerShell | `proc.alive` |
| A background run on Windows | `cmd`, in a visible console on [some Rex builds](windows.md#console-windows) | `run`, with no console |
| `git` or `rex` started by the server on Windows | started directly: on [some Rex builds](#exec----program-arg) a console window each, and a timeout that ends only that program | `exec`: no console, and a timeout also ends what the program started |

A [job launcher](writing-plugins.md#detached-job-launchers) that a plugin registers, such as
windowless.rex, comes before `run`. With a helper you don't need one.

Work that costs no process today (reading and writing files, plain renames,
looking at a path on Windows) stays in Lua.

## The protocol

A helper has four modes. clutch.rex picks one with the first argument.

### `serve`

Reads requests on standard input and answers each one, in order, on standard
output, until standard input ends.

A **message** is its body's length in bytes, in decimal, a newline, and the
body. A body is a list of **fields**, each its length in bytes, in decimal, a
colon, and its bytes. Fields hold any bytes, so a file name with a newline or
one that isn't UTF-8 arrives as it is. On Windows paths are UTF-8, with either
slash, and a path with a name that ends in a dot or a space is `invalid`:
Windows would take it for another name.

```text
37\n7:fs.list15:/srv/my plugins8:nofollow
```

A request's body is at most 64 MiB. A longer one, a length that isn't a number,
or input that ends inside a message ends the helper with a nonzero status,
because it can't tell where the next message starts. A body that isn't a list of
fields only gets `invalid`.

A request is an operation's name and its arguments. An answer is `ok` and the
results, or `error`, a code and a message for people:

```text
error  not_found  lstat /srv/x: no such file or directory
```

| Code | Meaning |
| --- | --- |
| `not_found` | Nothing at the path, or its parent is missing. |
| `exists` | The name is taken, by anything, a dangling link included. |
| `permission` | Access denied. |
| `busy` | Another program has it open (Windows). |
| `not_dir`, `is_dir` | It isn't a directory, or is one. |
| `not_empty` | The directory holds something. |
| `unsupported` | The helper, the system or the filesystem can't do this as promised. **Nothing was changed**, so clutch.rex does it in Lua. An operation that may stop halfway (`fs.remove`, `fs.rmdir`, `fs.mkdirs`) never answers this. |
| `invalid` | The request makes no sense: a wrong argument, or a path the operation refuses. |
| `other` | Anything else. |

The first request is `hello` with the protocol's version, `1`. The answer is
`ok`, `clutch-native`, `1`, the helper's own version, and then the name of
every operation it has, with `lock`, `run` and `exec` for those modes. clutch.rex uses
Lua for whatever isn't named, so a helper may have only some of them, and an
older helper keeps working when clutch.rex learns a new one. An operation the
helper doesn't have gets `unsupported`, and so does a `hello` with a version it
doesn't speak.

| Request | Answer after `ok` |
| --- | --- |
| `fs.stat PATH follow\|nofollow` | Type, size in bytes, modification time in seconds. A type is `file`, `directory`, `link` (symbolic links and Windows junctions) or `other`. |
| `fs.list DIR follow\|nofollow` | Three fields per entry, in any order: name, type, and for a link what it leads to (a type, `missing`, or `unknown`), else empty. Hidden entries are included, `.` and `..` aren't. It never answers with part of a directory. With `nofollow` a `DIR` that is itself a link gets `not_dir`. |
| `fs.mkdir PATH` | Nothing. Creates one directory. Of several callers at once, exactly one gets `ok` and the rest `exists`. |
| `fs.mkdirs PATH` | Nothing. Creates the directory and its parents. `ok` when it is already there. |
| `fs.rmdir PATH` | Nothing. Removes an empty directory, never a link to one (`not_dir`). |
| `fs.remove PATH` | Nothing. Removes a file, a link or a whole tree. Never goes through a link or junction, at the path or inside it. Like `rm -rf`, it removes everything it can and then answers with the first error. `ok` when nothing is there. Refuses (`invalid`) an empty path, a root, a path that ends in `.` or `..`, and on Windows one that depends on a drive's current directory (`C:x`). clutch.rex itself refuses more, such as the home directory, before it asks. |
| `fs.rename FROM TO noreplace` | Nothing. Moves in one atomic step and answers `exists` when `TO` is taken. `unsupported` where the filesystem can't promise that. |
| `fs.link FROM TO` | Nothing. Makes `TO` a hard link to the file `FROM`. `exists` when `TO` is taken. |
| `hash.sha256 BYTES` | The digest of these bytes, 64 lowercase hex digits. It takes no path: what is hashed is then exactly what clutch.rex read and showed. |
| `proc.which PATH...` | The first path that is a file this user can run, or one empty field. One that names nothing is passed over, not an error. |
| `proc.parent` | The process ID of the program that started the helper. |
| `proc.alive PID` | `alive`, `dead` or `unknown`. `dead` only on positive evidence. |
| `lock.held PATH` | `yes` or `no`, without creating, changing or keeping anything. `no` when there is no file. A helper with `lock` needs this too, or clutch.rex doesn't use its lock. |

### `lock PATH ID`

Takes the operation lock on `PATH`, creating the file if needed, and holds it
until standard input ends.

Prints one line: `ok PID` once it holds the lock, `busy` (exit status 75) when
another program does, or `error MESSAGE` (exit status 2). A probe holds the lock
for an instant, so it tries five times, 10 ms apart, before it says `busy`.
Holding it, and before it prints `ok`, it replaces the file's content with
`ID PID` and a newline. It never removes or replaces the file itself.

A `PATH` that isn't a regular file, a link included, is an error. An error is
final: only a helper that doesn't start, or says nothing of the above, leaves the
lock to the tools clutch.rex uses without one.

The lock must exclude the ones clutch.rex takes without a helper: `flock(2)`
(exclusive, on the whole file) on macOS and Linux. On Windows it is the file
held open for writing, sharing only reads.

### `run [--delay-ms N] -- PROGRAM [ARG...]`

Waits `N` milliseconds, runs the program without a console window, and exits
with its status. clutch.rex starts it detached. Standard input is empty. The
environment names the files it keeps, all of them plain paths:

| Variable | What goes there |
| --- | --- |
| `CLUTCH_JOB_LOG` | The program's output, both streams. Emptied first. Discarded when unset. |
| `CLUTCH_JOB_PID` | The program's process ID, once it started. |
| `CLUTCH_JOB_EXIT` | Its exit status, once it ended; 128 plus the signal's number when a signal ended it. |

When the program can't be started, the reason goes to the log, and 127 to
`CLUTCH_JOB_EXIT` and the exit status. For a command line `run` can't read that
is 2. The program gets the environment unchanged, these three included, so
whatever starts another `run` from inside one has to clear them.

### `exec -- PROGRAM [ARG...]`

Runs the program without a console window and exits with its status. The program gets the
helper's own standard streams, directory and environment, and the helper writes nothing
unless the program can't be started: then the reason goes to standard error and the exit
status is 127. For a command line `exec` can't read that is 2.

Killing the helper, after a timeout say, ends the program. On Windows it also ends
everything the program started. Elsewhere that is no different from starting the program
directly. What the program leaves running when it ends by itself stays.

clutch.rex uses this on Windows for what it waits for in a Rex server, which has no console.
Rex builds with [the console window fix](windows.md#console-windows) don't need it to hide
windows, but clutch.rex can't tell them apart and uses it on every build (decision 41).
It is also what ends a program's children when a timeout ends the program. Rex 1.0.1 and
1.1.0-preview.1 end only the program, and while a child holds the program's output, the call
doesn't return at its timeout. Server 1.1.0-preview.2 fixes that, on Windows too. clutch.rex can
stop using `exec` once every Windows build it supports has both fixes, the server that Rex for
Windows bundles included.
A program started by `rex do` shares that command's console, and clutch.rex starts it without
`exec`.

[Operations guide](operations.md) · [Back to the README](../README.md)
