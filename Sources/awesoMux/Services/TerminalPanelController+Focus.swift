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
    func makeWorkspace() {
        guard let store,
            let session = store.selectedSession,
            let mainSessionStore,
            let settingsStore
        else { return }
        mainSessionStore.insertSession(
            session,
            groupName: settingsStore.workspaces.value.defaultGroup,
            select: true
        )
        // Capture before close() nils the windows, or the announcement has no
        // live target and is silently dropped.
        let announcementTarget = parentWindow ?? NSApp.awesoMuxPrimaryContentWindow
        close(discardSurfaces: false)
        postAnnouncement(
            String(
                localized: "Moved Terminal Companion to workspace.",
                comment: "VoiceOver announcement after promoting the Terminal Companion into the workspace list."
            ), on: announcementTarget)
    }

    func close(discardSurfaces: Bool) {
        let announcementTarget = parentWindow ?? NSApp.awesoMuxPrimaryContentWindow
        transitionRevision &+= 1
        pendingFocusWork?.cancel()
        pendingFocusWork = nil
        if discardSurfaces, let store, let runtime {
            var daemonIDs: [TerminalSessionID] = []
            for session in store.groups.flatMap(\.sessions) {
                session.layout.forEachPane { daemonIDs.append($0.terminalSessionID) }
                runtime.discardSurfaces(for: session)
            }
            // The companion never reattaches these ids (no reopen entry), so an
            // unkilled daemon session would idle until launch-time GC.
            AmxBackend.killSessionsDetached(daemonIDs, context: "companion-close")
        }
        presentation = .closed
        panel?.orderOut(nil)
        cornerTab?.orderOut(nil)
        detachWindowsFromParent()
        removePanelObservers()
        removeParentObservers()
        parentWindow = nil
        panel?.contentViewController = nil
        cornerTab?.contentViewController = nil
        panel = nil
        cornerTab = nil
        store = nil
        cornerTabUserPositioned = false
        panelUserPositioned = false
        if discardSurfaces {
            postAnnouncement(
                String(
                    localized: "Terminal Companion closed.",
                    comment: "VoiceOver announcement after explicitly closing the Terminal Companion."
                ), on: announcementTarget)
        }
    }

    func confirmClose() -> Bool {
        NSAlert.confirmDestructive(
            title: String(
                localized: "Close Terminal Companion?",
                comment: "Title of the confirmation shown before closing a Terminal Companion with running work."
            ),
            body: String(
                localized: "A command or agent is still running. Closing ends this Terminal Companion session.",
                comment: "Explanation in the confirmation shown before closing a Terminal Companion with running work."
            ),
            keyboardHint: String(
                localized: "Press ⌘Return to close terminal. Esc cancels.",
                comment: "Keyboard hint line on the Terminal Companion close confirmation dialog."
            ),
            destructiveTitle: String(
                localized: "Close Terminal",
                comment: "Destructive confirmation button that closes the Terminal Companion."
            )
        )
    }

    static let focusRetryAttemptCap = 20

    func focusTerminalSurface(in panel: NSPanel, attempt: Int = 0) {
        if let surface = panel.contentView?.awFirstSubview(of: GhosttySurfaceNSView.self),
            panel.makeFirstResponder(surface)
        {
            return
        }
        guard attempt < Self.focusRetryAttemptCap else { return }
        pendingFocusWork?.cancel()
        let work = DispatchWorkItem { [weak self, weak panel] in
            guard let self, let panel, panel.isVisible else { return }
            self.focusTerminalSurface(in: panel, attempt: attempt + 1)
        }
        pendingFocusWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    func postAnnouncement(_ message: String, on explicitTarget: NSWindow? = nil) {
        guard
            let element = explicitTarget
                ?? (presentation == .minimized ? cornerTab : panel)
                ?? parentWindow
        else { return }
        NSAccessibility.post(
            element: element,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }

    // MARK: - Floating mode
    //
    // Floating is standalone: no `bind`, no parent
    // observers, no child-window attach; the panel is the same titled+resizable
    // window the companion builds, positioned one-shot and re-bound per show.

    enum DismissSource {
        case escape
        case toggle
        case programmatic

        var confirmationRequestSource: FloatingPanelDismissConfirmationState.RequestSource {
            switch self {
            case .escape:
                return .escape
            case .toggle, .programmatic:
                return .nonEscape
            }
        }
    }

    /// Tracks promote progress so interrupts can finish the float -> tab
    /// migration atomically.
    final class InFlightPromotion {
        let workspaceID: TerminalSession.ID
        let session: TerminalSession
        let sessionStore: SessionStore
        var didInsert: Bool
        var didDetach: Bool

        init(
            workspaceID: TerminalSession.ID,
            session: TerminalSession,
            sessionStore: SessionStore,
            didInsert: Bool,
            didDetach: Bool
        ) {
            self.workspaceID = workspaceID
            self.session = session
            self.sessionStore = sessionStore
            self.didInsert = didInsert
            self.didDetach = didDetach
        }
    }

    static func promotionDestinationGroupName(
        for workspaceID: TerminalSession.ID,
        in groups: [SessionGroup],
        fallback: String
    ) -> String {
        groups.first { group in
            group.sessions.contains { $0.id == workspaceID }
        }?.name ?? fallback
    }

    static func shouldAnnounceExternalReKey(
        wasKey: Bool,
        isKey: Bool,
        isVisible: Bool,
        isPresentingShow: Bool
    ) -> Bool {
        isKey && !wasKey && isVisible && !isPresentingShow
    }

    func floatingToggle(
        relativeTo parentWindow: NSWindow?,
        sessionStore: SessionStore,
        ghosttyRuntime: GhosttyRuntime,
        appSettingsStore: AppSettingsStore
    ) {
        guard let slots else { return }
        let workspaceID = sessionStore.selectedSession?.id ?? FloatingSlotBook.unattachedWorkspaceID
        // Toggle the active workspace's floating panel, not a global flag: the
        // panel can be visible for the active workspace, or hidden while another
        // workspace's slot stays open — `isVisible` alone can't tell those apart.
        let isTargetWorkspaceActive = slots.activeWorkspaceID == workspaceID
        let isTargetVisible = isTargetWorkspaceActive && (panel?.isVisible ?? isVisible)
        let isTargetKeyWindow = isTargetVisible && (panel?.isKeyWindow ?? focusState.isKeyWindow)
        switch FloatingSlotBook.toggleAction(
            isOpen: slots.openWorkspaceIDs.contains(workspaceID),
            isVisible: isTargetVisible,
            isKeyWindow: isTargetKeyWindow
        ) {
        case .show:
            show(
                relativeTo: parentWindow,
                sessionStore: sessionStore,
                ghosttyRuntime: ghosttyRuntime,
                appSettingsStore: appSettingsStore
            )
        case .restoreFocus:
            show(
                relativeTo: parentWindow,
                sessionStore: sessionStore,
                ghosttyRuntime: ghosttyRuntime,
                appSettingsStore: appSettingsStore,
                announcement: .restoreFocus
            )
        case .dismiss:
            dismiss(source: .toggle)
        }
    }

    /// Shows the new workspace's open floating panel, or hides the current
    /// panel without tearing down the previous workspace's slot.
    func activeWorkspaceDidChange(
        relativeTo parentWindow: NSWindow?,
        sessionStore: SessionStore,
        ghosttyRuntime: GhosttyRuntime,
        appSettingsStore: AppSettingsStore
    ) {
        guard let slots else { return }
        let workspaceID = sessionStore.selectedSession?.id ?? FloatingSlotBook.unattachedWorkspaceID

        // Move the no-workspace sentinel slot onto the first real workspace so a
        // preserved shell remains reachable from the sidebar and shortcut. The
        // book has no runtime dependency, so the caller does the refresh +
        // recompute + mirror after the sentinel move.
        if let migrated = slots.migrateUnattached(to: workspaceID) {
            ghosttyRuntime.refreshTerminalQuitConfirmationRisks(in: migrated)
            slots.recomputeBackgroundedRunningWork(isVisible: isVisible)
            workspacesWithBackgroundedRunningWork = slots.workspacesWithBackgroundedRunningWork
        }

        // Agent commands can change selection without requesting floating-panel focus.
        if slots.openWorkspaceIDs.contains(workspaceID), NSApp.isActive,
            sessionStore.localAPISelectionRevision != sessionStore.selectionRevision
        {
            // Switch-restore takes focus, but uses the concise announcement so
            // VoiceOver does not hear the full shortcut reminder each time.
            show(
                relativeTo: parentWindow,
                sessionStore: sessionStore,
                ghosttyRuntime: ghosttyRuntime,
                appSettingsStore: appSettingsStore,
                announcement: .concise
            )
        } else if isVisible {
            hideWithoutTeardown()
        }
    }
}
