import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

struct SidebarGroupView: View {
    let group: SessionGroup
    let entries: [SidebarSessionEntry]
    let density: SidebarDensity
    let tint: ProjectTint
    let workspacesWithBackgroundedFloatingWork: Set<TerminalSession.ID>
    let promotedSessionID: TerminalSession.ID?
    let promotionPulseSessionID: TerminalSession.ID?
    let isCollapsed: Bool
    let isFiltering: Bool
    let displayMode: SidebarWidthMode
    let duplicateDisambiguationBySessionID: [TerminalSession.ID: SidebarDuplicateDisambiguation]
    let displayedTitles: [TerminalSession.ID: String]
    let allGroups: [SessionGroup]
    let jumpIndexBySessionID: [TerminalSession.ID: Int]
    let selectedSessionID: TerminalSession.ID?
    let onToggle: () -> Void
    let onSelect: (TerminalSession) -> Void
    let onNewSessionInGroup: () -> Void
    let onConnectViaSSH: (SessionGroup) -> Void
    let canMakeWorkspaceManaged: (TerminalSession) -> Bool
    let onMakeWorkspaceManaged: (TerminalSession) -> Void
    let onNewSessionHere: (TerminalSession) -> Void
    let onNewGroup: () -> Void
    let onRenameGroup: () -> Void
    let onSetGroupColor: (WorkspaceGroupColor?) -> Void
    /// The group's single close path: the header X, its context menu, and its
    /// VoiceOver action all route here, so the confirm-and-announce work in
    /// `closeWorkspaceGroup` can't be bypassed by one of them.
    let onCloseGroup: () -> Void
    let markSeenSessionIDs: Set<TerminalSession.ID>
    let onAcknowledge: (TerminalSession) -> Void
    let onMoveSession: (TerminalSession.ID, SessionGroup.ID, Int) -> Void
    let onMoveGroup: (Int, Int) -> Void
    let activeDragKind: SidebarDragKind?
    let activeDragID: UUID?
    let activeWorkspaceDragSourceID: TerminalSession.ID?
    let activeWorkspaceDragSourceGroupID: SessionGroup.ID?
    /// True while the active workspace drag started from a pinned tile. Gates
    /// this group's drop targets off — pinned tiles reorder only within the
    /// pinned section in v1 (`SidebarPinnedReorderDropDelegate` owns them).
    let activeDragSourceIsPinned: Bool
    let onGroupDragStarted: (SessionGroup.ID) -> UUID
    let onWorkspaceDragStarted: (TerminalSession.ID) -> UUID
    let onDragRefreshed: (SidebarDragKind) -> Void
    let onDragEnded: () -> Void
    let onDragExited: () -> Void
    /// `nil` when this group's id isn't in the parent's lookup — a stale
    /// projection or a duplicate-ID snapshot (the lookup uniques on first
    /// occurrence). When nil, Move Group actions are suppressed so we
    /// can't mutate a different group than the one the user clicked.
    /// Neighbor / owner-index uses fall back to 0 internally.
    let currentGroupIndex: Int?
    let totalGroupCount: Int

    /// Fallback index for neighbor references passed to tiles, where
    /// landing on `0` for an unresolved group is
    /// preferable to threading Optional everywhere downstream. Move Group
    /// mutation paths read `currentGroupIndex` directly and gate on non-nil.
    private var resolvedGroupIndex: Int { currentGroupIndex ?? 0 }

    let onClose: (TerminalSession) -> Void
    let onClear: (TerminalSession) -> Void
    let onRename: (TerminalSession) -> Void
    let onSetEmoji: (TerminalSession) -> Void
    let onRemoveEmoji: (TerminalSession) -> Void
    let onToggleNotificationsMute: (TerminalSession) -> Void
    let onTogglePin: (TerminalSession) -> Void
    let focusedRowTarget: FocusState<SidebarVisibleRowTarget?>.Binding
    let focusedSearchSessionID: TerminalSession.ID?
    @Binding var isKeyboardNavigating: Bool

    @State private var rowFrames: [TerminalSession.ID: CGRect] = [:]
    @State private var rowFrameCache = SidebarDragFrameCache<TerminalSession.ID>()
    @State private var workspaceDropIndex: Int?
    @State private var suppressedWorkspaceDragID: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // Read here (ungated) and passed into the tile as a compared snapshot —
    // in-tile store reads stale behind the tile's `.equatable()` gate (PR #428).
    @Environment(AppSettingsStore.self) private var appSettingsStore

    private var coordinateSpaceName: String { "sidebar-group-\(group.id.uuidString)" }

    private var otherGroups: [SessionGroup] {
        allGroups.filter { $0.id != group.id }
    }

    private var previousNeighborGroup: SessionGroup? {
        guard resolvedGroupIndex > 0 else { return nil }
        return allGroups[resolvedGroupIndex - 1]
    }

    private var nextNeighborGroup: SessionGroup? {
        guard resolvedGroupIndex < allGroups.count - 1 else { return nil }
        return allGroups[resolvedGroupIndex + 1]
    }

    var nativeRow: SidebarNativeOutlineView.Key?
    var nativeWorkspaceOffset: Int?

    @ViewBuilder
    var body: some View {
        if let nativeRow {
            switch nativeRow {
            case .group:
                headerRow.padding(.top, 10)
            case .newWorkspace:
                NewWorkspaceInGroupRow(
                    groupName: group.name,
                    verticalPadding: density.emptyGroupVerticalPadding,
                    onNewSessionInGroup: onNewSessionInGroup
                )
            case let .workspace(id):
                if let offset = nativeWorkspaceOffset, entries.indices.contains(offset), entries[offset].session.id == id {
                    LiveTitleScope(sessionID: id, reads: .everything) { titles in
                        sessionRow(entry: entries[offset], offset: offset, rowOtherGroups: otherGroups, liveTitles: titles)
                    }
                }
            }
        } else {
            groupedBody
        }
    }

    private var headerRow: some View {
        SidebarGroupHeaderRow(
            group: group,
            entries: entries,
            density: density,
            tint: tint,
            isCollapsed: isCollapsed,
            isFiltering: isFiltering,
            displayMode: displayMode,
            selectedSessionID: selectedSessionID,
            displayedTitles: displayedTitles,
            currentGroupIndex: currentGroupIndex,
            totalGroupCount: totalGroupCount,
            isDragActive: activeDragKind != nil,
            onToggle: onToggle,
            onNewSessionInGroup: onNewSessionInGroup,
            onConnectViaSSH: onConnectViaSSH,
            onNewGroup: onNewGroup,
            onRenameGroup: onRenameGroup,
            onSetGroupColor: onSetGroupColor,
            onCloseGroup: onCloseGroup,
            onMoveGroup: onMoveGroup,
            onGroupDragStarted: onGroupDragStarted,
            focusedRowTarget: focusedRowTarget,
            isKeyboardNavigating: $isKeyboardNavigating
        )
    }
}

extension SidebarGroupView {
    @ViewBuilder
    private var groupedBody: some View {
        let sessionIDs = entries.map(\.session.id)
        // Hoisted out of the tile loop below: every row passes the same value,
        // so evaluating the computed property per row rebuilt one array per
        // row — `allGroups.count` work multiplied by the row count, for a
        // result that cannot differ between rows.
        let rowOtherGroups = otherGroups
        // Reused by the frame-preference and onChange closures below so they
        // don't each rebuild the id list on every render / layout pass.
        let sessionIDSet = Set(sessionIDs)
        let dragRowFrames = rowFrameCache.frames(
            stored: rowFrames,
            isDragActive: activeDragID != nil
        )
        let structuralAnimation: Animation? =
            reduceMotion || isFiltering
            ? nil
            : .easeOut(duration: 0.14)
        let reorderPreview: SidebarWorkspaceReorderPreview<TerminalSession.ID>? =
            activeDragKind == .workspace && activeDragID != nil
                && activeWorkspaceDragSourceGroupID == group.id && !activeDragSourceIsPinned
                && !isFiltering && !isCurrentWorkspaceDragSuppressed
            ? activeWorkspaceDragSourceID.flatMap {
                SidebarWorkspaceReorderPreview(
                    sourceID: $0,
                    insertionIndex: workspaceDropIndex,
                    orderedIDs: sessionIDs,
                    frames: dragRowFrames,
                    spacing: density.sessionStackSpacing
                )
            } : nil

        VStack(alignment: .leading, spacing: density.sessionStackSpacing) {
            headerRow

            if !isCollapsed {
                VStack(spacing: density.sessionStackSpacing) {
                    ForEach(Array(entries.enumerated()), id: \.element.session.id) { offset, entry in
                        let session = entry.session
                        // Only this scope's body re-runs on a display-only
                        // title write — not the group, and not its other rows.
                        LiveTitleScope(sessionID: session.id, reads: .everything) { liveTitles in
                            sessionRow(
                                entry: entry,
                                offset: offset,
                                rowOtherGroups: rowOtherGroups,
                                liveTitles: liveTitles
                            )
                        }
                        .id(session.id)
                        .opacity(reorderPreview != nil && session.id == activeWorkspaceDragSourceID ? 0 : 1)
                        .offset(y: reorderPreview?.offsets[session.id] ?? 0)
                        .animation(structuralAnimation, value: reorderPreview?.offsets[session.id] ?? 0)
                        // Per-tile frame cache for y-hit-test. One coordinate
                        // space scoped to the group avoids cross-group
                        // ambiguity when rows are lazy-evicted. Measure outside
                        // the visual offset so preview motion cannot move hit targets.
                        .background(
                            GeometryReader { proxy in
                                Color.clear
                                    .preference(
                                        key: SidebarRowFramePreferenceKey.self,
                                        value: [session.id: proxy.frame(in: .named(coordinateSpaceName))]
                                    )
                            }
                        )
                    }
                }
                .coordinateSpace(name: coordinateSpaceName)
                .animation(structuralAnimation, value: sessionIDs)
                .onPreferenceChange(SidebarRowFramePreferenceKey.self) { frames in
                    // Keep only frames for currently-visible sessions so the
                    // y-hit-test never indexes against a stale row.
                    let visibleFrames = frames.filter { sessionIDSet.contains($0.key) }
                    rowFrameCache.update(visibleFrames)
                    // Keep the reader live so SwiftUI can coalesce preference
                    // emission; only the @State write is drag-gated to avoid
                    // idle layout invalidating this whole group again.
                    guard activeDragID != nil else { return }
                    rowFrames = visibleFrames
                }
                .onChange(of: sessionIDs) { _, _ in
                    // Filter changes / group restructures invalidate cached
                    // frames; preference reporting will repopulate them on
                    // the next layout pass.
                    rowFrames = rowFrames.filter { sessionIDSet.contains($0.key) }
                    // Clear the held drop index on any change to the session
                    // list, not only when it shrinks past the index (a
                    // same-count reorder leaves a stale-but-in-range index).
                    if workspaceDropIndex != nil {
                        setWorkspaceDropIndex(nil)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if let reorderPreview {
                        RoundedRectangle(cornerRadius: AwRadius.panel)
                            .strokeBorder(tint.hue.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                            .frame(height: reorderPreview.gapFrame.height)
                            .offset(y: reorderPreview.gapFrame.minY)
                            .animation(structuralAnimation, value: reorderPreview.gapFrame)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    } else if activeDragKind == .workspace,
                        !isFiltering,
                        let workspaceDropIndex,
                        let originY = SidebarInsertionResolver.insertionY(
                            forInsertionIndex: workspaceDropIndex,
                            orderedIDs: sessionIDs,
                            frames: dragRowFrames,
                            spacing: density.sessionStackSpacing
                        )
                    {
                        SidebarInsertionIndicator(tint: tint.hue)
                            .offset(y: originY - SidebarInsertionIndicator.height / 2)
                            .allowsHitTesting(false)
                    }
                }
                // Extend the last slot into the gutter without moving the origin used by rowFrames.
                .padding(.bottom, density.groupStackSpacing)
                // AppKit must still hit a painted destination when the source row becomes an empty gap.
                .background(Color.aw.surface.sidebar)
                .contentShape(Rectangle())
                .sidebarDrop(
                    enabled: activeDragKind == .workspace && !isFiltering,
                    delegate: SidebarWorkspaceListDropDelegate(
                        groupID: group.id,
                        sessionIDs: sessionIDs,
                        rowFrames: dragRowFrames,
                        currentInsertionIndex: workspaceDropIndex,
                        isFiltering: isFiltering,
                        activeDragKind: activeDragKind,
                        activeDragID: activeDragID,
                        activeWorkspaceDragSourceID: activeWorkspaceDragSourceID,
                        activeWorkspaceDragSourceGroupID: activeWorkspaceDragSourceGroupID,
                        activeDragSourceIsPinned: activeDragSourceIsPinned,
                        setInsertionIndex: setWorkspaceDropIndex,
                        onMoveSession: onMoveSession,
                        onDragRefreshed: onDragRefreshed,
                        onDropEnded: {
                            clearWorkspaceHoverState(suppressingCurrentDrag: true)
                            onDragEnded()
                        },
                        onDropExited: onDragExited
                    )
                )
                // Reclaim the space: keeping the reported frame identical means
                // collapsed groups keep their gutter (their tile stack isn't
                // rendered at all) and SidebarGroupFramePreferenceKey still
                // reports unchanged group frames, so group-reorder midY flip
                // points don't move.
                .padding(.bottom, -density.groupStackSpacing)
            }
        }
        .onChange(of: activeDragKind) { _, kind in
            if kind != .workspace {
                clearWorkspaceHoverState()
            }
        }
        .onChange(of: activeDragID) { _, dragID in
            if dragID != nil {
                rowFrames = rowFrameCache.frames(stored: rowFrames, isDragActive: true)
            }
            if dragID != suppressedWorkspaceDragID {
                suppressedWorkspaceDragID = nil
            }
        }
        .onChange(of: isFiltering) { _, filtering in
            if filtering {
                clearWorkspaceHoverState()
            }
        }
    }
}

extension SidebarGroupView {

    private func setWorkspaceDropIndex(_ index: Int?) {
        let next = activeDragID != nil && !isCurrentWorkspaceDragSuppressed ? index : nil
        if workspaceDropIndex != next {
            workspaceDropIndex = next
        }
    }

    private func clearWorkspaceHoverState(suppressingCurrentDrag: Bool = false) {
        if suppressingCurrentDrag, let activeDragID {
            suppressedWorkspaceDragID = activeDragID
        }
        workspaceDropIndex = nil
    }

    private var isCurrentWorkspaceDragSuppressed: Bool {
        activeDragID != nil && activeDragID == suppressedWorkspaceDragID
    }

    @ViewBuilder
    private func sessionRow(
        entry: SidebarSessionEntry,
        offset: Int,
        rowOtherGroups: [SessionGroup],
        liveTitles: LiveTitles
    ) -> some View {
        let session = entry.session
        SidebarSessionTile(
            session: session,
            canMarkSeen: markSeenSessionIDs.contains(session.id),
            match: entry.match,
            tint: tint,
            isActive: selectedSessionID == session.id,
            displayMode: displayMode,
            isKeyboardFocused: focusedRowTarget.wrappedValue == .session(session.id),
            showsSearchFocusCue: focusedSearchSessionID == session.id,
            jumpIndex: jumpIndexBySessionID[session.id],
            hasBackgroundedFloatingWork:
                workspacesWithBackgroundedFloatingWork.contains(session.id),
            isPromotedInsertion: promotedSessionID == session.id,
            isPromotionPulseActive: promotionPulseSessionID == session.id,
            isFiltering: isFiltering,
            duplicateDisambiguation:
                duplicateDisambiguationBySessionID[session.id],
            indexInGroup: offset,
            sessionCountInGroup: entries.count,
            previousNeighborGroup: previousNeighborGroup,
            nextNeighborGroup: nextNeighborGroup,
            otherGroups: rowOtherGroups,
            verticalPadding: density.sessionTileVerticalPadding,
            tintedHighContrast: appSettingsStore.appearance.value.tintedHighContrast,
            alwaysShowJumpNumbers: appSettingsStore.appearance.value.alwaysShowJumpNumbers,
            onSelect: {
                onSelect(session)
            },
            onNewSessionHere: {
                onNewSessionHere(session)
            },
            onAcknowledge: {
                onAcknowledge(session)
            },
            onMoveWithinGroup: { newIndex in
                onMoveSession(session.id, group.id, newIndex)
            },
            onMoveToGroup: { destinationGroupID in
                onMoveSession(session.id, destinationGroupID, SessionStore.appendIndex)
            },
            onClose: {
                onClose(session)
            },
            onClear: {
                onClear(session)
            },
            onRename: {
                onRename(session)
            },
            onSetEmoji: { onSetEmoji(session) },
            onRemoveEmoji: { onRemoveEmoji(session) },
            canMakeWorkspaceManaged: canMakeWorkspaceManaged(session),
            onMakeWorkspaceManaged: {
                onMakeWorkspaceManaged(session)
            },
            onToggleNotificationsMute: {
                onToggleNotificationsMute(session)
            },
            isPinned: false,
            onTogglePin: {
                onTogglePin(session)
            },
            onDragStarted: {
                onWorkspaceDragStarted(session.id)
            },
            onDragEnded: onDragEnded,
            focusedRowTarget: focusedRowTarget,
            isKeyboardNavigatingValue: isKeyboardNavigating,
            liveTitles: liveTitles,
            isKeyboardNavigating: $isKeyboardNavigating
        )
        .equatable()
        .modifier(SidebarPaneDropTarget(sessionID: session.id, displayMode: displayMode))
    }
}
