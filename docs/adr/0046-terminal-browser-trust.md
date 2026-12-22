# 0046 — Trust an external Terminal Browser executable

- **Status:** Accepted
- **Date:** 2026-12-21
- **Deciders:** Sarah

## Context

Terminal Browser is a separate application that runs inside a terminal. First
launch can change editor preferences and add an agent skill. People need a
way to connect an existing installation without running it during discovery.

## Decision

awesoMux checks file metadata at the default installation path and the two
standard Homebrew bin paths. It checks that the resolved target is a regular,
executable file. Looking for a copy, choosing a file and opening documentation
do not run Terminal Browser. The user explicitly enables the integration after
reviewing the disclosure. An enabled path in hand-written TOML also authorizes
the integration.

The bridge checks the configured executable again for a split and checks that
the caller requests the same resolved executable. Keep the approved Homebrew
bin symlink as the setting and validate its target after upgrades. Replace the
bridge when that target changes. If the approved executable disappears or stops
being valid, show it as unavailable. Discovery cannot replace an approved path.

Disabling removes the enabled key, saves the path separately, stops accepting
requests and cancels pending launches. Existing browser panes keep running.
New shell terminals can receive the socket path while the integration is enabled.

Opening from awesoMux or selecting Reopen checks the approved executable
before a direct Ghostty launch. Browser panes cannot attach to the daemon.
Opening and reopening require a local pane. A direct browser can run beside a
daemon-backed shell and stops when the app quits. Command-line splits require
a direct local shell and background sessions turned off.
A setup sheet captures its source pane and workspace and consumes the request
once after enabling. Cancellation or loss of the source invalidates it.

The layout stores the browser role and a fixed title. It can also store an
HTTP or HTTPS origin for exactly localhost, 127.0.0.1 or [::1]. Startup
commands, external addresses and URL paths or queries are transient.
Restored browsers stay stopped until an explicit reopen or local link click.

Local terminal links use the same URL safety checks as other terminal links.
To open a new page in a running browser, awesoMux runs the approved executable
with `ls --all --json`. Exactly one listed browser must match the pane’s
terminal device. awesoMux sends `new-tab --browser <key> <url>` to that browser.
Both commands have bounded time and output. A failed or uncertain open is never
retried automatically. The full URL is transient, including during setup, and
is excluded from layout snapshots and app diagnostics. Opening a new page does
not change the pane’s saved launch origin.

Users install, update or remove Terminal Browser through Homebrew or upstream.
awesoMux only detects, enables and disables it. Upstream owns its browser data,
first-launch behavior and reporting settings. We considered an app-managed
verified installer and declined it because maintaining and validating the
distribution path would be ongoing work.

## Consequences

Users can manage the connection without a relaunch. Existing TOML works, and
older awesoMux builds see a disabled connection as unconfigured. Terminals
already open when the bridge starts or is replaced need a new terminal to use
the new socket. Background sessions cannot use the local split integration.
