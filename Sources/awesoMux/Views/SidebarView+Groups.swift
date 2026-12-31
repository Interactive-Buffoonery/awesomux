import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import Foundation
import SwiftUI
import UniformTypeIdentifiers

extension SidebarView.WorkspaceList {
    var groupRenderer: @MainActor (SidebarGroupEntry) -> SidebarGroupView {
        // Precompute group→index map once per render so SidebarGroupView's
        // currentGroupIndex parameter is O(1) instead of O(N) per ForEach
        // iteration (was O(N²) over the whole sidebar).
        //
        // `uniquingKeysWith:` (not `uniqueKeysWithValues:`) so a corrupted
        // snapshot with duplicate group IDs doesn't trap fatally at render
        // time — we keep the first occurrence (the one rendered first in
        // the sidebar) and ignore later collisions.
        let groupIndexLookup: [SessionGroup.ID: Int] = Dictionary(
            sidebar.sessionStore.groups.enumerated().map { ($0.element.id, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )

        return { entry in
            SidebarGroupView(
                group: entry.group,
                entries: entry.sessions,
                density: density,
                tint: ProjectTint(
                    group: entry.group,
                    index: entry.unfilteredIndex
                ),
                workspacesWithBackgroundedFloatingWork: sidebar.workspacesWithBackgroundedFloatingWork,
                promotedSessionID: sidebar.promotedSessionID,
                promotionPulseSessionID: sidebar.promotionPulseSessionID,
                // Force-expand groups while a filter is active so
                // matched sessions don't hide under a collapsed
                // header — phantom counts confuse search users.
                isCollapsed: !isFiltering
                    && sidebar.collapsedGroupIDs.contains(entry.group.id),
                isFiltering: isFiltering,
                displayMode: sidebar.displayMode,
                duplicateDisambiguationBySessionID:
                    duplicateDisambiguationBySessionID,
                displayedTitles: displayedTitles,
                allGroups: sidebar.sessionStore.groups,
                jumpIndexBySessionID: jumpIndexBySessionID,
                selectedSessionID: sidebar.sessionStore.selectedSessionID,
                onToggle: {
                    sidebar.toggleGroup(entry.group.id)
                },
                onSelect: sidebar.selectSession,
                onNewSessionInGroup: {
                    sidebar.createSession {
                        sidebar.sessionStore.addSession(groupName: entry.group.name)
                    }
                },
                onConnectViaSSH: sidebar.onConnectViaSSH,
                canMakeWorkspaceManaged: sidebar.canMakeWorkspaceManaged,
                onMakeWorkspaceManaged: sidebar.onMakeWorkspaceManaged,
                onNewSessionHere: { session in
                    sidebar.createSession {
                        sidebar.sessionStore.addSession(
                            workingDirectory: session.workingDirectory,
                            groupName: entry.group.name
                        )
                    }
                },
                onNewGroup: sidebar.onNewWorkspaceGroup,
                onRenameGroup: {
                    sidebar.onRenameWorkspaceGroup(entry.group)
                },
                onSetGroupColor: { color in
                    sidebar.sessionStore.setGroupColor(id: entry.group.id, color: color)
                },
                onCloseGroup: {
                    sidebar.onCloseWorkspaceGroup(entry.group)
                },
                markSeenSessionIDs: markSeenSessionIDs,
                onAcknowledge: { session in
                    sidebar.sessionStore.markWorkspaceSeen(id: session.id)
                },
                onMoveSession: { sessionID, groupID, index in
                    sidebar.moveSession(
                        sessionID,
                        toGroupID: groupID,
                        atIndex: index
                    )
                },
                onMoveGroup: sidebar.moveGroup(fromIndex:toIndex:),
                activeDragKind: sidebar.activeDragKind ?? sidebar.nativeDragKind,
                activeDragID: sidebar.activeDragID,
                activeWorkspaceDragSourceID: sidebar.activeWorkspaceDragSourceID,
                activeWorkspaceDragSourceGroupID: sidebar.activeWorkspaceDragSourceGroupID,
                activeDragSourceIsPinned: sidebar.activeWorkspaceDragSourceWasPinned,
                onGroupDragStarted: sidebar.beginGroupDrag,
                onWorkspaceDragStarted: sidebar.beginWorkspaceDrag,
                onDragRefreshed: sidebar.refreshSidebarDrag,
                onDragEnded: sidebar.clearSidebarDragState,
                onDragExited: sidebar.scheduleSidebarDragStateClear,
                // Pass the raw Optional — SidebarGroupView gates
                // Move Group actions on non-nil to prevent the
                // wrong-row mutation that would otherwise result
                // from a duplicate-ID snapshot (the `?? 0`
                // fallback would route both occurrences' move
                // actions to the FIRST occurrence's index).
                currentGroupIndex: groupIndexLookup[entry.group.id],
                totalGroupCount: sidebar.sessionStore.groups.count,
                onClose: {
                    sidebar.onCloseWorkspace(
                        SidebarView.workspaceActionSession($0, title: displayedTitles[$0.id])
                    )
                },
                onClear: {
                    sidebar.onClearWorkspace(
                        SidebarView.workspaceActionSession($0, title: displayedTitles[$0.id])
                    )
                },
                onRename: {
                    sidebar.onRenameWorkspace($0)
                },
                onSetEmoji: sidebar.onSetWorkspaceEmoji,
                onRemoveEmoji: sidebar.onRemoveWorkspaceEmoji,
                onToggleNotificationsMute: { session in
                    sidebar.sessionStore.setNotificationsMuted(
                        id: session.id,
                        muted: !session.notificationsMuted
                    )
                },
                onTogglePin: { session in
                    sidebar.sessionStore.togglePin(sessionID: session.id)
                },
                focusedRowTarget: sidebar.$focusedRowTarget,
                focusedSearchSessionID: sidebar.focusedSearchSessionID,
                isKeyboardNavigating: sidebar.$isKeyboardNavigating
            )
        }
    }

    var attentionSection: some View {
        SidebarAttentionSectionView(
            attention: snapshot.attention,
            density: density,
            displayMode: sidebar.displayMode,
            isFiltering: isFiltering,
            selectedSessionID: sidebar.sessionStore.selectedSessionID,
            allGroups: sidebar.sessionStore.groups,
            jumpIndexBySessionID: jumpIndexBySessionID,
            workspacesWithBackgroundedFloatingWork: sidebar.workspacesWithBackgroundedFloatingWork,
            duplicateDisambiguationBySessionID: duplicateDisambiguationBySessionID,
            markSeenSessionIDs: markSeenSessionIDs,
            actions: sidebar.liftedRowActions(displayedTitles: displayedTitles),
            onWorkspaceDragStarted: sidebar.beginWorkspaceDrag,
            onDragEnded: sidebar.clearSidebarDragState,
            focusedRowTarget: sidebar.$focusedRowTarget,
            focusedSearchSessionID: sidebar.focusedSearchSessionID,
            isKeyboardNavigating: sidebar.$isKeyboardNavigating
        )
    }

    var pinnedSection: some View {
        SidebarPinnedSectionView(
            pinned: snapshot.pinned,
            density: density,
            displayMode: sidebar.displayMode,
            isFiltering: isFiltering,
            selectedSessionID: sidebar.sessionStore.selectedSessionID,
            allGroups: sidebar.sessionStore.groups,
            jumpIndexBySessionID: jumpIndexBySessionID,
            workspacesWithBackgroundedFloatingWork: sidebar.workspacesWithBackgroundedFloatingWork,
            duplicateDisambiguationBySessionID: duplicateDisambiguationBySessionID,
            markSeenSessionIDs: markSeenSessionIDs,
            actions: sidebar.liftedRowActions(displayedTitles: displayedTitles),
            onMovePinned: { fromIndex, toIndex in
                sidebar.movePinnedSession(
                    fromIndex: fromIndex,
                    toIndex: toIndex,
                    displayedTitles: displayedTitles
                )
            },
            onWorkspaceDragStarted: sidebar.beginWorkspaceDrag,
            activeDragKind: sidebar.activeDragKind,
            activeDragID: sidebar.activeDragID,
            activeWorkspaceDragSourceID: sidebar.activeWorkspaceDragSourceID,
            onDragRefreshed: sidebar.refreshSidebarDrag,
            onDragEnded: sidebar.clearSidebarDragState,
            onDragExited: sidebar.scheduleSidebarDragStateClear,
            focusedRowTarget: sidebar.$focusedRowTarget,
            focusedSearchSessionID: sidebar.focusedSearchSessionID,
            isKeyboardNavigating: sidebar.$isKeyboardNavigating
        )
    }
}
