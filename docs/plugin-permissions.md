# Per-plugin permissions

**Design exploration, December 2026**, for
[#50](https://github.com/kevinswiber/clutch.rex/issues/50). This note changes
nothing about plugin specs or the way Clutch loads plugins.

Could you install a session picker that can list sessions and do nothing
else? **Not today. Clutch can't limit what a plugin does once it runs, so
plugins stay trusted and Clutch gets no sandbox setting**
([decision 51](decisions.md#51-plugins-stay-trusted-until-rex-can-limit-one)).
Every plugin's Lua shares one Lua state with your config. A real limit has to
come from Rex. Rex 1.1 has a first piece of one: it runs each block plugin
written in Lua in its own process. That process can still do everything you
can.

## Two plugins to compare

The picker is made up. [Scratchpad](../examples/structured-plugin/lua/scratchpad/init.lua)
is one of our examples. This is the least each one needs.

| Permission | Read-only session picker | Scratchpad |
| --- | --- | --- |
| Add a palette action | One | One |
| Read sessions | The labels on one server | Only the session the action runs in |
| Change a session | No | Open one window in that session and focus it |
| Start programs | No | Your default shell. A custom `command` or `cwd` is a separate permission |
| Bind keys | No | One key, if you choose it |
| Read or save data | No | Only its own modules |
| Reach another machine | Read labels from the session's server | Open the window on the session's server |

Two things make this more than a list of allowed methods.

**A method can do more than its name says.** Scratchpad calls
`session.new_window`. The [layout](https://www.superlogical.com/rex/docs/reference/lua#rexlayout)
it passes can hold any command, so a plugin that may call the method may run
any program. Something has to check the arguments too. Even the default shell
runs your startup files. The picker has a smaller version of this:
`session.list` returns each session's ID with its label, and it needs only the
label.

**Two machines can be involved.** Say you use Rex for Mac with an Ubuntu
session focused. The palette action runs on the Mac, and so does a program it
starts with `rex.exec`. Its session calls go to Ubuntu, and
[`rex.exec.session`](https://www.superlogical.com/rex/docs/reference/lua#rexexecsessionargv-opts)
starts a program there. A permission has to say which machine it covers. This
is what [Rex documents](https://www.superlogical.com/rex/docs/reference/lua#where-lua-runs).
We didn't measure it for this note.

Reading isn't harmless either. A session's label can be the name of a private
project. It stays private only if the picker has no way to send it anywhere.

## What Clutch can enforce

Clutch decides whether a plugin runs, and which revision. After that it has no
say.

- **Before a plugin runs**, Clutch can refuse to install, build, or load it.
  [Revision approval](operations.md#approving-plugin-revisions),
  [strict lockfile checks](operations.md#lockfile-integrity), and
  [explicit dependencies](operations.md#requiring-explicit-dependencies) do
  that. None of them says what the code may do.
- **Metadata is limited.** `clutch.lua` runs in
  [an empty environment](https://github.com/kevinswiber/clutch.rex/blob/234608cff07da8b7ed27265fbb5961cd09ebcf5c/lua/clutch/core/spec.lua#L1089-L1111),
  and `clutch.json` is only data. The plugin's own code gets neither limit.
- **The plugin itself isn't.** Its [modules](https://github.com/kevinswiber/clutch.rex/blob/234608cff07da8b7ed27265fbb5961cd09ebcf5c/lua/clutch/core/loader.lua#L216-L290),
  [actions, and keys](https://github.com/kevinswiber/clutch.rex/blob/234608cff07da8b7ed27265fbb5961cd09ebcf5c/lua/clutch/core/handlers.lua#L92-L194)
  run in the config's Lua state. We loaded two plugins with Clutch on Rex
  1.0.1 and 1.1.0-preview.3 on macOS. The first replaced `rex.json.encode`,
  and the second got the replacement. A plugin could replace a check that
  Clutch puts in front of `rex` the same way.
- **Startup isn't the end of it.** Plugin code also runs in actions, in key
  functions, and in modules loaded later. Since Rex 1.1 it can run in a
  `rex.after` timer too.

A `permissions` list in a plugin's manifest would only say what the author
meant to do. It would stop nothing, and people would rely on it.

**Builds, shell hooks, and block programs run outside the plugin's Lua**, with
your rights. A limit on Lua doesn't reach them. Each keeps its own consent:
`build` and `block` in your spec, and approval for a hook. A restricted plugin
would have to do without all three.

### What you can rely on

A buggy plugin can change the wrong session and break the other plugins. A
hostile one can do anything you can. Approval helps only if you read the
revision first, and revoking it doesn't undo what the plugin already did.

## What Rex 1.1 does for Lua blocks

In Rex 1.1, `rex.plugin` can run a Lua `module` instead of a program. Rex
hasn't documented it yet, so it may change. Rex 1.0.1 doesn't have
`rex.plugin`. We tried it on a scratch server with 1.1.0-preview.3 (API
revision 65) on macOS.

| What we checked | What happened |
| --- | --- |
| Process | The server starts one for each plugin, as the same user. |
| Globals and modules | Each plugin has its own. It saw nothing from `init.lua` or from the other plugin, and they saw nothing from it. |
| Files | It read and wrote files in the home directory, outside its own. |
| Programs | `rex.exec` ran them. |
| Environment | It got the server's variables. |
| Sessions | From a timer it listed every session, read a terminal it didn't open, typed into it, opened a window with a command, and reloaded the config. |
| Another server | It listed the sessions of a second server by running `rex -S`. |
| Actions, keys, and pickers | `rex.action` and `rex.bind` can be called, but the action and the key never reached the server. There is no `rex.ui`. |
| A loop that never ends | Rex stopped the timer after 1 second. The plugin's next timer still ran. |

So a Lua block can't change another plugin's Lua state, and a stuck timer
doesn't hold it up for long. We found no limit on what it may do. It connects
to the server as your user, like any other program you run. That is
[on purpose](https://discord.com/channels/1546797889009881158/1577339502589124870)
(the link needs access to the Rex Discord): the Rex team treats your user
account as the boundary. A limit for one plugin would be something new in Rex,
not a switch that Clutch forgot to use.

## What Rex would need

The process that runs a Lua block is a good place to start.

1. **Start it with less.** No `io`, `os`, `rex.exec`, `rex.fs`, or server
   environment unless you allow it, and `require` finds only the plugin's own
   files. Against a hostile plugin the operating system has to confine the
   process too. Otherwise one bug in the Lua runtime opens your files and the
   server's socket.
2. **Check every call in the server.** The server has to know which plugin is
   calling, and check the method, its arguments, and the machine. The server
   that owns the session has the last word about its data.
3. **Remember who is calling later.** A timer, an event handler, a module
   loaded later, and a dependency keep the plugin's own permissions. A reload,
   a reconnect, or a revoked permission ends what was allowed before.
4. **Limit the rest.** That means memory, output, stored data, and the number
   of calls, next to the time limit.
5. **Offer a palette action and a picker.** A Lua block has neither. Rex would
   draw the list, clean up the labels, and show which plugin and which server
   it is for.

The picker alone is a good first test. Run it from a desktop on a local
session and on a remote one, and check that it gets that server's labels and
nothing else. Then check that files, programs, keys, terminals, and every
change to a session are refused, in the action, in a timer, and after a
reload. Scratchpad comes second, because it needs the check on arguments.

There is a smaller way. Rex could draw the picker from plain data and run no
plugin code. That would do for a picker, and for no other plugin.

If Rex gets such a mode, plugins you trust should keep working as they do now,
and a plugin should run restricted only when your spec says so. Clutch should
refuse to load that plugin on a Rex that can't enforce it, never run it
without the limit.

## What this leaves out

- We didn't try Lua blocks on Linux or Windows, or Rex's limits on memory. We
  didn't try to break out of the Lua runtime.
- There is no restricted mode to test. The list above is a proposal.
- Clutch doesn't declare Lua blocks. Its experimental
  [`block` field](writing-plugins.md#block-programs-experimental) takes a
  program.
