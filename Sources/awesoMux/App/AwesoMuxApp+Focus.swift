import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPIAccess
import DesignSystem
import SwiftUI
import UnicodeHygiene
import UniformTypeIdentifiers
import os
@preconcurrency import UserNotifications

extension AwesoMuxApp {
    func focusAgentPane(sessionID: TerminalSession.ID, paneID: UUID) {
        guard !isAnySheetPresented,
            let owningSessionID = sessionStore.sessionIDContainingPane(paneID)
        else { return }
        focusTerminalPane(sessionID: owningSessionID, paneID: paneID)
    }

    @discardableResult
    func focusTerminalPane(sessionID: TerminalSession.ID, paneID: UUID) -> Bool {
        guard sessionStore.session(id: sessionID)?.layout.contains(paneID: paneID) == true else { return false }
        sessionStore.selectedSessionID = sessionID
        appDelegate.surfacePrimaryWindow()
        sessionStore.setActivePane(id: paneID, in: sessionID)
        // Navigation does not enable approval keys; permission-card focus is a separate command.
        PrimaryContentFocusRouter.requestTerminalFocus(sessionID: sessionID, paneID: paneID, sessionStore: sessionStore)
        if let number = sessionStore.session(id: sessionID)?.layout.visiblePaneNumber(for: paneID) {
            announcePaneFocused(index: number)
        }
        return true
    }

    func focusNextAgentNeedingAttention() {
        guard !isAnySheetPresented else { return }
        let roster = AgentActivityRoster.build(sessions: sessionStore.groups.flatMap(\.sessions))
        guard
            let row = roster.nextNeedingAttention(
                after: sessionStore.selectedSession?.activePaneID,
                orderedPaneIDs: sessionStore.actionableAgentPaneIDs
            )
        else {
            TerminalAccessibilityAnnouncer.announce(
                String(localized: "No agents need your attention", comment: "No next actionable agent; focus remains unchanged"))
            return
        }
        focusAgentPane(sessionID: row.sessionID, paneID: row.paneID)
    }

    func focusPermissionPrompt() {
        guard !isAnySheetPresented,
            let sessionID = sessionStore.selectedSessionID,
            let session = sessionStore.session(id: sessionID)
        else {
            return
        }
        let candidates =
            [session.activePaneID]
            + session.layout.paneIDs.filter { $0 != session.activePaneID }
        if let paneID = candidates.first(where: {
            ghosttyRuntime.localPermissionCoordinator.cards[$0]?.outcome.state == .pending
        }) {
            sessionStore.setActivePane(id: paneID, in: sessionID)
            DispatchQueue.main.async { ghosttyRuntime.localPermissionCoordinator.requestFocus(paneID: paneID) }
            return
        }
        guard
            let target = candidates.lazy.compactMap({ paneID -> (TerminalPane.ID, BridgePermissionCoordinator)? in
                guard let terminalSessionID = session.layout.pane(id: paneID)?.terminalSessionID,
                    let coordinator = ghosttyRuntime.bridgeCoordinatorStore.coordinator(for: terminalSessionID),
                    coordinator.activePrompt != nil
                else {
                    return nil
                }
                return (paneID, coordinator)
            }).first
        else {
            return
        }
        sessionStore.setActivePane(id: target.0, in: sessionID)
        // Mount the newly selected pane's banner before changing its
        // focus token; otherwise an inactive sibling would miss the
        // onChange edge during the same render transaction.
        DispatchQueue.main.async { target.1.requestFocus() }
    }
}

extension AwesoMuxApp {
    var paneFocusCommandHandler: PaneFocusCommandHandler {
        PaneFocusCommandHandler(
            sessionStore: sessionStore,
            requestTerminalFocus: { sessionID, paneID in
                PrimaryContentFocusRouter.requestTerminalFocus(
                    sessionID: sessionID, paneID: paneID, sessionStore: sessionStore
                )
            },
            clearTerminalFocus: clearTerminalFocus,
            announcePaneFocused: announcePaneFocused
        )
    }

    private func clearTerminalFocus(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID
    ) {
        DispatchQueue.main.async {
            guard
                PaneFocusCommandHandler.canClearTerminalFocus(
                    sessionID: sessionID,
                    paneID: paneID,
                    sessionStore: sessionStore
                ),
                let window = NSApp.awesoMuxPrimaryContentWindow
            else {
                return
            }
            _ = PrimaryContentFocusRouter.clearTerminalFirstResponder(in: window)
        }
    }

    func focusActiveTerminal(
        _ request: SidebarFocusHandoffRequest
    ) -> SidebarFocusHandoffOutcome? {
        PrimaryContentFocusRouter.focus(
            request,
            sessionStore: sessionStore,
            application: NSApp)
    }

    func dismissWorkspaceEditorIfTargetClosed() {
        guard let workspaceEditRequest,
            !sessionStore.groups.contains(where: { group in
                group.sessions.contains { $0.id == workspaceEditRequest.id }
            })
        else {
            return
        }

        self.workspaceEditRequest = nil
    }

    func dismissPaneEditorIfTargetClosed() {
        guard let paneEditRequest else {
            return
        }
        // Dismiss if the pane or session closed while the sheet was open, or
        // Save/Reset would silently target a dead id.
        let targetExists =
            sessionStore.session(id: paneEditRequest.sessionID)?
            .layout.pane(id: paneEditRequest.paneID) != nil
        if !targetExists {
            self.paneEditRequest = nil
        }
    }

    func dismissWorkspaceGroupEditorIfTargetClosed() {
        guard let workspaceGroupRenameRequest,
            !sessionStore.groups.contains(where: { $0.id == workspaceGroupRenameRequest.id })
        else {
            return
        }

        self.workspaceGroupRenameRequest = nil
    }
}
