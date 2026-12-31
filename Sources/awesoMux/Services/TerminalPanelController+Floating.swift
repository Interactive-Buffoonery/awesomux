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
    func floatingShow(
        relativeTo parentWindow: NSWindow?,
        sessionStore: SessionStore,
        ghosttyRuntime: GhosttyRuntime,
        appSettingsStore: AppSettingsStore,
        announcement: SummonAnnouncement
    ) {
        guard let slots else { return }
        #if DEBUG
            assert(panel?.isInsidePointerRekey != true, "show during pointer re-key")
        #endif
        isPresentingShow = true
        defer { isPresentingShow = false }

        lastSeenRuntime = ghosttyRuntime
        resetDismissConfirmation()
        let parentWorkspace = sessionStore.selectedSession
        let workspaceID = parentWorkspace?.id ?? FloatingSlotBook.unattachedWorkspaceID
        slots.setActive(workspaceID)
        lastParentWorkspaceTitle = parentWorkspace?.title
        slots.markOpen(workspaceID)

        let floatingStore = slots.ensureStore(for: workspaceID) {
            FloatingPanelStoreFactory.makeStore(
                parentWorkspace: parentWorkspace,
                // Canonical home, matching ingest-canonicalized working directories
                // so the display layer's home-prefix strip holds (INT-498).
                fallbackHome: WorkingDirectoryValidator.canonicalHomeDirectory
            )
        }

        if panel == nil {
            preferredExpandedSize =
                sizeStore.load(
                    bucket: currentSizeBucket(preferredScreen: parentWindow?.screen)
                ) ?? mode.defaultSize
            panel = makeExpandedPanel(
                store: floatingStore,
                runtime: ghosttyRuntime,
                settingsStore: appSettingsStore
            )
        }
        guard let panel else { return }

        let promote = promotionAction(workspaceID: workspaceID, sessionStore: sessionStore, appSettingsStore: appSettingsStore)
        rebindFloatingPanel(panel, store: floatingStore, runtime: ghosttyRuntime, settings: appSettingsStore, promote: promote)
        #if DEBUG
            Self.smokeRebindLogger.debug(
                "floating-rebind workspace=\(String(describing: workspaceID), privacy: .public) session=\(String(describing: floatingStore.selectedSession?.id), privacy: .public)"
            )
        #endif

        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
        panel.onPromote = promote
        presentFloatingPanel(panel, relativeTo: parentWindow, announcement: announcement, title: parentWorkspace?.title)
        slots.recomputeBackgroundedRunningWork(isVisible: isVisible)
        workspacesWithBackgroundedRunningWork = slots.workspacesWithBackgroundedRunningWork
    }

    private func promotionAction(workspaceID: TerminalSession.ID, sessionStore: SessionStore, appSettingsStore: AppSettingsStore) -> () ->
        Void
    {
        return { [weak self, weak sessionStore, weak appSettingsStore] in
            guard let self, let sessionStore, let appSettingsStore else { return }
            self.promoteActiveSlot(
                into: sessionStore,
                groupName: Self.promotionDestinationGroupName(
                    for: workspaceID,
                    in: sessionStore.groups,
                    fallback: appSettingsStore.workspaces.value.defaultGroup
                )
            )
        }
    }

    private func rebindFloatingPanel(
        _ panel: TerminalPanelWindow, store floatingStore: SessionStore, runtime ghosttyRuntime: GhosttyRuntime,
        settings appSettingsStore: AppSettingsStore, promote: @escaping () -> Void
    ) {
        // Rebind the concrete hosting root every show so the terminal follows
        // the active slot on workspace switch instead of going stale.
        (panel.contentViewController as? FloatingPanelHostingController)?.rootView = AnyView(
            TerminalPanelChromeView(
                mode: mode,
                sessionStore: floatingStore,
                ghosttyRuntime: ghosttyRuntime,
                appSettingsStore: appSettingsStore,
                focusState: focusState,
                parentWorkspaceTitle: lastParentWorkspaceTitle,
                onMinimize: {},
                onClose: {},
                onDismiss: { [weak self] in self?.dismiss(source: .programmatic) },
                onMakeWorkspace: promote
            ).ignoresSafeArea()
        )
    }

    private func presentFloatingPanel(
        _ panel: TerminalPanelWindow, relativeTo parentWindow: NSWindow?, announcement: SummonAnnouncement, title: String?
    ) {
        positionFloatingPanel(panel, relativeTo: parentWindow)
        panel.isPointerRekeyEnabled = true
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        // Recompute the drop shadow against the now-mounted rounded chrome.
        panel.invalidateShadow()
        // `makeKeyAndOrderFront` synchronously drives `focusState.isKeyWindow`
        // via `onKeyStateChanged`; single-writer keeps the chrome and
        // `hideIfVisible()` reading the same source of truth.
        presentation = .expanded
        focusTerminalSurface(in: panel)
        switch announcement {
        case .full:
            postSummonAnnouncement(parentWorkspaceTitle: title, concise: false)
        case .concise:
            postSummonAnnouncement(parentWorkspaceTitle: title, concise: true)
        case .restoreFocus:
            postRestoreFocusAnnouncement(parentWorkspaceTitle: title)
        case .none:
            break
        }
    }

    /// One-shot floating positioning: honor a dragged panel (clamp only), else
    /// center over the parent frame and clamp the size to its available space
    /// (ADR-0024 records this deliberate shift from the old fixed screen-relative
    /// size).
    private func positionFloatingPanel(_ panel: NSPanel, relativeTo parentWindow: NSWindow?) {
        let screenFrame =
            parentWindow?.screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
            ?? .zero
        let referenceFrame = parentWindow?.frame ?? screenFrame
        if panelUserPositioned {
            // INT-799: a panel dragged to monitor B keeps its own screen; clamp
            // against it, not the parent-window-derived screenFrame (monitor A),
            // or re-showing snaps it back. Matches reanchorWindows' pattern.
            panel.setFrameOrigin(
                Self.clampedToScreen(
                    origin: panel.frame.origin, size: panel.frame.size,
                    screen: panel.screen?.visibleFrame ?? screenFrame
                ))
        } else {
            let size = PopUpTerminalLayout.expandedSize(
                preferred: preferredExpandedSize,
                availableFrame: referenceFrame,
                minimumSize: mode.minimumSize,
                bottomInset: 0
            )
            panel.setFrame(
                NSRect(
                    origin: Self.expandedOrigin(
                        mode: .center, size: size, reference: referenceFrame,
                        screen: screenFrame, bottomInset: 0
                    ), size: size),
                display: panel.isVisible
            )
        }
    }

    func deactivateFloatingPanel() {
        panel?.isPointerRekeyEnabled = false
        panel?.orderOut(nil)
    }

    /// Hide-only Cmd-W path (floating). Gates on visibility, not key focus, so a
    /// visible panel is hidden instead of letting Cmd-W destroy a pane behind it.
    /// A no-op in companion mode (its Cmd-W is `performCloseShortcut`).
    func hideIfVisible() -> Bool {
        guard let slots else { return false }
        guard isVisible else { return false }
        pendingFocusWork?.cancel()
        pendingFocusWork = nil
        cancelPromotion()
        resetDismissConfirmation()
        deactivateFloatingPanel()
        presentation = .closed
        panelUserPositioned = false
        // Cmd-W closes this workspace's floating panel non-destructively (the
        // slot survives), so it should not auto-restore on switch-back.
        if let activeWorkspaceID = slots.activeWorkspaceID {
            slots.markClosed(activeWorkspaceID)
            if let store = slots.store(for: activeWorkspaceID) {
                lastSeenRuntime?.refreshTerminalQuitConfirmationRisks(in: store)
            }
        }
        slots.recomputeBackgroundedRunningWork(isVisible: isVisible)
        workspacesWithBackgroundedRunningWork = slots.workspacesWithBackgroundedRunningWork
        return true
    }

    /// Hide the panel without tearing down the active slot or mutating the open
    /// set — used when switching to a workspace with no open floating panel. The
    /// previous workspace's slot stays alive and "open" so returning restores it.
    func hideWithoutTeardown() {
        guard let slots else { return }
        pendingFocusWork?.cancel()
        pendingFocusWork = nil
        cancelPromotion()
        resetDismissConfirmation()
        deactivateFloatingPanel()
        presentation = .closed
        // Refresh before recomputing so switch-away notices newly running work.
        if let activeWorkspaceID = slots.activeWorkspaceID, let store = slots.store(for: activeWorkspaceID) {
            lastSeenRuntime?.refreshTerminalQuitConfirmationRisks(in: store)
        }
        slots.recomputeBackgroundedRunningWork(isVisible: isVisible)
        workspacesWithBackgroundedRunningWork = slots.workspacesWithBackgroundedRunningWork
    }

    /// Smart dismiss: tear down an idle slot so the next summon spawns a fresh
    /// shell; a risky slot requires a second dismiss request first. Cmd-W remains
    /// the non-destructive hide-only path for keeping a risky slot alive.
    func dismiss(source: DismissSource = .programmatic) {
        guard let slots else { return }
        #if DEBUG
            assert(panel?.isInsidePointerRekey != true, "dismiss during pointer re-key")
        #endif
        let decision = dismissalDecision(source: source)
        if decision == .needsConfirmation {
            scheduleDismissConfirmationExpiration()
            postDismissConfirmationAnnouncement()
            return
        }

        pendingFocusWork?.cancel()
        pendingFocusWork = nil
        cancelPromotion()
        resetDismissConfirmation()
        deactivateFloatingPanel()
        presentation = .closed
        panelUserPositioned = false
        // Explicit close: a later switch back to this workspace won't auto-restore.
        if let activeWorkspaceID = slots.activeWorkspaceID {
            slots.markClosed(activeWorkspaceID)
        }

        defer {
            slots.recomputeBackgroundedRunningWork(isVisible: isVisible)
            workspacesWithBackgroundedRunningWork = slots.workspacesWithBackgroundedRunningWork
        }

        guard let workspaceID = slots.activeWorkspaceID,
            slots.store(for: workspaceID) != nil
        else {
            return
        }

        let runtime = lastSeenRuntime
        if decision != .hide {
            // Collect daemon ids before teardown drops the store. A destructive
            // dismiss discards the surfaces and there is no reopen path, so a
            // bridged pane's daemon would idle until launch-time GC — kill it
            // detached, mirroring companion close(discardSurfaces:).
            let daemonIDs = floatingDaemonIDs(for: workspaceID)
            tearDownFloatingSlot(workspaceID: workspaceID, runtime: runtime)
            AmxBackend.killSessionsDetached(daemonIDs, context: "floating-dismiss")
        }
    }
}
