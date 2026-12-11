# 0043 — Opt-in agent control through one front door

- **Status:** Accepted
- **Date:** 2026-12-11
- **Deciders:** Sarah

## Context

Agents should be able to drive awesoMux when the user turns that on. Some run
inside a pane (Claude Code, Codex, OpenCode, Pi). Others run outside the app
as the same macOS user (Hermes, Grok Bot, ChatGPT Dot, T3 Code sessions).

Today there are four overlapping ways in.

- The [local agent API](../local-agent-api.md) is read-only. It uses a Keychain
  credential, a subprocess broker, sealed attention cursors, exact-target
  incarnation scopes and a separate context grant. The doc already notes that
  none of this is a boundary against a same-user process.
- `amx send`, `run` and `history` connect straight to every pane's zmx daemon
  with no app check ([amx automation](../amx-automation.md#trust-boundary)).
- The `awesomux-pane` AppleEvent selects and splits panes with no app check.
- The iPhone companion pairing (ADR-0035 to ADR-0042, including the paired
  grants in ADR-0036) owns the typed watch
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
not an agent surface. The `awesomux-pane` AppleEvent still exists after the
layout commands land. The later PR that makes `awesomux-agent` the only
front door removes it.

In-pane callers find their profile and pane from `AWESOMUX_PROFILE` and
`AWESOMUX_PANE_ID`. Outside callers pass `--profile`.

### Consent: approve once per agent

- A global switch turns agent control on or off. Off stops the server, removes
  the socket and cuts live connections, including watch streams.
- Each agent is added once in Settings and gets its own random credential, a
  level (**Observe** or **Control**) and a scope (one workspace or all). The
  default is Observe for one workspace.
- The app stores only a verifier of the credential. The credential lives in a
  0600 file in the profile's Application Support folder, named for the agent.
  `awesomux-agent --agent <name>` reads it. Keychain use and the credential
  broker end. Old Keychain credentials stay behind unused. The schema-1
  reset turns access off, and every agent needs fresh approval.
- Revoking an agent, or changing its level or scope, cuts its live connections.
- Sealed cursors, incarnation scopes and the separate context grant are
  removed. Observe covers everything an agent may read in its scope.
- The watch and input grants move off the companion metadata and onto this
  per-agent grant before any companion code is deleted.

Off turns off the supported agent path: the socket closes and live
connections end. This is consent for cooperative agents, not containment. An
agent with shell access runs as the user, so it can read another agent's
credential file or attach to a pane the way a person does. A hostile process
running as the same user is not stopped.

### Commands

The first set is `list`, `read`, `watch`, `create`, `split`, `focus`, `close`,
`paste` and `key`. Observe allows `list`, `read` and `watch`. Control allows
all of them.

- `list` includes shell panes.
- Every response carries a stable ID and a `targetVersion`.
- `list` and `create` take no target. `create` opens a new workspace and
  requires Control over all workspaces.
- `split` opens a pane beside its target and returns the new pane's ID.
  A remote-owned target returns `unsupported_target`.
- Commands that take a target use `--pane <id>` or `--name <name>`. A name
  matches only pinned titles in the agent's scope. No match returns
  `not_found`. More than one returns `ambiguous`.
- `create` and `split` can pin the new pane's title with `--name`. When
  `split` targets a pane by name, use `--new-name` for the new title.
  A name already pinned in that workspace is refused.
- No command steals focus or raises the window, except `focus`.
- `watch` adds a long-lived stream mode on the same socket, outside today's
  one-request, five-second framing, with its own connection limit so watches
  cannot block other requests. Revocation, the global switch, or the pane
  moving or being replaced ends it.
- Run-and-wait is deferred.

### Terminal input goes through Ghostty

- `paste` calls `ghostty_surface_text`. Ghostty wraps the text in
  bracketed-paste markers only when the program has turned that mode on,
  replaces ESC and other unsafe control bytes with spaces, and never shows a
  confirmation dialog. `ghostty_surface_paste_text` is not used, because it
  can open one. Without bracketed paste, a newline arrives as Enter and can
  run a command. Control already allows that through `key`, so `paste` sends
  the text as is.
- `key` calls `ghostty_surface_key` with a fixed allowlist of terminal keys
  (Enter, Tab, Escape, arrows, Backspace, Ctrl-C, Ctrl-D and similar). Right
  before sending, it refuses any key the user's Ghostty config binds
  (`ghostty_surface_key_is_binding`), so a caller cannot fire a keybinding.
- There is no raw-byte send. Writing at the zmx daemon would bypass both
  checks and fail on panes without the command bridge.
- A local pane with no Ghostty surface yet gets one headlessly, without focus,
  by creating the surface directly. Today's headless path also waits for a zmx
  socket; only `watch` keeps that wait. On a restored pane without the bridge,
  this starts a fresh shell, the same as clicking it would, so it needs
  Control. Observe gets `unavailable` for a pane with no surface. After any
  wait, the grant, scope, target version and surface are checked again.

### The command bridge stays off by default

`read`, `paste` and `key` work on every local pane through its Ghostty surface.
Only `watch` uses the zmx typed watch attachment, so only `watch` needs the
command bridge. On a pane without it, `watch` returns a clear error. The
companion TCP and TLS relay is removed; the typed watch attachment is kept.

### Managed sessions refuse direct automation

awesoMux starts its own zmx daemons in managed mode, a launch option in the
zmx fork. The rule is fixed in the daemon and does not follow app settings.
A managed daemon:

- Always refuses automation and read-back: `Send`, `Run`, `Write`,
  `WriteSync`, client-sent `Output`, `Tail`, `History`, `Capture`, `EnvGet`,
  `DetachAll`, `Switch`, `LabelClear` and the typed interactive requests
  (`UserBatch`, `TakeOver`, `TerminalReply`, `RequestedSize`, `Downgrade`).
- Allows the typed watch role only with the watch key awesoMux gives the
  daemon at launch. The key never enters the pane's environment, so
  `awesomux-agent watch` goes through the app and follows its grants.
- Keeps open what awesoMux and a person running `amx attach` need: `Init`,
  `Input`, `Resize`, `ResizePixels`, `Detach`, `Info`, `CwdQuery`, `Kill`,
  `LabelGet`, `LabelSet` and `EnvSet`.

Grants, scope and revocation live only in the app, so there is nothing to
keep in sync with the daemons and nothing to clean up after a crash.
Standalone `amx` sessions that awesoMux did not start are unchanged.

Daemons started by an older build are not managed. awesoMux detects them
through `Info` and shows that they need a restart before the rule covers them;
it never kills a running session to apply it. The local carrier of an SSH pane
is managed like any other pane. Daemons on a remote host are outside this
rule.

## Consequences

- One path for agents, with one place to turn it off.
- The local API loses its Keychain target, broker and most of
  `LocalAPIAccessStore`; the companion package dependency goes away once the
  constants it supplies are inlined.
- Phone-only code is removed: pairing, identity, the companion settings pane,
  network address, away monitor, diagnostics, the preview cache, phone
  terminal input, the driving banner, pane rename and the
  `companion-pairing-e2e` target.
- The zmx daemon's typed watch protocol stays. The app-side watch client is
  removed with the companion and rebuilt with the `watch` command.
- `amx send`, `run`, `history`, `tail` and `capture` stop working on
  awesoMux panes. Scripts that used them move to `awesomux-agent`. Standalone
  `amx` sessions are unchanged.
- The zmx fork pin moves once for managed mode.
- Sessions started before the upgrade keep running but stay outside the rule
  until restarted.

## Supersedes

- [ADR-0041](0041-paired-device-terminal-input.md): superseded. Input is the
  Control level and goes through Ghostty, not the daemon.
- [ADR-0040](0040-live-terminal-stream.md): superseded in part. The typed watch
  attachment stays; the paired TCP/TLS stream is removed.
- [ADR-0036](0036-multi-client-terminal-leadership.md): superseded in part.
  Daemon watch and leadership stay; the paired-device grants and the
  phone-leader banner go.
- [ADR-0011](0011-persistent-session-daemon-command-bridge.md): amended. The
  bridge stays off by default, and managed sessions refuse its automation requests.
- [ADR-0035](0035-awesomux-companion-pairing.md),
  [ADR-0037](0037-sealed-push-relay.md),
  [ADR-0038](0038-phone-as-permission-decision-source.md),
  [ADR-0039](0039-read-only-device-transcripts.md) and
  [ADR-0042](0042-phone-terminals.md): deprecated while the companion is paused.
