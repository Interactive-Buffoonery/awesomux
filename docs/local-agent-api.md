# Local agent API

Outside app access is off by default. Open **Settings → Agents → Outside app
access**, choose **Add App…**, then select a workspace and an access level.
Turn on **Allow outside apps**. Start with [Observe](external-client-read-only.md#setup)
if the agent only needs to read output.

The agent must run the helper under your macOS account and be able to connect
to a local Unix socket. In our [ChatGPT Dot test](dot-read-only.md), macOS
blocked the connection before awesoMux could check the agent’s permissions.

## Helper

Copy the setup command from the agent's entry. It uses the bundled helper,
the exact profile, and the registered name. Use the absolute helper path from
that command inside panes too. The app's `Contents/MacOS` directory is not
added to a pane's `PATH`. In a local pane, `AWESOMUX_PROFILE` identifies the
profile and `AWESOMUX_PANE_ID` identifies the pane. Pass `--profile` and the
registered `--agent` name explicitly.

```sh
"/path/to/awesoMux.app/Contents/MacOS/awesomux-agent" \
  --profile production --agent 'My agent' list
```

The helper prints one JSON response for each one-shot command and exits 0 on
success or 1 on error. `watch` emits a stream of JSON lines. Run the helper with
`--help` by itself for usage and pane examples.

| Operation | Arguments |
| --- | --- |
| `get_connection_status` | None |
| `get_capabilities` | None |
| `list_agents` | None |
| `get_attention_events` | `--limit <count>`, optional `--cursor <nextCursor>` |
| `get_agent_context` | `--pane-id <UUID> --target-version <UUID> --limit <bytes> --source transcript\|terminal_history` |
| `list` | None |
| `create` | Optional `--name <new title>` |
| `split` | `--direction up\|down\|left\|right`, a target, and optional `--target-version <UUID>`. To pin the new pane, use `--name <new title>` with a pane ID target or `--new-name <new title>` with a name target. |
| `focus`, `close` | A target and optional `--target-version <UUID>` |
| `read`, `watch` | A target and optional `--target-version <UUID>` |
| `paste` | `--text <text>`, a target, and optional `--target-version <UUID>` |
| `key` | `--key <key>`, a target, and optional `--target-version <UUID>` |

Replace `list` in the setup command with `get_capabilities` to check the
authenticated agent's current grant. In `capabilities`, `accessLevel` is
`observe` or `control`. `workspaceScope` is `workspace` or `all_workspaces`,
and `workspaceID` is present for a single workspace. `allowedOperations`
lists the operations the grant permits. `operations` lists every supported
operation. Scoped Control can split panes and send input within its workspace.
Creating a workspace requires Control over all workspaces. Pane-specific
requirements such as a live surface or the command bridge still apply.

Target a pane with `--pane <UUID>` or `--name <pinned title>`. On the wire these
are `paneID` and `targetName`. The wire fields for a new title, split direction,
and version are `name`, `direction`, and `targetVersion`.

`list` returns `panes` in the granted workspace layouts, including shell panes. The four mutations return one
`pane`. Each pane has `paneID`, `workspaceID`, `targetVersion`, and `name` if
pinned. `close` returns the removed pane's former identity. It closes without
prompting and soft-closes the workspace when its last terminal pane is removed.
Only `focus` raises the window. `create` adds an unselected local shell workspace
and `split` preserves the existing selection.

Names match pinned titles in scope, ignoring case and invisible characters.
An unavailable target returns `not_found`, multiple matches return `ambiguous`,
and a changed version returns `stale_target`. Creating a pane with a name
already pinned in the same workspace returns `duplicate_name`. Splitting a pane
whose session lives on a remote host returns `unsupported_target`.

`read` returns the pane identity and up to 24 KiB of terminal `text` from
Ghostty, with `truncated` set when older output was omitted. Observe and Control
can read. Control can also `paste` and send `key` values `enter`, `tab`,
`escape`, `up`, `down`, `left`, `right`, `backspace`, `ctrl-c`, and
`ctrl-d`. A configured Ghostty binding returns `permission_denied`. Without
bracketed paste, a newline in pasted text arrives as Enter and can run a command.
These commands target local panes through Ghostty. Control can start a surface
without selecting its pane or raising the window. Observe gets `unavailable`
when a pane has no surface, and SSH panes return `unsupported_target`.

## Focus or split a pane

Give the registered agent **Control** and select the workspace it needs.
Choose all workspaces only if it needs to act across workspaces. Copy the
helper path and agent name from **Copy Setup Command**. In a local pane,
set `cli` to that path and `agent` to that name, then use the current pane's
ID to focus it or split beside it.

```sh
"$cli" --profile "$AWESOMUX_PROFILE" --agent "$agent" focus --pane "$AWESOMUX_PANE_ID"
"$cli" --profile "$AWESOMUX_PROFILE" --agent "$agent" split --pane "$AWESOMUX_PANE_ID" --direction left --name 'Worker'
```

From outside a pane, use the profile from the setup command and get the target
ID from `list`, which returns only panes in the agent's scope. You can also
target a pinned title with `focus --name 'Worker'` or
`split --name 'Worker' --direction down --new-name 'Reviewer'`.
Split keeps the current selection. To select the new pane, call `focus --pane`
with the `pane.paneID` from the split response.

## Watch terminal output

```sh
"/path/to/awesoMux.app/Contents/MacOS/awesomux-agent" \
  --profile production --agent 'My agent' watch --name 'Worker'
```

Observe and Control can watch local panes in their granted workspace scope.
Inside a pane, use `--profile "$AWESOMUX_PROFILE"` and `--pane "$AWESOMUX_PANE_ID"`
to target that pane.
Watch requires a pane using the command bridge (**Keep terminal sessions
running in the background**). A pane without the bridge returns
`command_bridge_required` before the app can start a shell. SSH panes return
`unsupported_target`. Observe gets `unavailable` if the pane has no live
surface. Control can start the bridged surface without selecting a pane or
raising the window.

The first line is the usual JSON response. A successful response includes the
pane ID, workspace ID and target version under `pane`. The overall handshake
deadline is five seconds and returns `timeout` when it expires.
The app waits up to one second for the daemon to accept Watch. If that shorter
deadline expires first or the daemon lacks typed Watch support, the app returns
`watch_unsupported`.
Up to four watches, including watch handshakes, can run alongside the eight
one-shot request slots. An additional watch returns `endpoint_busy`.

After success, each line has one of these values in the `type` field.

| Type | Payload |
| --- | --- |
| `grid` | `rows` and `columns` from zmx. The first grid precedes the snapshot and later grids can arrive between output frames. |
| `snapshot` | Base64 `data` from the daemon's retained screen and scrollback, split into chunks of up to 16 KiB before encoding. |
| `snapshot_end` | Marks the end of the initial snapshot. |
| `output` | Base64 `data` containing subsequent PTY bytes in order. |
| `end` | The daemon reported that the session ended. The helper exits 0. |

Concatenate decoded snapshot chunks in order before applying live output.
Snapshot bytes reconstruct terminal state and can include control sequences.
The stream can also carry non-UTF-8 bytes, including NUL. Treat these bytes as
untrusted terminal data and disable host effects if rendering them. Each
connection starts with a fresh snapshot, with no resume token or replay of
missed output.

A watch can stay open while idle. A grant change, revocation, global off,
target move, replacement or close can cut the stream at any point. If a
client stalls a write, the app drops its watch attachment. The helper emits
an error line with `transport_failure` and exits 1 when the connection closes
without an `end` frame. Detaching all clients leaves the session running
and also reports `transport_failure`. When the bridge status feed confirms a clean local
shell exit before teardown, the app gives active watches up to one second to
receive the remaining output and the daemon's session-end message. A missing
or late status report, a missing session-end message, a stalled drain, or
loss of access can close the connection before `end`. Discard an incomplete
snapshot. To cancel, terminate the helper or close the socket.

New daemons use managed mode. The app uses a private, persistent profile key
for their typed Watch attachment and checks the daemon's identity before sending
it. The app still applies its own grants to every watch. Retained older daemons
keep their original mode until the shell exits and a fresh pane starts. See
[working with amx sessions](amx-automation.md) for the transition and native attach.

## Credentials and grants

Every registered name is unique in its profile, ignoring case. Names must be
1–80 bytes and may contain only ASCII letters, digits, spaces, hyphens (`-`),
periods (`.`), and underscores (`_`), with no leading period or leading or
trailing whitespace. Use the spelling in the setup command.

awesoMux generates 32 random bytes and writes the credential and connection ID to
`agents/<name>.token` under the profile's Application Support folder. The file has
mode `0600`. The helper loads it directly and reports `credential_unavailable` if
it cannot read it. The app stores only the credential verifier in
`LocalAPI/access.json`. Processes running as the same macOS user can read the token.

The default is **Observe** for one workspace. A grant can cover that workspace or
all workspaces. Observe and Control both allow the reads above within the
grant's workspace scope. The four layout mutations require Control, and
`create` also requires the all-workspaces scope.

For context, use the pane ID and target version from `list_agents`. Choose
`transcript` or `terminal_history` explicitly. Reads are limited to 24 KiB and
content is marked untrusted. An outdated target version returns `stale_target`.
Terminal history can include text from earlier programs in the pane.

Schema 1 access state starts empty with access off. Register agents again if
needed. Schema 2 keeps existing agent grants and drops retired iPhone pairings
when loading the profile. The next access save removes those rows from disk.
Unknown or invalid agent grant state fails closed.

## Revocation

Changing a level or scope closes that connection's live requests. Removing an
agent also revokes its credential and removes its token file. Turning off
**Allow outside apps** closes all local API connections,
then removes the socket.
A helper with a token then returns `app_unavailable`.

On a connection failure the helper can include a `message` with next steps.
`app_unavailable` means the profile's endpoint is missing or has no listener.
Check that the matching app is open and **Allow outside apps** is enabled.
`socket_access_denied` means macOS refused the helper access to the local
socket. Ask the user or administrator whether the calling environment allows
local app connections.

Restrictions apply in memory immediately. Settings offers **Retry Save** if a
restriction could not be saved for the next launch. The server checks the grant
again before every response write. If a partial response is cut off, the helper
reports `transport_failure` and emits no partial JSON.

## Attention and wire format

The app retains 512 attention changes in memory and returns at most 100 per
page. Each page applies the caller's current workspace scope. Save `nextCursor`
after processing the page and continue while `hasMore` is true. The cursor is the
app instance ID and a sequence number. A restart or a position older than
retained history returns an empty page with
`currentStateRecoveryRequired: true`. Refresh with `list_agents`, then resume
from the returned cursor.

One same-user socket connection carries one request and one response, each
framed as a four-byte big-endian length followed by UTF-8 JSON. A successful
`watch` response is followed by stream frames in the same length-prefixed
format. The helper turns each complete frame into one JSON line on stdout.
Clients send no further bytes after their request. The request
limit is 8 KiB and the response limit is 256 KiB. The owner-only endpoint
directory is `/private/tmp/awesomux-api-<euid>-<profile SHA-256 prefix>`. The
socket is mode `0600` and both peers check the effective user ID.
