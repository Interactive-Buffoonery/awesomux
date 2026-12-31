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
    func announcePaneFocused(index: Int) {
        let announcement = String(
            localized: "Focused pane \(index)",
            comment: "VoiceOver announcement when the user jumps to a specific split pane by index."
        )
        postAccessibilityAnnouncement(announcement)
    }

    func canMoveActivePane(toWorkspaceEdge edge: PaneMoveEdge) -> Bool {
        guard let session = sessionStore.selectedSession else {
            return false
        }
        return sessionStore.canMovePane(
            id: session.activePaneID,
            toWorkspaceEdge: edge,
            in: session.id
        )
    }

    /// Keyboard pane moves use the workspace-edge semantic: the active pane is
    /// detached and re-dropped against the far edge of the whole workspace. The
    /// store moves focus to the relocated pane, so the announcement reflects
    /// where it landed.
    func moveActivePane(toWorkspaceEdge edge: PaneMoveEdge) {
        guard let session = sessionStore.selectedSession else {
            return
        }
        guard
            sessionStore.movePane(
                id: session.activePaneID,
                toWorkspaceEdge: edge,
                in: session.id
            )
        else {
            return
        }
        announcePaneMoved(toWorkspaceEdge: edge)
    }

    private func announcePaneMoved(toWorkspaceEdge edge: PaneMoveEdge) {
        let announcement: String
        switch edge {
        case .top:
            announcement = String(
                localized: "Moved pane to top",
                comment: "VoiceOver announcement after moving the active pane to the top edge of the workspace."
            )
        case .down:
            announcement = String(
                localized: "Moved pane to bottom",
                comment: "VoiceOver announcement after moving the active pane to the bottom edge of the workspace."
            )
        case .left:
            announcement = String(
                localized: "Moved pane to left",
                comment: "VoiceOver announcement after moving the active pane to the left edge of the workspace."
            )
        case .right:
            announcement = String(
                localized: "Moved pane to right",
                comment: "VoiceOver announcement after moving the active pane to the right edge of the workspace."
            )
        }
        postAccessibilityAnnouncement(announcement)
    }

    var canMoveActivePaneToNewWorkspace: Bool {
        guard let session = sessionStore.selectedSession else {
            return false
        }
        return sessionStore.canMovePaneToNewWorkspace(
            id: session.activePaneID,
            in: session.id
        )
    }

    /// Moves the active pane out into a workspace row of its own. The store
    /// selects the new row, so the announcement reports the destination rather
    /// than a pane index.
    func moveActivePaneToNewWorkspace() {
        guard let session = sessionStore.selectedSession,
            sessionStore.movePaneToNewWorkspace(
                id: session.activePaneID,
                in: session.id
            ) != nil
        else {
            return
        }
        postAccessibilityAnnouncement(
            String(
                localized: "Moved pane to a new workspace",
                comment:
                    "VoiceOver announcement after moving the active pane out into a workspace of its own."
            ))
    }

    var canReturnActivePaneToSourceWorkspace: Bool {
        guard let sessionID = sessionStore.selectedSessionID else {
            return false
        }
        return sessionStore.canReturnPaneToSourceWorkspace(sessionID: sessionID)
    }

    /// The one-shot inverse of the move. Workspace-scoped, not pane-scoped: the
    /// whole row goes back, and the store re-validates the recorded origin.
    func returnActivePaneToSourceWorkspace() {
        guard let sessionID = sessionStore.selectedSessionID,
            sessionStore.returnPaneToSourceWorkspace(sessionID: sessionID)
        else {
            return
        }
        postAccessibilityAnnouncement(
            String(
                localized: "Returned pane to its source workspace",
                comment:
                    "VoiceOver announcement after returning a moved pane to the workspace it came from."
            ))
    }

    /// The pane that follows the active pane in depth-first order, wrapping past
    /// the last pane back to the first. Nil for a single-pane session (nothing to
    /// swap with). Mirrors the drag-path center-drop swap as a keyboard action.
    private func nextPaneIDForSwap(
        in session: TerminalSession
    ) -> TerminalPane.ID? {
        let paneIDs = session.layout.splitTreePaneIDs
        guard paneIDs.count > 1,
            let activeIndex = paneIDs.firstIndex(of: session.activePaneID)
        else {
            return nil
        }
        return paneIDs[(activeIndex + 1) % paneIDs.count]
    }

    var canSwapActivePaneWithNext: Bool {
        guard let session = sessionStore.selectedSession,
            let nextID = nextPaneIDForSwap(in: session)
        else {
            return false
        }
        return sessionStore.canSwapPanes(
            firstID: session.activePaneID,
            secondID: nextID,
            in: session.id
        )
    }

    func swapActivePaneWithNext() {
        guard let session = sessionStore.selectedSession,
            let nextID = nextPaneIDForSwap(in: session),
            let destination = session.layout.visiblePaneNumber(for: nextID),
            sessionStore.swapPanes(
                firstID: session.activePaneID,
                secondID: nextID,
                in: session.id
            )
        else {
            return
        }
        let announcement = String(
            localized: "Swapped with pane \(destination)",
            comment:
                "VoiceOver announcement after swapping the active pane with the next pane in depth-first order; argument is the 1-based pane index."
        )
        postAccessibilityAnnouncement(announcement)
    }
}
