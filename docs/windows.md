# Install clutch.rex with Rex on Windows

Install [Rex](https://www.superlogical.com/rex/docs) and [Git for Windows](https://git-scm.com/download/win). Open PowerShell and
run `rex version` and `git --version` to check that both commands are on your PATH.
If you installed Git while Rex was running, restart Rex so its server sees the new PATH.

Run `rex config check` in a local Rex pane. Look for `path:` and `exists:`
before editing anything. The default is `%APPDATA%\rex\init.lua`.
`REX_CONFIG` selects a different file. If your server starts with `--config PATH`,
run `rex config check PATH` to check that file. Put the `plugins` folder in
Clutch's [config directory](#files-and-builds), usually beside the config file.

## Automatic install

Create the `plugins` folder and add this to your Rex config file. Keep your existing
config and use only one call to `setup`. On first load, Windows PowerShell clones clutch.rex
in the background and asks Rex to reload. Later loads use the installed copy.

```lua
local data = os.getenv("XDG_DATA_HOME")
if not data or data == "" then data = assert(os.getenv("LOCALAPPDATA")) end
local path = os.getenv("REX_CLUTCH_PATH")
local managed = not path or path == ""
if managed then path = data .. "/rex/clutch/clutch.rex" end
path = path:gsub("\\", "/")
local f = io.open(path .. "/lua/clutch/init.lua", "r")
if f then
  f:close()
  package.path = path .. "/lua/?.lua;" .. path .. "/lua/?/init.lua;" .. package.path
  require("clutch").setup({ { import = "plugins" } })
elseif managed then
  local ps = assert(os.getenv("SystemRoot")) .. "/System32/WindowsPowerShell/v1.0/powershell.exe"
  assert(rex.exec.start({ ps, "-NoProfile", "-NonInteractive", "-Command", [[
    $ErrorActionPreference = 'Stop'
    $step = 'check destination'
    function Write-Log($message) {
      $state = $env:LOCALAPPDATA + '\rex\state\clutch'
      if ($env:XDG_STATE_HOME) { $state = $env:XDG_STATE_HOME + '\rex\clutch' }
      [IO.Directory]::CreateDirectory($state) | Out-Null
      [IO.File]::AppendAllText($state + '\bootstrap.log', (Get-Date -Format s) + ' ' + $message + [Environment]::NewLine)
    }
    trap { Write-Log ('failed to ' + $step); exit 1 }
    function Check-Winner {
      if ([IO.File]::Exists($dest + '/lua/clutch/init.lua')) {
        Write-Log 'another install won'
        exit 0
      }
    }
    $dest = $env:CLUTCH_DEST
    if (Test-Path -LiteralPath $dest) { Check-Winner; throw 'already exists' }
    $step = 'clone clutch.rex'
    $stage = [IO.Path]::Combine([IO.Path]::GetDirectoryName($dest), '.bootstrap-' + [guid]::NewGuid())
    git.exe -c core.hooksPath=NUL -c core.fsmonitor=false -c protocol.ext.allow=never -c core.autocrlf=false clone --filter=blob:none -- https://github.com/kevinswiber/clutch.rex.git $stage
    if ($LASTEXITCODE -ne 0) { throw 'clone failed' }
    $step = 'publish checkout'
    try { [IO.Directory]::Move($stage, $dest) }
    catch {
      # Git for Windows marks pack files read-only.
      $pack = $stage + '\.git\objects\pack'
      if ([IO.Directory]::Exists($pack)) {
        foreach ($file in [IO.DirectoryInfo]::new($pack).GetFiles()) { $file.IsReadOnly = $false }
      }
      [IO.Directory]::Delete($stage, $true)
      Check-Winner
      throw
    }
    $step = 'reload Rex'
    $cli = 'rex.exe'
    foreach ($dir in $env:REX_BIN_DIR, ($env:ProgramFiles + '\Rex Server')) {
      if ($dir -and (Test-Path -LiteralPath ($dir + '\rex.exe') -PathType Leaf)) {
        $cli = $dir + '\rex.exe'
        break
      }
    }
    & $cli --autostart=false config reload
    if ($LASTEXITCODE -ne 0) { throw 'reload failed' }
  ]] }, { detach = true, stdout = false, stderr = false,
    env = { CLUTCH_DEST = path, GIT_TERMINAL_PROMPT = "0" } }))
else
  error("Check REX_CLUTCH_PATH: " .. path)
end
```

Save a plugin spec as `plugins\session-names.lua` beside your config, for example

```lua
return { "kevinswiber/session-names.rex", opts = {} }
```

Run `rex config reload` or start Rex. Once **Plugins: Install** appears in the Command Palette,
run it to install your plugins. Check **Plugins: Status** and commit `clutch-lock.json` alongside
your config to reproduce those versions. If a [console window](#console-windows)
opens during installation, leave it open until the run finishes.

The first load starts the clone even under `rex config check`. The automatic reload uses
`REX_SERVER` or the default server. For a custom listener, set `REX_SERVER` before starting Rex.
If the checkout exists but the actions haven't appeared, run `rex config reload` again.
If setup stalls, check `%LOCALAPPDATA%\rex\state\clutch\bootstrap.log` (or
`%XDG_STATE_HOME%\rex\clutch\bootstrap.log`). The detached script logs the time and
which step failed. `another install won` means a concurrent install put the checkout
in place first. If the clone failed, try the manual clone below to see Git's error.
In Constrained Language Mode the script stops before it can write the log. Use the manual
install there.
An interrupted clone can leave a `.bootstrap-*` directory beside the checkout.
The bootstrap leaves any existing destination alone.

## Manual install

If Windows PowerShell is restricted or you prefer to clone by hand, use these steps instead.
If you already added the automatic bootstrap, keep it and skip step 2.

1. Clone the plugin manager once. These commands use the default Windows folders.

   ```powershell
   $config = Join-Path $env:APPDATA 'rex'
   $plugins = Join-Path $config 'plugins'
   $clutch = Join-Path $env:LOCALAPPDATA 'rex\clutch\clutch.rex'
   New-Item -ItemType Directory -Force -Path $plugins | Out-Null
   git clone --filter=blob:none https://github.com/kevinswiber/clutch.rex.git $clutch
   ```

2. Open `$config\init.lua` or create it if missing. Append this to your existing config.
   If you already call `require("clutch").setup`, keep a single setup call.

   ```lua
   local data = os.getenv("XDG_DATA_HOME")
   if not data or data == "" then data = assert(os.getenv("LOCALAPPDATA")) end
   local path = os.getenv("REX_CLUTCH_PATH")
   if not path or path == "" then path = data .. "/rex/clutch/clutch.rex" end
   path = path:gsub("\\", "/")
   package.path = path .. "/lua/?.lua;" .. path .. "/lua/?/init.lua;" .. package.path
   require("clutch").setup({ { import = "plugins" } })
   ```

3. Add a plugin. For example, save the following as `$plugins\session-names.lua`.

   ```lua
   return { "kevinswiber/session-names.rex", opts = {} }
   ```

4. Run `rex config check`. Check the reported config path and resolve any errors, then run
   `rex config reload`. In a local Rex session, open the Command Palette and choose
   **Plugins: Install**. When it finishes, **Plugins: Status** shows which plugins loaded.
   Commit `clutch-lock.json` alongside your config to reproduce those versions.

If you already have a development checkout, skip the clone and set `REX_CLUTCH_PATH` to the
checkout directory in the environment that starts Rex. Update that checkout with Git.
clutch.rex only updates its own [managed installation](operations.md#updating-clutchrex).

## Floating panes

Local background runs and reports open in floating panes by default. **Plugins: Manage…**
still uses pickers to choose an action. From a remote session, you
[choose the host](operations.md#choosing-a-host) unless you set `ui.host = "current"`
to use the focused session's server automatically. **This PC** opens a floating
pane in a reusable **Clutch · This PC** session. Press Enter to close a short
report. The Plugins tab stays open. Type `r` and press Enter to refresh it.
Set `ui.pane.cross_host = "picker"` to stay in the remote session when choosing
**This PC**. If Clutch can't open the viewer, it uses a picker. To always use pickers, pass
`{ ui = { pane = false } }` as the second argument to `setup`.

Long reports such as **Plugins: Health Check** start at the top. Windows reads a line at a time.
After resizing the pane, submit a command to redraw the report.

| Input | Result |
| --- | --- |
| Enter | Next page, or close on the last page |
| `b` then Enter | Previous page |
| `j` or `k` then Enter | Down or up one line |
| `g` or `G` then Enter | First or last page |
| `q` then Enter | Close the report |

In [a plugin revision review](operations.md#approving-plugin-revisions),
press Enter after each command. Use `a` to open the confirmation, then
type `approve` to grant approval. Use `s` to skip a review or `q` to close.
Enter alone never approves. When offered, use capital `B` to build the
approved checkout or `n` to review the next plugin. To return to a
remaining task, type its number and press Enter. Choose `r` for the
named review, `B` for the named build or `t` to return to the list.
Use `m` and `p` to change pages. Press Enter after each choice.

After a background run finishes, type `q` and press Enter to close the pane. Pressing
Enter while the run is working won't dismiss its result.

After two minutes with no new output or change of state, the viewer pauses. Press Enter
to resume following the log or type `q` and press Enter to close the pane. A quiet build
may still be working. Closing the pane leaves the run alone. **Plugins: Last Background
Run** reopens the log.

## Console windows

Snapshots 3365 and 3383 of Rex and Rex 1.1.0-preview.1 start console programs without a
window, so none of the windows below open there, with or without a native helper. Preview.3
and the snapshots we checked up to 3317 still open them, and so does Rex 1.0.1, the current
stable release. What this section says about hiding windows is for builds that open them.
What it says about [timeouts](#timeouts-and-the-helper) is for every build. `rex server status`
shows the version of the server your terminal uses. Rex for Windows can run another: version
0.1.1-preview.61 comes with server 1.1.0-preview.1.

**Plugins: Install**, **Plugins: Sync**, and other background operations can open
two console windows. The first may flash briefly while Clutch reserves a run
directory. The second belongs to `cmd.exe`, which waits for `rex do` to finish
and records its exit code. It can look idle because the worker sends its output
to the run log. **Leave that console open until the run finishes.** You can
close the [floating pane](#floating-panes) in Rex at any time.

To hide both, use a [native helper](native-helper.md): with `native = true`
clutch.rex reserves the directory and starts the run through it, and neither
opens a console. This covers automatic installation too. **Don't install windowless.rex
as well**: its launcher comes before the helper's, so background runs go through `cmd.exe`
again.

The helper also hides the windows that reports such as **Plugins: Status** and
**Plugins: Health Check** open, one for each Git command they run. This needs native.rex
0.2.0 or later. **Plugins: Health Check** shows the version in use.

Without a helper, you can hide only the second window. Install the optional
[windowless.rex](https://github.com/kevinswiber/windowless.rex) plugin and its
executable. The first window can still flash. Automatic installation of missing
plugins starts before startup plugins register their launchers, so it can still
show both windows.

**Plugins: Log** runs Git in the pane to avoid flashing a console window for each checkout.
If the pane can't find Git, a checkout path is relative, or the list is too long for the
launch command, the server reads the logs instead. Without a native helper, that fallback,
the picker and `rex do clutch_log` can still flash. When the pane runs Git, it shows any
checkout that failed alongside the history it could read.

### Timeouts and the helper

A native helper is still useful on builds that open no windows. This needs native.rex 0.2.0
or later too. When a command that the server waits for times out, such as Git behind
**Plugins: Status**, the helper also ends the programs that command started. Rex 1.0.1 and
1.1.0-preview.1 end only the command. While one of those programs keeps the command's output
open, the action can wait until Rex stops it after 30 seconds.

Server 1.1.0-preview.2 ends those programs itself, so there you don't need the helper for this.
Rex 1.0.1 and Rex for Windows 0.1.1-preview.61 don't have that fix. With a helper, clutch.rex
uses it on every build.

## Files and builds

| File or directory | Default location |
| --- | --- |
| Rex config | `%APPDATA%\rex\init.lua` |
| Plugin specs | `%APPDATA%\rex\plugins\` |
| Lockfile | `%APPDATA%\rex\clutch-lock.json` |
| Installed plugins | `%LOCALAPPDATA%\rex\clutch\<name>\` |
| Build records, approvals and job logs | `%LOCALAPPDATA%\rex\state\clutch\` |

`REX_CONFIG` selects a different config file. clutch.rex honors `XDG_CONFIG_HOME`, `XDG_DATA_HOME`
and `XDG_STATE_HOME` when set. Adjust the [manual install paths](#manual-install) accordingly. Use forward slashes
in Lua strings or escape each backslash as `\\`.

A string `build` runs in Git's `sh`, with Git's tools first on PATH. To run PowerShell 7
directly, use `build = { "pwsh", "-File", "build.ps1" }`.

Avoid Windows device names such as `nul`, `con`, `aux`, `prn`, `com1`–`com9` and `lpt1`–`lpt9`
even with an extension. Plugin names cannot end in a dot.

If Git checks out symlinks as plain files (`core.symlinks=false`), a forced update interrupted after adding a symlink can leave a plain file where recovery expects a link. Move the named file out of the checkout and retry the forced update.

A plugin root with a very long path or on a network share has [limits of its own](#long-paths-and-network-shares).

On Rex builds without [the fix](#console-windows), console programs may briefly open a window
when Rex launches them. The floating pane controls only the viewer.

The **Plugins: Last Background Run** pane checks the worker's process ID every five
seconds while following an unfinished run. If the process disappears during a reload,
the pane preserves the operation result and reports that the reload outcome is unknown.
The menu and `clutch_job` return the saved status without starting PowerShell. They can
still show a run as active after a crash that left no exit record.

A background run learns its process ID from the Rex server. If the server doesn't say, or
you started the run by hand, it asks Windows PowerShell and CIM, which can take a second or
more. The pane's checks use Windows PowerShell too. A [native helper](native-helper.md)
replaces both. If the process died before recording its ID, Windows reused the ID, or a
policy blocks the check, the viewer may be unable to confirm that it exited.
Check the run's `output.log` under
`%LOCALAPPDATA%\rex\state\clutch\jobs\runs\` for details.

## Long paths and network shares

Rex opens paths of any length. Git for Windows and the Windows commands that Clutch runs stop at
about 259 characters, so keep the plugin root short. The default one is.

**Files deep inside a plugin.** If a plugin has a file whose full path is longer than that, turn on
Git's long paths. You don't need to change Windows itself.

```powershell
git config --global core.longpaths true
```

Without the setting, Install fails with `Filename too long` and leaves nothing behind. If an
Update adds such a file, the Update fails, the lockfile keeps the old commit, and the plugin
doesn't load. Run **Plugins: Restore** first. It puts the old files back if Git had changed no
other tracked file and added none before it failed. Otherwise Restore stops and says why.
[Interrupted checkouts](operations.md#interrupted-checkouts) covers what to do then: save your
work and force the Restore, or move the file it names out of the checkout.

**A long plugin root.** The root and the plugin's name can have 158 characters together, or 187
with `core.longpaths`. Past that, Git can't clone. A root of 252 characters or more can't hold the
operation lock either when Windows' own long path setting (`LongPathsEnabled`) is off, so nothing
that changes plugins runs there.

**A plugin root on a network share.** Set `root` to the share with forward slashes, such as
`//server/share/clutch`. Git may refuse to read what it clones there, since it doesn't trust a
repository that isn't on a local drive. Then Install fails and names the setting that allows it.

```powershell
git config --global --add safe.directory '//server/share/clutch/*'
```

Copy the path from the error. Git compares it with the directory's real name, so another letter
case or a short name such as `PROGRA~1` doesn't match. The `/*` at the end needs Git 2.46 or later.
Only add a share where you trust everyone who can write to it, since Git runs with the
configuration it finds in a checkout.

If the share can't be reached, Clutch says that it couldn't take the operation lock and why. It
changes nothing, and your pins stay.

This was checked on one Windows 11 PC on ARM64 with Git 2.55.0.windows.3, under Rex 1.0.1 and
1.1.0-snapshot.3718, with `LongPathsEnabled` off. GitHub's Windows machines, where Clutch's tests
also run, turn it on. There, `cmd` listed and removed directories of up to 300 characters, and
Clutch took the operation lock at a path of 260. Neither works with the setting off. Longer paths
weren't measured there. Git doesn't look at that setting, only at `core.longpaths`.

The share was the PC's own administrative share, `\\localhost\C$`, on an NTFS drive. A share on
another computer, a Samba server or NAS, a mapped drive letter, and two computers that use one root
at the same time weren't checked. Don't run Clutch on two computers against the same root.

## PowerShell hooks

1. Open **Plugins: Shell Hooks**, choose the plugin and select **Review Hooks**.
   Read each script. If you trust all of them, choose **Approve All Hooks**.
   To approve only that plugin's PowerShell hooks, replace `NAME` in
   `rex do clutch_shell action=approve plugin=NAME shell=powershell`.
2. After approval, select **PowerShell — add to $PROFILE** to open the setup
   report. You can also reopen **Plugins: Shell Hooks > Overview and Setup**.
   Copy the PowerShell line for your configured Clutch directory.
   It starts with a dot and a space. Keep both so the hook's functions stay in scope.
3. In each host you use (PowerShell 7 or Windows PowerShell 5.1), enter `$PROFILE`
   to see the file to edit. Create it if needed and add the line once, keeping
   any existing contents. Put it after prompt themes and PSReadLine settings.
   Open a new pane to load the hooks. Approval alone leaves your profile unchanged.

With the default Windows root, this guarded loader works in Rex panes:

```powershell
if ($env:REX_BLOCK -and (Test-Path -LiteralPath "$env:LOCALAPPDATA\rex\clutch\shell\init.ps1")) {
    . "$env:LOCALAPPDATA\rex\clutch\shell\init.ps1"
}
```

PowerShell hooks must be ASCII or valid UTF-8 with a BOM, even if you use only
PowerShell 7. Windows PowerShell 5.1 can interpret an unmarked UTF-8 character
as a closing quote. If **Review Hooks** flags the encoding, ask the author to
fix the script and review the corrected version before approving it.

clutch.rex leaves your profile and execution policy alone. A session started with
`-NoProfile` skips this setup. By default, review and approve changed hooks again
after an update. Revoking approval stops future loads. If you trust future changes,
`shell = true` enables every shell and `shell = { powershell = true }` enables
PowerShell. These settings override revocation and refresh the PowerShell copy
whenever loaders sync. Use `false` to disable hooks. Open a fresh session to drop
functions already defined in the current one.

### Constrained Language Mode

The setup line, the guarded loader above, and the files that Clutch generates work in
Constrained Language Mode. We checked PowerShell 7.6.11 and Windows PowerShell 5.1.26100
on Windows 11 ARM64, with roots that have accents, apostrophes, curly quotes, and percent
escapes in their names. If the root's name isn't ASCII, the line calls
`[Uri]::UnescapeDataString`, and `uri` is one of the
[types this mode allows](https://learn.microsoft.com/powershell/module/microsoft.powershell.core/about/about_language_modes).
A hook that uses a type outside that list still fails there.

We turned the mode on inside the session. We haven't tested a policy that enforces it, such
as App Control for Business or AppLocker. A policy also decides which scripts it trusts, and
Microsoft says that a script
[can't dot-source one with a different trust level](https://learn.microsoft.com/powershell/scripting/security/app-control/how-app-control-works).
So if your policy trusts your profile, we expect it has to trust `init.ps1` and the
`hooks\*.ps1` files in Clutch's `shell` directory too. Clutch doesn't sign them.

[Example plugins](../README.md#example-plugins) · [Commands and troubleshooting](operations.md) · [Back to the README](../README.md)
