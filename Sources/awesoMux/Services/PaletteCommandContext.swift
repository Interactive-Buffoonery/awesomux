import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import Foundation
import UnicodeHygiene

func closePaneTitle(for session: TerminalSession?) -> String {
    if let session, session.layout.firstDocumentGroup?.selectedTerminal?.id == session.activePaneID {
        return String(localized: "Close Terminal Tab")
    }
    return session?.layout.paneCount == 1 ? String(localized: "Close Workspace") : String(localized: "Close Pane")
}

@MainActor
struct PaletteCommandContext {
    let sessionStore: SessionStore
    let availability: PaletteCommandAvailability
    let actions: PaletteAppActions
    let workspaceCount: Int
    let selected: TerminalSession?
    let presentedSelectedTitle: String?

    init(sessionStore: SessionStore, availability: PaletteCommandAvailability, actions: PaletteAppActions, selectedWorkspaceTitle: String?)
    {
        self.sessionStore = sessionStore
        self.availability = availability
        self.actions = actions
        workspaceCount = sessionStore.groups.reduce(0) { $0 + $1.sessions.count }
        let selected = sessionStore.selectedSession
        self.selected = selected
        presentedSelectedTitle = selectedWorkspaceTitle ?? selected?.title
    }

    var managedSSHConversionTarget: RemoteTarget? {
        selected.flatMap {
            sessionStore.managedSSHConversionSuggestion(
                sessionID: $0.id,
                paneID: $0.activePaneID
            )
        }
    }

    var findDocument: DocumentPane? {
        DocumentSearch.focused(in: NSApp?.mainWindow) == nil
            ? nil : selected?.layout.firstDocumentGroup?.selectedTab
    }

    var selectedPaneIsRemote: Bool { selected?.activePane?.executionPlan.remoteTarget != nil }

    var selectedHasMultiplePanes: Bool { selected?.layout.hasMultiplePanes ?? false }

    // Pane titles are independent once a workspace holds two terminals, even if one is a hidden tab.
    var selectedPaneOwnsTitle: Bool { (selected?.layout.paneCount ?? 0) > 1 }

    var selectedHasMultipleDocumentTabs: Bool { (selected?.layout.firstDocumentGroup?.stripEntries.count ?? 0) > 1 }

    var selectedHasDocumentTabs: Bool { !(selected?.layout.firstDocumentGroup?.entries.isEmpty ?? true) }

    var selectedCanViewFiles: Bool {
        guard let selected, !availability.isAnySheetPresented else { return false }
        if let document = selected.layout.firstDocumentGroup?.selectedTab {
            return document.isEditable
        }
        if selected.layout.firstDocumentGroup?.isBrowserOnly == true {
            return true
        }
        guard let activePane = selected.activePane else { return false }
        return ExecutionContext(plan: activePane.executionPlan)
            .capability(.inspectLocalFilesystem).isAllowed
    }

    // Scoped to the SELECTED tab, not "any transcript tab in the group":
    // the command stages the selected document's own session, so offering
    // it while a plain Markdown tab is selected would resume something the
    // user is not looking at.
    var selectedTranscriptTab: DocumentPane? {
        selected?.layout.firstDocumentGroup?.selectedTab
            .flatMap { $0.agentTranscriptIdentity == nil ? nil : $0 }
    }

    var selectedActivePaneIsUserEdited: Bool { selected?.activePane?.isTitleUserEdited ?? false }

    // Keyboard/VoiceOver route to the reconnect overlay's button, which is
    // pointer-reachable only (the dead surface swallows Tab). Enabled only
    // while the active pane is showing the enabled `.disconnected` overlay —
    // `.reconnecting` is already in flight.
    var selectedActivePaneIsDisconnected: Bool {
        if case .disconnected = selected?.activePane?.remoteReconnect { return true }
        return false
    }

    var hasSelectedSession: Bool { selected != nil }

    var selectedNeedsAcknowledgement: Bool {
        selected.map {
            sessionStore.canMarkWorkspaceSeen(id: $0.id)
        } ?? false
    }

    var activePaneID: TerminalPane.ID? { selected?.activePaneID }

    var selectedSessionID: TerminalSession.ID? { selected?.id }

    var nextSwapPaneID: TerminalPane.ID? { selected.flatMap(nextPaneIDForSwap(in:)) }

    func canMoveActivePane(
        id paneID: TerminalPane.ID?,
        toWorkspaceEdge edge: PaneMoveEdge,
        in sessionID: TerminalSession.ID?,
        sessionStore: SessionStore
    ) -> Bool {
        guard let paneID, let sessionID else {
            return false
        }
        return sessionStore.canMovePane(
            id: paneID,
            toWorkspaceEdge: edge,
            in: sessionID
        )
    }

    func canMovePaneToNewWorkspace(
        id paneID: TerminalPane.ID?,
        in sessionID: TerminalSession.ID?,
        sessionStore: SessionStore
    ) -> Bool {
        guard let paneID, let sessionID else {
            return false
        }
        return sessionStore.canMovePaneToNewWorkspace(id: paneID, in: sessionID)
    }

    func canReturnPaneToSourceWorkspace(
        in sessionID: TerminalSession.ID?,
        sessionStore: SessionStore
    ) -> Bool {
        guard let sessionID else {
            return false
        }
        return sessionStore.canReturnPaneToSourceWorkspace(sessionID: sessionID)
    }

    func canSwapActivePane(
        id paneID: TerminalPane.ID?,
        with nextPaneID: TerminalPane.ID?,
        in sessionID: TerminalSession.ID?,
        sessionStore: SessionStore
    ) -> Bool {
        guard let paneID, let nextPaneID, let sessionID else {
            return false
        }
        return sessionStore.canSwapPanes(
            firstID: paneID,
            secondID: nextPaneID,
            in: sessionID
        )
    }

    func nextPaneIDForSwap(in session: TerminalSession) -> TerminalPane.ID? {
        let paneIDs = session.layout.splitTreePaneIDs
        guard paneIDs.count > 1,
            let activeIndex = paneIDs.firstIndex(of: session.activePaneID)
        else {
            return nil
        }
        return paneIDs[(activeIndex + 1) % paneIDs.count]
    }
}
