# 0045 — Terminal tabs in workspace layouts

- **Status:** Accepted
- **Date:** 2026-12-21
- **Deciders:** Sarah

## Context

[ADR 0026](0026-typed-workspace-pane-foundation.md) models each workspace as a
split tree containing terminals and an optional group of document tabs. A
workspace also needs to retain terminal processes when their tabs are hidden.

## Decision

Keep one tab group per workspace. A group stores ordered document and terminal
entries with stable IDs. Its selection identifies either kind of entry. The
Files browser can use an empty runtime group, which is pruned before encoding.
A later side-by-side action can move a terminal from the group into an ordinary
split.

The existing terminal enumeration and lookup include hidden tabs. Surface
retention, daemon state, agent status and process warnings use that complete
set. Visible terminals are split-tree terminals and the selected terminal
entry, if any. Focus traversal and visible pane counts use this set.
Split-tree queries exclude every grouped terminal. Structural operations such
as split, swap and resize use these queries.

Pane, document and group IDs share a namespace within the layout. A non-empty
group has a valid selection, and an active terminal within a group is selected.
Every workspace has at least one split-tree terminal. If the last such terminal
is removed, promote the selected terminal tab or the first terminal tab in
order. Preserve its identity and remove the group when it runs out of entries.
If there is no terminal tab to promote, closing the last terminal closes the
workspace.

## Snapshot compatibility

Extend [session snapshots](0005-session-persistence-json-snapshot.md)
with schema v8. Choose v8 when any saved workspace or unexpired recently closed
workspace contains a terminal tab. Other snapshots use the existing v7
representation. Document entries retain their plain encoding. Each terminal
entry wraps its pane under a `terminal` key. Decode recovers individual bad
entries and retains the order of surviving tabs. Restore folds multiple groups
in tree order and remaps terminal associations after identity repair.

Before replacing a valid earlier snapshot with v8, save a private copy of the
original bytes beside the live snapshot. Use the shared writer for scheduled
saves and termination. A backup failure keeps the original live file in place.

## Consequences

Hidden terminals remain part of the workspace's process and surface ownership.
Older releases can still open v7 snapshots. The private pre-upgrade archive
provides a v7-or-earlier snapshot after the first v8 save.
