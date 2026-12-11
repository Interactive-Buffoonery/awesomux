# 0026 — Typed workspace-pane foundation

- **Status:** Accepted (amended 2026-10-18: unused seams removed — see Amendment)
- **Date:** 2026-07-17
- **Deciders:** eD

## Context

awesoMux's workspace layout is an `indirect enum TerminalPaneLayout` with two
leaf kinds — a terminal pane and a tabbed Markdown document group — plus a split
node. Over time, per-kind behavior accreted as parallel recursions
(`removingPane` vs `removingDocumentGroup`), and the view layer decided pane
behavior by inspecting concrete payloads (`if case .documentGroup`,
`pane.executionPlan.remoteTarget != nil`, `document.isReadOnlySnapshot`).

Three planned features build directly on this layout model: named layout presets
(INT-757), pane-level reopen (#801), and a read-only artifact pane (INT-809),
with a sidebar header (INT-810) reading pane metadata. Each needs a stable seam:
presets must serialize *reusable layout intent* without live-only state; reopen
must distinguish reattaching an existing terminal from recreating a leaf; the
sidebar and artifact pane need a common leaf descriptor. Without a named model,
each feature would re-derive pane classification and risk leaking live state
(daemon session ids, file URLs, remote-cache origins) into a shared artifact.

## Decision

Formalize the existing layout into a **typed workspace-pane model** made of pure
value types, **without changing any encoded snapshot form** and without a
protocol or plugin registry (per AGENTS.md: a small set of product-owned kinds,
not third-party injection).

- **Shared leaf.** `WorkspaceLeaf` is a leaf-as-value that type-aware projections
  dispatch on — the protocol-free "shared leaf" both kinds route through.
  `TerminalPaneLayout.leaves` enumerates them.
- **Shared split rebuild.** `TerminalSplit.rebuilding(first:second:firstFraction:)`
  centralizes the split reconstruction that was copy-pasted across every
  structural mutation. Removal deliberately keeps the distinct per-kind policies
  rather than flattening them: only terminal removal defends the root "≥1 terminal"
  invariant (an auxiliary leaf can never be a workspace's sole survivor), so a
  single kind-agnostic remover would be unsafe.
- **Capabilities.** `WorkspacePaneCapabilities` exposes `localFileAccess`,
  `remoteProvenance`, `safeInputTarget`, `duplicable`, and `presetEligible` at
  layout granularity, reusing the existing `ExecutionContext` engine. Per-*tab*
  file access stays on `DocumentPane`/`ExecutionContext` and is not folded in.
- **Availability.** `PaneAvailability` (`.awaitingHydration`, `.attached`,
  `.unavailable`, `.stale`) is a pure classifier over a leaf plus its runtime
  signals. Remote/degraded/dead panes never classify as a healthy local attach.
- **Live state vs reusable layout intent.** `WorkspaceLayoutIntent` is the
  preset seam. It is produced only by the prune-and-normalize projection
  `TerminalPaneLayout.layoutIntent` (retain preset-eligible terminal leaves,
  collapse the unary splits pruning leaves, drop their fractions, reject an empty
  result) and carries an explicit attribute allowlist — split orientation/
  fraction, a user-pinned title only, and pane color. It has **no field** for a
  pane id, `TerminalSessionID`, `PaneExecutionPlan`, working directory,
  `fileURL`, `ResourceIdentity`, agent state, or remote-cache origin, so live
  state cannot leak; a golden encoded key-set test fails if a future field
  reintroduces any. Wire-format versioning of persisted presets is INT-757's
  responsibility.

## Snapshot compatibility

**No encoded form changes.** The persisted taxonomy is still the existing
`TerminalPaneLayout` Codable; the new types are derived/runtime-only and never
serialized into the session snapshot. The current schema version stays **v7**.
Existing v1–v7 migrations (agent-state fold, `.document`→`.documentGroup`, typed
remote `ResourceIdentity`, execution-plan inheritance, INT-775 fail-loud remote
decode) are unchanged. `TypedPaneSnapshotRoundTripTests` pins that a v7 snapshot
with a terminal + a document group carrying a terminal association and remote
provenance round-trips losslessly, asserting durable identity
(`terminalSessionID`, execution plan) explicitly because `Equatable` excludes it.

"Lossless" here means encode→decode equality of the durable fields before
`SessionRestoreReducer` sanitization; runtime-only field resets (liveness,
connection health, live title) are the intended, documented loss.

## Adding a workspace-pane kind

A new **persisted** leaf kind (e.g. the INT-809 artifact pane) is a localized
change — one more arm at each existing exhaustive switch, reusing the single
split renderer and the single Codable machinery. It requires **no second layout
renderer and no second persistence framework**, and it bumps the snapshot schema
(per ADR-0005). The switches have no `default` arms, so a missed site is a build
error, not a silent fallthrough.

## Consequences

- The view layer can stop re-deriving pane behavior from raw payloads; capability
  projections are the intended seam. Migrating existing view sites
  off inline checks is deliberately out of scope here (avoids churn in files with
  concurrent work) and is follow-up.
- Presets get a stable, tested seam with no live-state leakage.
- Removal keeps two per-kind policies; a future maintainer must not collapse them
  into a single kind-agnostic remover.

## Out of scope

Shipping a third pane kind, a plugin system, sidebar redesign, drag-and-drop, and
implementing the presets/reopen UIs — this ADR provides their safe model seams
only.

## Amendment (2026-10-18): unused seams removed

The seams below never gained a product caller and were removed, along with their
tests. The decision text above describes what remains.

- Removed: `WorkspacePaneKind`, `WorkspaceLeafID`, `TerminalPaneLayout.leafKind`,
  `leafIDs`, `leaf(_:)`, `removingLeaf(_:)`, `replacingLeaf(_:with:)`,
  `PaneVisibility`, `PaneClosePhase`, `PaneLifecycle`,
  `PaneRestorationRequirement`, `PaneCloseConsequence`, and
  `WorkspaceLeafDescriptor`.
- A feature that needs one of the removed seams (for example pane-level
  reopen, INT-425) should add it with its first caller.
