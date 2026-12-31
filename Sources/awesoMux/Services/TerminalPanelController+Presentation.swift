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
    func toggle(
        relativeTo parentWindow: NSWindow?,
        sessionStore: SessionStore,
        ghosttyRuntime: GhosttyRuntime,
        appSettingsStore: AppSettingsStore
    ) {
        if slots != nil {
            floatingToggle(
                relativeTo: parentWindow,
                sessionStore: sessionStore,
                ghosttyRuntime: ghosttyRuntime,
                appSettingsStore: appSettingsStore
            )
            return
        }
        bind(
            parentWindow: parentWindow,
            sessionStore: sessionStore,
            runtime: ghosttyRuntime,
            settingsStore: appSettingsStore
        )
        let next: PopUpTerminalPresentation =
            presentation == .expanded && panel?.isKeyWindow == true ? .minimized : .expanded
        present(next, initialWorkspace: sessionStore.selectedSession)
    }

    func show(
        relativeTo parentWindow: NSWindow?,
        sessionStore: SessionStore,
        ghosttyRuntime: GhosttyRuntime,
        appSettingsStore: AppSettingsStore,
        announcement: SummonAnnouncement = .full
    ) {
        if slots != nil {
            floatingShow(
                relativeTo: parentWindow,
                sessionStore: sessionStore,
                ghosttyRuntime: ghosttyRuntime,
                appSettingsStore: appSettingsStore,
                announcement: announcement
            )
            return
        }
        bind(
            parentWindow: parentWindow,
            sessionStore: sessionStore,
            runtime: ghosttyRuntime,
            settingsStore: appSettingsStore
        )
        present(.expanded, initialWorkspace: sessionStore.selectedSession)
    }

    @discardableResult
    func performCloseShortcut() -> Bool {
        guard presentation == .expanded else { return false }
        minimize()
        return true
    }

    func minimize() {
        guard presentation != .closed else { return }
        pendingFocusWork?.cancel()
        pendingFocusWork = nil
        presentation = .minimized
        transition(from: panel, to: cornerTab)
        postAnnouncement(
            String(
                localized: "Terminal Companion minimized. Running work remains active.",
                comment: "VoiceOver announcement after minimizing the app-wide Terminal Companion."
            ))
    }

    func restore() {
        // The corner tab and dock entry points bypass the menu's sheet check,
        // so gate presentation here: summoning over a sheet or alert would
        // steal key from a modal flow.
        guard store != nil, !hasBlockingModalSession else { return }
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
        presentation = .expanded
        transition(from: cornerTab, to: panel)
        panel?.makeKeyAndOrderFront(nil)
        if let panel { focusTerminalSurface(in: panel) }
        postAnnouncement(
            String(
                localized: "Terminal Companion restored and focused.",
                comment: "VoiceOver announcement after restoring the app-wide Terminal Companion."
            ))
    }

    func close() {
        guard !isConfirmingClose, let store else { return }
        runtime?.refreshTerminalQuitConfirmationRisks(in: store)
        // Close-scoped risk, not quit-scoped: companion panes are bridged, and
        // the quit policy calls bridged authoritatively safe (daemon survives a
        // quit) — but this close kills the daemon session too, so a bridged
        // pane away from its prompt must still confirm (INT-772 smoke).
        if !store.sessionsAtRiskOnClose().isEmpty {
            // runModal spins a nested runloop; parent geometry notifications
            // can fire mid-confirmation, so pause reanchoring until it ends.
            isConfirmingClose = true
            let confirmed = confirmClose()
            isConfirmingClose = false
            guard self.store === store else { return }
            // Shell exit defers its teardown while the alert is running. An
            // empty companion must still close if the user cancels the alert.
            guard confirmed || store.selectedSession == nil else { return }
        }
        close(discardSurfaces: true)
    }

    func tearDown() {
        transitionRevision &+= 1
        pendingFocusWork?.cancel()
        pendingFocusWork = nil
        removeParentObservers()
        removePanelObservers()
        panel?.orderOut(nil)
        cornerTab?.orderOut(nil)
        detachWindowsFromParent()
        panel?.contentViewController = nil
        cornerTab?.contentViewController = nil
        panel = nil
        cornerTab = nil
        parentWindow = nil
        cornerTabUserPositioned = false
        panelUserPositioned = false
        presentation = .closed
        // Closing the primary window reads as "done" for an idle companion.
        // Only a shell with running work survives to be re-summoned; it stays
        // counted by the quit gate either way.
        if let store, let runtime {
            runtime.refreshTerminalQuitConfirmationRisks(in: store)
            if store.sessionsAtRiskOnClose().isEmpty {
                var daemonIDs: [TerminalSessionID] = []
                for session in store.groups.flatMap(\.sessions) {
                    session.layout.forEachPane { daemonIDs.append($0.terminalSessionID) }
                    runtime.discardSurfaces(for: session)
                }
                AmxBackend.killSessionsDetached(daemonIDs, context: "companion-teardown")
                self.store = nil
            }
        }
    }

    func bind(
        parentWindow: NSWindow?,
        sessionStore: SessionStore,
        runtime: GhosttyRuntime,
        settingsStore: AppSettingsStore
    ) {
        self.runtime = runtime
        mainSessionStore = sessionStore
        self.settingsStore = settingsStore
        if self.parentWindow !== parentWindow {
            removeParentObservers()
            detachWindowsFromParent()
            self.parentWindow = parentWindow
            observeParentWindow(parentWindow)
        }
    }

    private func present(
        _ next: PopUpTerminalPresentation,
        initialWorkspace: TerminalSession?
    ) {
        if store == nil {
            let newStore = PopUpTerminalStoreFactory.makeStore(
                selectedWorkspace: initialWorkspace,
                fallbackHome: WorkingDirectoryValidator.canonicalHomeDirectory
            )
            store = newStore
            closeWhenSessionEnds(in: newStore)
        }
        ensureWindows()
        if next == .minimized {
            minimize()
        } else {
            restore()
        }
    }

    /// The hosted shell exiting closes the companion's only session through the
    /// same process-exit path that closes a workspace, which empties the store
    /// and would strand the panel on its "unavailable" placeholder. Selection
    /// goes nil exactly when the last session closes, and only then.
    private func closeWhenSessionEnds(in store: SessionStore) {
        withObservationTracking {
            _ = store.selectedSessionID
        } onChange: { [weak self, weak store] in
            Task { @MainActor in
                guard let self, let store, self.store === store else { return }
                // Read the latest selection after willSet completes. Changes
                // coalesce while this task is queued; reading and re-arming
                // cannot interleave with another main-actor store mutation.
                self.closeWhenSessionEnds(in: store)
                if store.selectedSession == nil, !self.isConfirmingClose {
                    self.close(discardSurfaces: true)
                }
            }
        }
    }
}
