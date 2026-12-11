# Local agent API

Outside app access is opt-in and unreleased. In **Settings → Agents → Outside app
access**, add an agent, choose its permissions, and enable **Allow outside apps**.
Development profiles always show the section. For production visibility,
setup steps, and trust boundaries, see
[Read-only access for external clients](external-client-read-only.md#setup).

## Helper

Copy the setup command from the agent's entry. It uses the bundled helper,
the exact profile, and the registered name.

```sh
"/path/to/awesoMux.app/Contents/MacOS/awesomux-agent" \
  --profile production --agent 'My agent' list
```

The helper prints one JSON response and exits 0 on success or 1 on error.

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
| `read` | A target and optional `--target-version <UUID>` |
| `paste` | `--text <text>`, a target, and optional `--target-version <UUID>` |
| `key` | `--key <key>`, a target, and optional `--target-version <UUID>` |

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
framed as a four-byte big-endian length followed by UTF-8 JSON. The request
limit is 8 KiB and the response limit is 256 KiB. The owner-only endpoint
directory is `/private/tmp/awesomux-api-<euid>-<profile SHA-256 prefix>`. The
socket is mode `0600` and both peers check the effective user ID.
