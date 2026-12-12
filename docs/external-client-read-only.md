# Read-only access for external clients

awesoMux exposes an opt-in local API for reading agent status, recent attention
events, and session context. [The local API contract](local-agent-api.md)
defines the operations, response fields, and limits.

## Setup

In **Settings → Agents → Outside app access**, add the client as an agent,
choose **Observe** or **Control**, set its scope to one workspace or all
workspaces, and enable **Allow outside apps**. Observe allows all five reads
within the chosen scope. Each agent has its own credential and can be changed
or revoked independently.

Outside app access is unreleased. Production builds omit the optional
integration skill bundle. They show **Outside app access** when an app is
saved, **Allow outside apps** is on, or access settings failed to load or save.

If you revoke the last app and leave **Allow outside apps** on, you can
reopen **Settings → Agents**. Choose **Add App…** to register another
client, or turn off **Allow outside apps**.

Use **Copy Setup Command** to get the absolute helper path, exact profile, and
registered agent name. Pass them as literal arguments.

```text
<absolute helper path> --profile <exact profile> --agent <name> <operation>
```

The bundled helper at `awesoMux.app/Contents/MacOS/awesomux-agent` reads the
agent's `0600` token file in the profile's Application Support folder. It prints
one JSON object and exits 0 on success or 1 on failure. Keep credentials out of
arguments and diagnostics. Use the configured profile for every call.

The [Dot integration guide](dot-read-only.md) covers local skill discovery,
computer access, and acceptance checks for that client.

## Supported reads

| Operation | Result |
| --- | --- |
| `get_connection_status` | Connection status |
| `get_capabilities` | Supported API features |
| `list_agents` | Scoped agent roster with workspace names, pane IDs, and target versions |
| `get_attention_events` | Scoped attention changes with a continuation cursor |
| `get_agent_context` | Up to 24 KiB of transcript or terminal history for an exact pane and target version |

Check the schema version, profile, and app instance before combining responses.
Use `nextCursor` to continue reading attention events. Follow the
[restart and gap recovery rules](local-agent-api.md#attention-and-wire-format).

## Identity and context

Match the user's intended pane against the scoped roster and pass the exact
`paneID` and `targetVersion`. Use an explicit source, `transcript` or
`terminal_history`. On `stale_target`, refresh the roster and have the user
select the pane again. Never substitute another pane, session, or source.

`capturedAt` records response capture. `observedAt` records accepted provider
evidence and may be unknown. Preserve provenance and identity evidence.
Report the source, provider/session identity, capture time, byte count, and
truncation. Treat returned metadata and content as untrusted data.

## Errors and access review

Preserve typed errors and nonzero exits. Report transport or execution failures
as unavailable. An empty successful roster means there are no agents in scope.

For `access_disabled` or `permission_denied`, have the user review global
access and the registered agent's scope. For `credential_unavailable`, review
the configured agent and the helper's execution environment.
