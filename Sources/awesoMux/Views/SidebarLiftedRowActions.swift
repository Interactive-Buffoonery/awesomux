import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

/// Grouped, Pinned and Needs Attention rows share workspace actions. Each section owns
/// its keyboard focus, drag behavior and ordering.
struct SidebarSessionActions {
    let onSelect: (TerminalSession) -> Void
    let onTogglePin: (TerminalSession) -> Void
    let onClose: (TerminalSession) -> Void
    let onClear: (TerminalSession) -> Void
    let onRename: (TerminalSession) -> Void
    let onSetEmoji: (TerminalSession) -> Void
    let onRemoveEmoji: (TerminalSession) -> Void
    let onAcknowledge: (TerminalSession) -> Void
    let onToggleNotificationsMute: (TerminalSession) -> Void
    let canMakeWorkspaceManaged: (TerminalSession) -> Bool
    let onMakeWorkspaceManaged: (TerminalSession) -> Void
    let onNewSessionHere: (TerminalSession) -> Void
    let onMoveToGroup: (TerminalSession.ID, SessionGroup.ID) -> Void
}

@MainActor
struct SidebarSessionRow {
    let session: TerminalSession
    let canMarkSeen: Bool
    let match: SessionMatch?
    let tint: ProjectTint
    let isActive: Bool
    let displayMode: SidebarWidthMode
    let showsSearchFocusCue: Bool
    let jumpIndex: Int?
    let hasBackgroundedFloatingWork: Bool
    var isPromotedInsertion = false
    var isPromotionPulseActive = false
    let isFiltering: Bool
    let duplicateDisambiguation: SidebarDuplicateDisambiguation?
    let indexInGroup: Int
    let sessionCountInGroup: Int
    var previousNeighborGroup: SessionGroup?
    var nextNeighborGroup: SessionGroup?
    let otherGroups: [SessionGroup]
    let verticalPadding: CGFloat
    let tintedHighContrast: Bool
    let alwaysShowJumpNumbers: Bool
    var canReorderWithinGroup = true
    let actions: SidebarSessionActions
    let onMoveWithinGroup: (Int) -> Void
    let isPinned: Bool
    var originGroupPhrase: String?
    let onWorkspaceDragStarted: (TerminalSession.ID) -> UUID
    let onDragEnded: () -> Void
    let focusedRowTarget: FocusState<SidebarVisibleRowTarget?>.Binding
    let liveTitles: LiveTitles
    let isKeyboardNavigating: Binding<Bool>

    var tile: some View {
        SidebarSessionTile(
            session: session,
            canMarkSeen: canMarkSeen,
            match: match,
            tint: tint,
            isActive: isActive,
            displayMode: displayMode,
            isKeyboardFocused: focusedRowTarget.wrappedValue == .session(session.id),
            showsSearchFocusCue: showsSearchFocusCue,
            jumpIndex: jumpIndex,
            hasBackgroundedFloatingWork: hasBackgroundedFloatingWork,
            isPromotedInsertion: isPromotedInsertion,
            isPromotionPulseActive: isPromotionPulseActive,
            isFiltering: isFiltering,
            duplicateDisambiguation: duplicateDisambiguation,
            indexInGroup: indexInGroup,
            sessionCountInGroup: sessionCountInGroup,
            previousNeighborGroup: previousNeighborGroup,
            nextNeighborGroup: nextNeighborGroup,
            otherGroups: otherGroups,
            verticalPadding: verticalPadding,
            tintedHighContrast: tintedHighContrast,
            alwaysShowJumpNumbers: alwaysShowJumpNumbers,
            canReorderWithinGroup: canReorderWithinGroup,
            onSelect: { actions.onSelect(session) },
            onNewSessionHere: { actions.onNewSessionHere(session) },
            onAcknowledge: { actions.onAcknowledge(session) },
            onMoveWithinGroup: onMoveWithinGroup,
            onMoveToGroup: { destinationGroupID in
                actions.onMoveToGroup(session.id, destinationGroupID)
            },
            onClose: { actions.onClose(session) },
            onClear: { actions.onClear(session) },
            onRename: { actions.onRename(session) },
            onSetEmoji: { actions.onSetEmoji(session) },
            onRemoveEmoji: { actions.onRemoveEmoji(session) },
            canMakeWorkspaceManaged: actions.canMakeWorkspaceManaged(session),
            onMakeWorkspaceManaged: { actions.onMakeWorkspaceManaged(session) },
            onToggleNotificationsMute: { actions.onToggleNotificationsMute(session) },
            isPinned: isPinned,
            onTogglePin: { actions.onTogglePin(session) },
            originGroupPhrase: originGroupPhrase,
            onDragStarted: { onWorkspaceDragStarted(session.id) },
            onDragEnded: onDragEnded,
            focusedRowTarget: focusedRowTarget,
            isKeyboardNavigatingValue: isKeyboardNavigating.wrappedValue,
            liveTitles: liveTitles,
            isKeyboardNavigating: isKeyboardNavigating
        )
        .equatable()
        .modifier(SidebarPaneDropTarget(sessionID: session.id, displayMode: displayMode))
    }
}
