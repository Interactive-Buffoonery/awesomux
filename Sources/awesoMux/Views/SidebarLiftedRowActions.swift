import AwesoMuxCore

/// Pinned and Needs Attention share workspace actions. Each section owns
/// its keyboard focus, drag behavior and ordering.
struct SidebarLiftedRowActions {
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
