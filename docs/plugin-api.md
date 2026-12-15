# Plugin APIs across hosts

**Design exploration, December 2026.** For the API you can use today, see
[where plugin code runs](writing-plugins.md#where-plugin-code-runs). This
note proposes no changes to plugin specs or the way Clutch loads plugins.

## What should Clutch make easier?

Consider a Mac showing an Ubuntu session. **Plugins: Status** can report on
either installation. **New Session…** already knows which host owns the
session. Its picker needs project suggestions from Ubuntu. Both actions
can call a plugin on Ubuntu. How much of that work should they share?

[Clutch PR #37](https://github.com/kevinswiber/clutch.rex/pull/37) proposed
`clutch.remote_action()` and closed without merging. Two implementations
shipped independently.

| Step | [Clutch host selection](../lua/clutch/host.lua) | [session-names.rex remote projects](https://github.com/kevinswiber/session-names.rex/blob/bd39c0aae164fb27ed6bd4081b1f02e694d03185/lua/session_names/init.lua#L643-L948) |
| --- | --- | --- |
| Identify the connection | A read-only probe returns the protocol version, server instance, client ID, and plugin count. | The desktop checks the server instance, attaches to the session, and inspects the app on that connection. |
| Decide what to offer | The desktop lists both installations, keeping an unavailable session host first. | The host opts into sharing paths and reports whether it can support naming on the first `cd`. |
| Handle missing support | Stop if the selected host is unavailable. The user can explicitly choose the desktop. | Missing project suggestions leave the name prompt usable. |
| Make a change | The selected installation checks the connection and runs a named Clutch operation using its own config. | The desktop rechecks the connection after the prompt. For deferred naming, the host creates the session and marks only its own new pane. |

## Which interfaces should be public?

**Use Rex’s action context directly.** [Clutch’s action wrappers](../lua/clutch/core/handlers.lua)
already pass `ctx` through to plugins. [Rex](https://www.superlogical.com/rex/docs/customize/actions#the-run-function)
supplies `ctx.server` when the session lives elsewhere. A second flag in
Clutch would tell authors less than the server label already does. The
choice in [Clutch’s host picker](decisions.md#37-choose-the-plugin-installation-when-the-focused-session-is-remote)
belongs to one management command. It should never redirect another plugin.

**Document the existing shell query.** Clutch owns the approval records.
[Its public module](../lua/clutch/init.lua) already exposes
[`shell.plugin_state`](writing-plugins.md#check-shell-hook-status).
[session-names.rex](https://github.com/kevinswiber/session-names.rex/blob/bd39c0aae164fb27ed6bd4081b1f02e694d03185/lua/session_names/init.lua#L314-L329)
currently imports `clutch.manage.shell` directly. It could use the public
entry point when available and keep working with a manually sourced hook.
An absent manager leaves the hook’s state unknown. A pending, changed, or
unreadable hook under Clutch needs attention on the machine that owns it.

**Keep remote calls in the plugin for now.** The reusable part is small.
Resolve the session host for this action, pass the original session and
block IDs to [`client.action`](https://www.superlogical.com/rex/docs/reference/api#clientaction),
and let Rex supply the client ID on that connection. A successful call
alone says nothing about the plugin version, permission to share a path,
or whether the app switched sessions. Each plugin has to check its own reply.

For plugins that also support a plain Rex config, adopting a Clutch helper
would mean requiring Clutch or maintaining a second path for manual installs.
Keep the `clutch` action’s private protocol and its list of allowed operations
specific to the manager.

**Defer role fields in specs.** One machine can both present a picker and
host sessions. The same plugin can offer different features on each host
through `opts`. A fixed client or server role would still leave the plugin
to decide what it can offer for each invocation. Revisit this if several
plugins need the same registration or loading rules across installations.

## How to evaluate a future helper

If another plugin needs the same connection checks, try a single read-only
request first. Compare it with the direct Rex call in both implementations.
The helper would send one named action and return its reply or an error.
Callers would still own version checks, validation of the returned data,
and any subsequent changes. Use these cases to evaluate the boundary.

| Case | Expected behavior |
| --- | --- |
| Two desktop apps share a session | Use the initiating app’s connection. Never select an app by its label. |
| The host reconnects while a picker is open | Reject a changed instance or client before acting on the choice. Discover the current connection on the next invocation. |
| A provider is missing, older, or returns malformed data | Let the caller distinguish unavailable support from a valid empty list. |
| A reply includes queued client actions | Leave client actions to the initiating plugin. Never replay them automatically. |
| A reply is lost after dispatch | Report an unknown outcome. Never retry automatically or switch to the desktop. |
| Session creation succeeds and selection fails | Preserve the creation result so the user can find the session without creating a duplicate. |

Start with the cases in [Clutch’s host tests](../tests/host_spec.lua) and
[the session-names.rex tests](https://github.com/kevinswiber/session-names.rex/blob/bd39c0aae164fb27ed6bd4081b1f02e694d03185/tests/session_names_spec.lua#L636).
The deciding question is whether both plugins can drop the same checks
without losing their distinct failure behavior or requiring Clutch on the
other host.
