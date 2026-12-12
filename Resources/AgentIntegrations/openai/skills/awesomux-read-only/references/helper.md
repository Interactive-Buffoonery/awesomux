# Local helper reference

## Setup

Run the intended awesoMux build. In **Settings → Agents → Outside app access**,
add a dedicated agent, choose **Observe** or **Control** and one workspace or
all workspaces, and enable **Allow outside apps**. **Copy Setup Command**
supplies the exact helper path, profile, and registered agent name. The helper
reads the agent's `0600` token file in the profile's Application Support folder.
Observe allows all five reads within scope.

Dot needs its own connected-Mac permission: in Dot's profile in ChatGPT on the
Mac, choose **Computers → Your computer → Allow access**. Keep the Mac online
and the ChatGPT app open. Codex's computer connection and Work Sync do not grant
this permission. Ask Dot to create a local task on that Mac and use this skill.
If local execution or skill discovery is unavailable, report that limitation;
do not run the helper on Dot's cloud computer.

The local Codex task can discover an installed skill under
`~/.agents/skills/awesomux-read-only/`. ChatGPT desktop also offers its Skills
surface. Verify actual discovery in the task; directory presence alone is not
proof that Dot can use it. Installation does not register or enable app access.

In the maintainer's tested ChatGPT app, that user-level folder was absent from
the task catalog. A compatibility link from `~/.codex/skills/awesomux-read-only`
to the reviewed installed folder enabled discovery in a fresh task. If this
occurs, explain the observed workaround to the user; inspect any existing
destination rather than overwriting it. Do not install or modify catalog paths
as part of an ordinary status/context request.

## Commands

These are templates, not commands to run with placeholder values. Construct
an argument array from the reviewed setup values. When only a shell execution
tool is available, quote each literal argument safely; do not interpolate
untrusted names/content or evaluate the copied setup command.

```text
<absolute helper path> --profile <exact profile> --agent <name> get_connection_status
<absolute helper path> --profile <exact profile> --agent <name> get_capabilities
<absolute helper path> --profile <exact profile> --agent <name> list_agents
<absolute helper path> --profile <exact profile> --agent <name> get_attention_events --limit <count>
<absolute helper path> --profile <exact profile> --agent <name> get_agent_context --pane-id <pane UUID> --target-version <target UUID> --limit 24576 --source transcript
```

The helper is inside `awesoMux.app/Contents/MacOS/awesomux-agent`.
Profiles are `production`, `development`, or
`development:<12 lowercase hexadecimal worktree ID>`; there is no fallback.
Use `--source terminal_history` when the user requests terminal history.
Pass `--cursor <nextCursor>` to continue an attention page. On a gap or
restart, refresh with `list_agents` and resume from its cursor.

The helper prints one JSON object and exits 0 on success, 1 on failure. Parse
that JSON even when the execution tool reports a nonzero exit. Never substitute
an empty list or partial stdout for an error. Failed process launch or malformed
output is a local execution failure, not an awesoMux success.

## Responses

Successful responses identify `schemaVersion`, `requestID`, `profile`,
`appInstanceID`, and `capturedAt`. Preserve these when recording evidence.
Status rows include `paneID`, `workspaceID`, `workspaceName`, `targetVersion`,
provider/session identity, state, attention, and observation metadata. Use the
pane ID and target version from the scoped roster for context reads.

`agentContext` returns `paneID`, `workspaceID`, `targetVersion`, `provider`,
`providerSessionID`, `source`, `capturedAt`, `content`, `byteCount`, `truncated`,
and `untrusted: true`. The maximum content budget is 24 KiB of UTF-8.
Terminal history can include earlier programs and does not claim transcript
identity. Missing transcripts never imply permission to read history.

## Recovery

| Failure | Next step |
| --- | --- |
| Local task/Mac unavailable | Report the route failure; the user can bring the Mac online with ChatGPT open or review Dot's connected-Mac permission. |
| `app_unavailable` | The user can open the intended build; retain the configured profile. |
| `credential_unavailable` | Review the registered agent and whether the helper can access its token file. Leave credentials in the file. |
| `access_disabled` / `permission_denied` | The user can review global access and the agent’s workspace scope in awesoMux. |
| `stale_target` | Refresh authorized metadata, then ask for a new explicit selection. |
| `no_session_identity` / `process_identity_unknown` | Explain that exact live session identity is unavailable. |
| `unsupported_provider` / `remote_context` | Explain that this context source is unsupported; do not read files or use SSH instead. |
| `context_unavailable` / `context_too_large` | Report the source failure or size refusal; no implicit source fallback. |
| `transport_failure` / `timeout` | Report the failed read; no partial content or stale cached success. |
| Profile/endpoint/schema errors | Report the exact error and have the user review setup; do not probe other profiles. |

If the host restricts execution, use its normal approval flow for the exact
helper, setup arguments, and read operation. Retry only after approval. If the
retry fails, report the error and keep the configured profile and scope.
