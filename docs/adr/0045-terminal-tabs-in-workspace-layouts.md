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
Show Side by Side displays one selected tab below a split-tree terminal.
The entry stays in the group at its original index. An optional companion
value records the tab ID, the anchor terminal ID and the split fraction.
Move Back to Tabs restores the entry to the strip and selects it.
When Terminal Browser is selected, Show Side by Side moves the issue tab
first or another tab below the terminal. Terminal Browser stays selected
during both operations.

The existing terminal enumeration and lookup include hidden tabs. Surface
retention, daemon state, agent status and process warnings use that complete
set. Visible terminals are split-tree terminals and the selected terminal
entry and companion terminal, if present. Focus traversal and visible pane
counts use this set.
Split-tree queries exclude every grouped terminal. Structural operations such
as split, swap and resize use these queries.

Pane, document and group IDs share a namespace within the layout. A non-empty
group has a valid strip selection. A focused grouped terminal is either the
selected strip tab or the companion. Closing the anchor or leaving fewer than
two entries returns the companion to the strip.
When the last split-tree terminal is removed, promote the selected shell
tab, the first other shell tab in the strip, or a companion shell tab.
Preserve its identity and remove the group when it runs out of entries.
A remaining Terminal Browser tab keeps the workspace open as a tab group.
From this group, a new shell tab can join the group or a shell split can
open beside it. Closing the last browser in the group promotes a remaining
shell tab if the group still has no split-tree terminal.
Otherwise, when no terminal tab remains to promote, close the workspace.

## Snapshot compatibility

Extend [session snapshots](0005-session-persistence-json-snapshot.md)
with schema v8. Choose v8 when any saved workspace or unexpired recently closed
workspace contains a terminal tab, GitHub issue tab or Terminal Browser pane
in a split. Other snapshots use the existing v7 representation. Document entries retain their plain encoding. Each terminal
entry wraps its pane under a `terminal` key. Decode recovers individual bad
entries and retains the order of surviving tabs. Restore folds multiple groups
in tree order and remaps terminal associations after identity repair.
The optional companion key works in both v7 and v8. Older builds ignore it
and draw the tab in the strip. A malformed companion value is discarded
while the entries and their order are retained.

Issue tabs save their provider identity and scroll position. The v0.33.2 reader
decodes unknown generated document kinds as `.unknown` and discards their
unrecognized fields when it saves. Writing issue tabs in v8 protects those
fields during rollback to a v7 reader.

Before replacing a valid earlier snapshot with v8, save a private copy of the
original bytes beside the live snapshot. Use the shared writer for scheduled
saves and termination. A backup failure keeps the original live file in place.

## Consequences

Hidden terminals remain part of the workspace's process and surface ownership.
Older releases can still open v7 snapshots. The private pre-upgrade archive
provides a v7-or-earlier snapshot after the first v8 save.
