import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension SidebarGroupView {

    func setWorkspaceDropIndex(_ index: Int?) {
        let next = activeDragID != nil && !isCurrentWorkspaceDragSuppressed ? index : nil
        if workspaceDropIndex != next {
            workspaceDropIndex = next
        }
    }

    func clearWorkspaceHoverState(suppressingCurrentDrag: Bool = false) {
        if suppressingCurrentDrag, let activeDragID {
            suppressedWorkspaceDragID = activeDragID
        }
        workspaceDropIndex = nil
    }

    var isCurrentWorkspaceDragSuppressed: Bool {
        activeDragID != nil && activeDragID == suppressedWorkspaceDragID
    }

    @ViewBuilder
    func sessionRow(
        entry: SidebarSessionEntry,
        offset: Int,
        rowOtherGroups: [SessionGroup],
        liveTitles: LiveTitles
    ) -> some View {
        let session = entry.session
        SidebarSessionRow(
            session: session,
            canMarkSeen: markSeenSessionIDs.contains(session.id),
            match: entry.match,
            tint: tint,
            isActive: selectedSessionID == session.id,
            displayMode: displayMode,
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
            actions: sessionActions,
            onMoveWithinGroup: { onMoveSession(session.id, group.id, $0) },
            isPinned: false,
            onWorkspaceDragStarted: onWorkspaceDragStarted,
            onDragEnded: onDragEnded,
            focusedRowTarget: focusedRowTarget,
            liveTitles: liveTitles,
            isKeyboardNavigating: $isKeyboardNavigating
        ).tile
    }

    private var sessionActions: SidebarSessionActions {
        SidebarSessionActions(
            onSelect: onSelect,
            onTogglePin: onTogglePin,
            onClose: onClose,
            onClear: onClear,
            onRename: onRename,
            onSetEmoji: onSetEmoji,
            onRemoveEmoji: onRemoveEmoji,
            onAcknowledge: onAcknowledge,
            onToggleNotificationsMute: onToggleNotificationsMute,
            canMakeWorkspaceManaged: canMakeWorkspaceManaged,
            onMakeWorkspaceManaged: onMakeWorkspaceManaged,
            onNewSessionHere: onNewSessionHere,
            onMoveToGroup: { onMoveSession($0, $1, SessionStore.appendIndex) }
        )
    }
}
