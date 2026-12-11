# Local agent API

Outside app access is opt-in and unreleased. In **Settings → Agents → Outside app
access**, add an agent, choose its permissions, and enable **Allow outside apps**.
Development profiles expose the settings. Production profiles show them when a
connection is already saved. For setup steps and trust
boundaries, see [Read-only access for external clients](external-client-read-only.md).

## Helper

Copy the setup command from the agent's entry. It uses the bundled helper,
the exact profile, and the registered name.

```sh
"/path/to/awesoMux.app/Contents/MacOS/awesomux-agent" \
  --profile production --agent 'My agent' list_agents
```

The helper prints one JSON response and exits 0 on success or 1 on error. It
supports five operations.

| Operation | Arguments |
| --- | --- |
| `get_connection_status` | None |
| `get_capabilities` | None |
| `list_agents` | None |
| `get_attention_events` | `--limit <count>`, optional `--cursor <nextCursor>` |
| `get_agent_context` | `--pane-id <UUID> --target-version <UUID> --limit <bytes> --source transcript\|terminal_history` |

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
all workspaces. Observe and Control both allow the five reads above, within the
grant's workspace scope. Control is the level required for terminal input.
The local helper in this version exposes reads.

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
