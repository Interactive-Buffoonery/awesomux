# awesoMux — context

Shared vocabulary for UI names that map to types without a single owning doc
comment. Project rules: [AGENTS.md](AGENTS.md). Decisions: `docs/adr/`.

| Term | Meaning |
|---|---|
| **Workspace group** | `SessionGroup` — named sidebar folder containing ordered sessions. |
| **Session** | `TerminalSession` — one sidebar row; owns agent metadata and a tree of panes (splits). |
| **Workspace tree** | The `SessionGroup -> TerminalSession -> TerminalPaneLayout` hierarchy. |
| **Pane** | `TerminalPane` — one terminal slot; backed by a libghostty surface when attached. |
| **Document pane** | `DocumentPane` — Markdown viewer leaf; never the only pane in a workspace. |
| **Execution location** | `ExecutionLocation` — local or SSH-host identity. A pane's `PaneExecutionPlan` is authoritative; a group's `RemoteTarget` only seeds new panes and migrates legacy snapshots. |
| **Resource identity** | `ResourceIdentity` — an execution location plus a path. Equal path strings on different hosts identify different resources. |
| **Shell activity** | Runtime-only busy/idle signal derived from Ghostty prompt markers after the first prompt; debounced, not persisted, separate from quit confirmation. |
| **Session snapshot** | On-disk JSON (`Application Support/…/session-state.json`) of groups, layout, and selection for restore. |
| **Feedback report** | A user-initiated support message with diagnostics shown in an editable email draft before anything is sent. |
