# Install clutch.rex with Rex on Windows

Install Rex and [Git for Windows](https://git-scm.com/download/win). Open PowerShell and
run `rex version` and `git --version` to check that both commands are on your PATH.
If you installed Git while Rex was running, restart Rex so its server sees the new PATH.

## Install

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
Clutch only updates its own managed installation.

## Floating panes

Local background runs and reports open in floating panes by default. **Plugins: Manage…**
still uses pickers to choose an action. A session on a remote server or a Rex version that
cannot open a layer also uses pickers. To always use pickers, pass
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

After a background run finishes, type `q` and press Enter to close the pane. Pressing
Enter while the run is working won't dismiss its result.

After two minutes with no new output or change of state, the viewer pauses. Press Enter
to resume following the log or type `q` and press Enter to close the pane. A quiet build
may still be working. Closing the pane leaves the run alone. **Plugins: Last Background
Run** reopens the log.

## Files and builds

| File or directory | Default location |
| --- | --- |
| Rex config | `%APPDATA%\rex\init.lua` |
| Plugin specs | `%APPDATA%\rex\plugins\` |
| Lockfile | `%APPDATA%\rex\clutch-lock.json` |
| Installed plugins | `%LOCALAPPDATA%\rex\clutch\<name>\` |
| Build records, approvals and job logs | `%LOCALAPPDATA%\rex\state\clutch\` |

`REX_CONFIG` selects a different config file. Clutch honors `XDG_CONFIG_HOME`, `XDG_DATA_HOME`
and `XDG_STATE_HOME` when set. Adjust the paths in step 1 accordingly. Use forward slashes
in Lua strings or escape each backslash as `\\`.

A string `build` runs in Git's `sh`, with Git's tools first on PATH. To run PowerShell 7
directly, use `build = { "pwsh", "-File", "build.ps1" }`. Shell hook loaders support zsh,
bash and fish. There is no PowerShell loader yet.

Avoid Windows device names such as `nul`, `con`, `aux`, `prn`, `com1`–`com9` and `lpt1`–`lpt9`
even with an extension. Plugin names cannot end in a dot.

If Git checks out symlinks as plain files (`core.symlinks=false`), a forced update interrupted after adding a symlink can leave a plain file where recovery expects a link. Move the named file out of the checkout and retry the forced update.

Some console programs may briefly open a window when Rex launches them. The floating
pane controls only the viewer.

A background process that exits without recording its result can still appear to be running.
Check the newest `output.log` under `%LOCALAPPDATA%\rex\state\clutch\jobs\runs\` for details.

[Back to the README](../README.md)
