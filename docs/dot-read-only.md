# ChatGPT Dot on Mac

In our December 2026 test, Dot ran `awesomux-agent list` on the connected Mac,
but macOS denied access to the local socket (`socket_access_denied`). The same
command listed panes from T3 Code on that Mac. Changing the agent’s awesoMux
permissions won’t resolve a socket denial.

The steps below describe the local skill experiment. The skill can teach a
task how to call the helper. It cannot grant access to the socket.

## Requirements

- A Dot-enabled ChatGPT account and a supporting mobile app update. OpenAI is
  rolling out access; account eligibility must be checked on the actual account.
- A Mac online with the ChatGPT app open, connected through Dot's profile under
  **Computers → Your computer → Allow access**. This permission is separate
  from Codex's computer connection and Work Sync.
- A running awesoMux build with its own reviewed connection and grants.
- A local Work or Codex task that can discover the skill and execute the exact
  bundled helper. Dot's cloud computer has a separate filesystem and cannot
  access the Mac's token files or socket.

OpenAI documents these requirements in [Connect computers and apps](https://learn.chatgpt.com/docs/dots/computers-and-apps)
and [Tasks and memory](https://learn.chatgpt.com/docs/dots/tasks-and-memory).
Sources were checked on 2026-10-05. Skill discovery was verified in a fresh
phone-triggered local task using the compatibility link described below.

## Prepare the local skill

Only development builds bundle the optional skill. Its location is

```text
awesoMux.app/Contents/Resources/AgentIntegrations/openai/skills/awesomux-read-only/
```

From this repository, produce a reproducible archive without installing it or
changing access:

```sh
mkdir -p .build/dot-skill
python3 -B script/package-dot-skill.py .build/dot-skill/awesomux-read-only.zip
```

The packaging command refuses existing output files. Choose a new filename for
another build. The ZIP contains one skill folder and its helper reference; no
Mac-specific helper path, agent name, or credential is included.

For a local Codex task, extract that folder into `~/.agents/skills/` only after
reviewing its contents. Do not overwrite an existing installation without
reviewing it. OpenAI documents that user-level discovery location in
[Build skills](https://learn.chatgpt.com/docs/build-skills). The ChatGPT desktop
app also offers a Skills surface. Confirm that the new local task can load this
skill; presence on disk alone does not prove Dot task discovery. No public
plugin submission or hosted service is required for this experiment.

### Catalog compatibility

In the tested ChatGPT app, the skill installed under `~/.agents/skills/` did not
appear in the local task's catalog. A link from
`~/.codex/skills/awesomux-read-only` to that installed folder made it discoverable
in a fresh task. This is an observed compatibility step for that app, not a
requirement established for every version.

If the installed skill is missing from the catalog, review both locations first.
If `~/.codex/skills/awesomux-read-only` already exists, inspect it rather than
overwriting it. With the installed skill reviewed and that destination absent:

```sh
mkdir -p "$HOME/.codex/skills"
ln -s "$HOME/.agents/skills/awesomux-read-only" "$HOME/.codex/skills/awesomux-read-only"
```

Start a fresh local task and confirm discovery again. This setup step does not
enable awesoMux access or modify its grants.

Run the intended awesoMux build. Local repository builds use their development
profile; installed/release builds use production. Never substitute one profile
for another. In **Settings → Agents → Outside app access**:

1. Add a dedicated agent with **Observe** and choose one workspace or all workspaces.
2. Enable **Allow outside apps**.
3. Use **Copy Setup Command** to obtain the reviewed helper path, profile, and
   agent name. Provide these setup values to the local task.

The helper reads its `0600` token file under the profile's Application Support
folder. Dot also needs its own computer permission. If execution is restricted,
use the host's approval flow for the configured helper and read operation.

Revocation cannot recall information already returned to the assistant service.
The connected-computer permission can be broader than awesoMux's helper grants.
Dot's automatic action review still applies; custom instructions cannot bypass
required approvals. See [Control your Dot](https://learn.chatgpt.com/docs/dots/controls).

See [the helper contract](local-agent-api.md) for exact API behavior.
