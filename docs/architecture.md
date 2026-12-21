# awesoMux — architecture

Product direction and the agent-state visual contract. Code and [ADRs](adr/) own everything else. The workspace layout decisions cover [typed panes](adr/0026-typed-workspace-pane-foundation.md) and [terminal tabs](adr/0045-terminal-tabs-in-workspace-layouts.md). See also [Ghostty integration](ghostty-integration.md), the [agent runtime side channel](agent-runtime-side-channel.md), [shortcuts](shortcuts.md), [consent text](consent-text.md), and [`AGENTS.md`](../AGENTS.md).

## Product goals

1. Native Swift macOS terminal that feels as fast as Ghostty.
2. Vertical sidebar of workspaces as the primary navigation surface (organized into workspace groups).
3. First-class agent UX across providers (Claude Code, Codex, Grok, OpenCode, Pi, and others), with local and SSH-remote workspaces ([ADR 0023](adr/0023-remote-workspace-architecture.md)).
4. MIT throughout — vendored upstream is MIT-only; no GPL inheritance (see [`AGENTS.md`](../AGENTS.md)).

## Non-goals (current direction)

- Cross-platform shipping — **macOS 15+** only. The Linux build is a remote helper, not an app.
- A third-party plugin system — pane kinds are a closed, product-owned set ([ADR 0026](adr/0026-typed-workspace-pane-foundation.md)), and each agent integration is product-owned.

The [Terminal Browser integration](adr/0046-terminal-browser-trust.md) connects
an explicitly enabled external executable through a private local socket.


## Design references

Native UI work should follow the shipped SwiftUI/AppKit patterns and shared tokens under [`Sources/DesignSystem/`](../Sources/DesignSystem/). Ghostty's own `macos/Sources/Ghostty/` tree is the upstream reference for Cocoa + libghostty patterns (MIT); attribute ported patterns.

### Dialogs and feedback

Use SwiftUI sheets with `dialogSurface` for editing. Keep validation and recovery beside the draft. For app-owned windows outside the scene, apply `dialogAppearance()` to the hosted root so the theme, accent, font and scale follow Settings. Use `AppDialog.notice` for selectable, nonblocking results. Each window keeps its latest notice until dismissal.

Use `AwDecisionFooter` for a sensitive two-way choice. Put Cancel before the confirmation and give Cancel initial focus. Return and Escape decline, while Command-Return or Command–keypad Enter accepts. Keep the target and consequences readable above the actions. A three-way permission prompt needs separate controls and no approval shortcut. The caller owns the target, checks its validity again before acting, and treats a closed window or cancelled task as dismissal.

Keep native file panels, macOS permissions, quit and shutdown, recovery and conflict choices, unresponsive-engine recovery and the suspicious-link comparison. A file opened before the workspace exists still needs an app-modal decision. Close Pane and Close Workspace use app-modal decisions. Other synchronous close warnings retain their native presenter and keyboard policy.

## Agent state visual contract

`AgentState` is the vocabulary for agent execution and attention. Shell command activity is tracked separately, so a live login shell does not read as an agent in `running`.

| State | Meaning | Visual contract | Notification behavior |
| --- | --- | --- | --- |
| `idle` | No agent attached / shell-only session at rest. | No agent-tile status badge; absence is the quiet idle signal in expanded and collapsed sidebar presentations. | Never notifies. |
| `running` | Agent attached with no recent activity; not raw shell-process liveness. | Quiet idle dot. | Never notifies. |
| `waiting` | Agent/session is alive but awaiting the next user turn; no work in flight. | Quiet blue pause indicator, distinct without color alone. | State itself is quiet, but an unfocused turn-completion event can increment unread / notify while remaining visually `waiting`. |
| `thinking` | Tool call or model response in flight. | Mauve activity indicator. | Never notifies. |
| `output` | Fresh stdout or visible progress in the recent-output window. | Green output indicator. | Never notifies by default. |
| `needsAttention` | An attention overlay; the raw reason distinguishes explicit permission/input from a generic notification. | Peach loud pulse. | Increments unread and may drive user notifications. |
| `done` | Agent finished cleanly. | Teal check. | Does not notify; completion is not an interruption. |
| `error` | An error signal, including a denied operation; not necessarily a crash. | Red error mark. | Does not notify; error states already have loud in-app chrome. |
