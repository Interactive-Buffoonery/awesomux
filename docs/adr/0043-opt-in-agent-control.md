# 0043 — Opt-in agent control through one front door

- **Status:** Accepted
- **Date:** 2026-12-11
- **Deciders:** Sarah

## Context

Agents should be able to drive awesoMux when the user turns that on. Some run
inside a pane (Claude Code, Codex, OpenCode, Pi). Others run outside the app
as the same macOS user (Hermes, Grok Bot, ChatGPT Dot, T3 Code sessions).

Today there are four overlapping ways in. Only one of them is opt-in.

- The [local agent API](../local-agent-api.md) is read-only. It uses a Keychain
  credential, a subprocess broker, sealed attention cursors, exact-target
  incarnation scopes and a separate context grant. The doc already notes that
  none of this is a boundary against a same-user process.
- `amx send`, `run` and `history` connect straight to every pane's zmx daemon
  with no app check ([amx automation](../amx-automation.md#trust-boundary)).
- The `awesomux-pane` AppleEvent selects and splits panes with no app check.
- The iPhone companion pairing (ADR-0035 to ADR-0042) owns the typed watch
  stream, pane input and pane creation. The companion is paused.

macOS gives no real boundary between unsandboxed processes run by the same
user: they can read each other's 0600 files and, usually, each other's
environment. This decision is about consent for cooperative agents and about
making "off" mean off. It is not a sandbox.

## Decision

### One front door

`awesomux-agent` is the only supported way for an agent to control awesoMux.
It talks to the existing local API socket (0700 directory, 0600 socket,
`getpeereid` same-user check). `amx` stays the low-level session tool and is
not an agent surface. The `awesomux-pane` AppleEvent is removed.

In-pane callers find their profile and pane from `AWESOMUX_PROFILE`,
`AWESOMUX_PANE_ID` and `ZMX_SESSION`. Outside callers pass `--profile`.

### Consent: approve once per agent

- A global switch turns agent control on or off. Off stops the server, removes
  the socket and cuts live connections, including watch streams.
- Each agent is added once in Settings and gets its own random credential, a
  level (**Observe** or **Control**) and a scope (one workspace or all). The
  default is Observe for one workspace.
- The app stores only a verifier of the credential. The credential lives in a
  0600 file in the profile's Application Support folder, named for the agent.
  `awesomux-agent --agent <name>` reads it. The Keychain item and the
  credential broker are removed.
- Revoking an agent, or changing its level or scope, cuts its live connections.
- Sealed cursors, incarnation scopes and the separate context grant are
  removed. Observe covers everything an agent may read in its scope.
- The watch and input grants move off the companion metadata and onto this
  per-agent grant before any companion code is deleted.

This stops stray scripts and limits a prompt-injected agent to its own grant.
It does not stop a hostile process running as the same user, which can read
the credential file.

### Commands

The first set is `list`, `read`, `watch`, `create`, `split`, `focus`, `close`,
`paste` and `key`. Observe allows `list`, `read` and `watch`. Control allows
all of them.

- `list` includes shell panes.
- Every response carries a stable ID and a `targetVersion`.
- A missing target returns `not_found`.
- No command steals focus or raises the window, except `focus`.
- `watch` is a long-lived stream. Revocation or the global switch ends it.
- Run-and-wait is deferred.

### Terminal input goes through Ghostty

- `paste` calls `ghostty_surface_text`. Ghostty wraps the text in
  bracketed-paste markers only when the program has turned that mode on,
  strips ESC and other control bytes, and never shows a confirmation dialog.
  `ghostty_surface_paste_text` is not used, because it can open one.
- `key` calls `ghostty_surface_key` with a fixed allowlist of terminal keys
  (Enter, Tab, Escape, arrows, Backspace, Ctrl-C, Ctrl-D and similar), so a
  caller cannot fire the user's Ghostty keybindings.
- There is no raw-byte send. Writing at the zmx daemon would bypass both
  checks and take pane leadership.
- A pane that is not on screen is hydrated headlessly first, without focus.

### The command bridge stays off by default

`read`, `paste` and `key` work on every local pane through its Ghostty surface.
Only `watch` uses the zmx typed watch attachment, so only `watch` needs the
command bridge. On a pane without it, `watch` returns a clear error. The
companion TCP and TLS relay is removed; the typed watch attachment is kept.

### zmx automation is gated by a flag file

The zmx fork refuses automation and read-back requests (`Send`, `Run`, `Write`,
`WriteSync`, `Output`, `Tail`, `History`, `Capture` and the session-changing
requests) unless a flag file exists in `$ZMX_DIR`. awesoMux creates the flag
only while agent control is on with at least one Control grant, and removes it
otherwise. Attaching, typing, resizing, listing, cwd queries, cleanup and the
typed attachment roles stay open, so awesoMux itself and `amx attach` keep
working.

The flag is a consent switch, not a lock: a process that knows about it can
create it. It is global, so a workspace-scoped grant does not narrow `amx`.
Daemons for remote SSH panes live on the remote host and are outside this gate.

## Consequences

- One path for agents, with one place to turn it off.
- The local API loses its Keychain target, broker and most of
  `LocalAPIAccessStore`; the companion package dependency goes away once the
  constants it supplies are inlined.
- Phone-only code is removed: pairing, identity, the companion settings pane,
  network address, away monitor, diagnostics, the preview cache and the
  `companion-pairing-e2e` target.
- Agent-needed companion code is re-homed under the local API: terminal input
  validation, the typed watch attachment, terminal creation, and the
  `SessionStore` pane and creation helpers.
- `amx send` and friends stop working when agent control is off. Scripts that
  relied on them need agent control on.
- The zmx fork pin moves once for the flag-file gate.

## Supersedes

- [ADR-0041](0041-paired-device-terminal-input.md): superseded. Input is the
  Control level and goes through Ghostty, not the daemon.
- [ADR-0040](0040-live-terminal-stream.md): superseded in part. The typed watch
  attachment stays; the paired TCP/TLS stream is removed.
- [ADR-0011](0011-persistent-session-daemon-command-bridge.md): amended. The
  bridge stays off by default, and its automation requests follow the flag file.
- [ADR-0035](0035-awesomux-companion-pairing.md),
  [ADR-0037](0037-sealed-push-relay.md),
  [ADR-0038](0038-phone-as-permission-decision-source.md),
  [ADR-0039](0039-read-only-device-transcripts.md) and
  [ADR-0042](0042-phone-terminals.md): deprecated while the companion is paused.
