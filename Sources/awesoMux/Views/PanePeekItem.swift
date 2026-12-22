import AwesoMuxBridgeProtocol
import AwesoMuxCore
import DesignSystem

/// One row in the multi-pane peek card. A flat, pre-computed value so the card
/// never re-walks `session.layout` in `body`. Each field is sourced from the
/// pane's own agent state so a needy pane never paints its calm sibling needy.
struct PanePeekItem: Identifiable, Equatable {
    let id: TerminalPane.ID
    let paneNumber: Int?
    let title: String
    let agent: AwAgentIcon
    /// The pane's agent kind, spoken in the VoiceOver jump-action label so a
    /// per-pane action distinguishes Codex from Claude — matching what the
    /// tile's own `rowAccessibilityLabel` carries (the icon alone is silent).
    let agentShortName: String
    let state: AwState
    let unread: Int
    let isActive: Bool
    let remoteHost: String?

    var isRemote: Bool { remoteHost != nil }
}

extension PanePeekItem {
    var destinationLabel: String {
        if let paneNumber {
            return String(localized: "pane \(paneNumber), \(title)")
        }
        return String(localized: "tab \(title)")
    }

    /// `liveTitles` supplies the displayed titles for callers that render
    /// inside a `LiveTitleScope`; without it the peek would name whatever the
    /// last `groups` publish left in `session` (issue #311).
    static func items(
        for session: TerminalSession,
        liveTitles: LiveTitles = .unavailable
    ) -> [PanePeekItem] {
        session.panes.map { pane in
            PanePeekItem(
                id: pane.id,
                paneNumber: session.layout.visiblePaneNumber(for: pane.id),
                title: PaneTitleBarView.displayTitle(
                    title: liveTitles.paneTitle(for: pane),
                    workingDirectory: pane.workingDirectory
                ),
                agent: pane.agentKind.awAgentIcon,
                agentShortName: pane.agentKind.shortName,
                state: pane.effectiveChromeState.awState,
                unread: pane.unreadNotificationCount,
                isActive: pane.id == session.activePaneID,
                remoteHost: pane.remotePresentationHost
            )
        }
    }
}
