import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import Observation
import SwiftUI
#if DEBUG
    import os
#endif

extension TerminalPanelController {
    func waitForMotion(_ duration: Duration) async {
        guard duration > .zero else { return }
        try? await ContinuousClock().sleep(for: duration)
    }

    func focusPromotedSession(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        attempt: Int = 0
    ) {
        DispatchQueue.main.async { [self] in
            // Promotion can start while the primary window is not key; resolve
            // the actual content window instead of trusting main/key window.
            if !NSApp.isActive {
                NSApp.activate(ignoringOtherApps: true)
            }
            guard let window = Self.primaryContentWindow() else {
                return
            }
            window.makeKeyAndOrderFront(nil)
            if let surface = Self.terminalSurface(
                in: window.contentView,
                sessionID: sessionID,
                paneID: paneID
            ) {
                if window.makeFirstResponder(surface) {
                    self.postPromotionAnnouncement(in: window)
                    return
                }
            }
            // Retry while the promoted SwiftUI/AppKit surface mounts.
            guard attempt < Self.focusRetryAttemptCap else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.focusPromotedSession(
                    sessionID: sessionID,
                    paneID: paneID,
                    attempt: attempt + 1
                )
            }
        }
    }

    private static func primaryContentWindow() -> NSWindow? {
        NSApp.awesoMuxPrimaryContentWindow
    }

    private static func terminalSurface(
        in view: NSView?,
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID
    ) -> GhosttySurfaceNSView? {
        guard let view else {
            return nil
        }
        if let surface = view as? GhosttySurfaceNSView,
            surface.sessionID == sessionID,
            surface.paneID == paneID
        {
            return surface
        }
        for subview in view.subviews {
            if let surface = terminalSurface(
                in: subview,
                sessionID: sessionID,
                paneID: paneID
            ) {
                return surface
            }
        }
        return nil
    }

    /// VoiceOver announcement for the promoted tab, posted on the primary
    /// content window after the float panel has been torn down.
    private func postPromotionAnnouncement(in window: NSWindow) {
        NSAccessibility.post(
            element: window,
            notification: .announcementRequested,
            userInfo: [
                .announcement: "Moved floating terminal to workspace.",
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }

    func postDismissConfirmationAnnouncement() {
        guard let panel else { return }
        NSAccessibility.post(
            element: panel,
            notification: .announcementRequested,
            userInfo: [
                .announcement: "Running work. Press Escape again to discard.",
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }

    /// AX / other reactions after key change — never call mid-sendEvent.
    func handleExternalReKeyReaction(parentWorkspaceTitle: String?) {
        guard isVisible, focusState.isKeyWindow else { return }
        postRestoreFocusAnnouncement(parentWorkspaceTitle: parentWorkspaceTitle)
    }

    func postRestoreFocusAnnouncement(parentWorkspaceTitle: String?) {
        guard let panel else { return }
        let message: String
        if let parentWorkspaceTitle, !parentWorkspaceTitle.isEmpty {
            message = String(
                localized: "Floating terminal panel focused for \(parentWorkspaceTitle).",
                comment: "VoiceOver announcement when the floating panel is re-keyed for a specific workspace."
            )
        } else {
            message = String(
                localized: "Floating terminal panel focused.",
                comment: "VoiceOver announcement when the floating panel is re-keyed without workspace context."
            )
        }
        NSAccessibility.post(
            element: panel,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }

    func postSummonAnnouncement(parentWorkspaceTitle: String?, concise: Bool) {
        guard let panel else { return }
        let context: String
        if let parentWorkspaceTitle, !parentWorkspaceTitle.isEmpty {
            context = "for \(parentWorkspaceTitle)"
        } else {
            context = "ephemeral shell"
        }
        // Workspace-switch restores use the concise variant; explicit summons
        // include the dismiss/hide chords.
        let message =
            concise
            ? "Floating terminal panel \(context)."
            : "Floating terminal panel \(context). Press Escape to dismiss, Command-W to hide."
        NSAccessibility.post(
            element: panel,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }
}

enum PopUpTerminalPresentation: Equatable {
    case closed
    case expanded
    case minimized
}

/// How `show()` should announce itself to VoiceOver.
enum SummonAnnouncement {
    /// Explicit summon (Cmd-`): full announcement including the dismiss/hide chords.
    case full
    /// Workspace-switch restore: short announcement.
    case concise
    /// Re-keying an already-open panel from the shortcut: status only, no keymap.
    case restoreFocus
    /// No announcement.
    case none
}
