import AppKit
import AwesoMuxConfig
import AwesoMuxCore

extension SidebarSplitController {

    func installApplicationActivityObserversIfNeeded() {
        guard applicationActivityObservations.isEmpty else { return }
        acceptsApplicationPointerEvents = applicationIsActive()
        edgeTrackingView.acceptsPointerUpdates = acceptsApplicationPointerEvents
        applicationActivityObservations.append(
            interactionNotificationCenter.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.acceptsApplicationPointerEvents = false
                    self.edgeTrackingView.acceptsPointerUpdates = false
                    self.captureFocusRepairBeforeSettling()
                    self.settleTransientOverlayIfNeeded()
                }
            })
        applicationActivityObservations.append(
            interactionNotificationCenter.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.acceptsApplicationPointerEvents = true
                    self.edgeTrackingView.acceptsPointerUpdates = true
                    // AppKit does not guarantee `didBecomeKey` fires after the app is
                    // active. On a key-first reactivation (the primary window is already
                    // key when the app reactivates) the repair's app-active guard skips
                    // the `didBecomeKey` firing and nothing retries, stranding a pending
                    // repair. Retrying on activation closes that ordering hole; every
                    // precondition is re-checked inside `recoverApplicationFocusIfReady`,
                    // so a redundant fire on the ordinary path is a no-op.
                    guard let window = self.view.window else { return }
                    self.recoverApplicationFocusIfReady(in: window)
                }
            })
        installFocusReadinessObservers()
        installSleepObservers()
    }

    private func installFocusReadinessObservers() {
        applicationActivityObservations.append(
            interactionNotificationCenter.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                nonisolated(unsafe) let notification = notification
                MainActor.assumeIsolated {
                    guard let self, let window = notification.object as? NSWindow else { return }
                    self.windowDidBecomeKey(window)
                }
            })
        applicationActivityObservations.append(
            interactionNotificationCenter.addObserver(
                forName: GhosttySurfaceFocusReadiness.didBecomeReadyNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                nonisolated(unsafe) let notification = notification
                MainActor.assumeIsolated {
                    guard let self,
                        self.pendingFocusRepair != nil,
                        let surface = GhosttySurfaceFocusReadiness.surface(from: notification),
                        let window = self.view.window,
                        surface.window === window,
                        window.isAwesoMuxPrimaryContentWindow,
                        self.applicationIsActive(),
                        window.isVisible,
                        window.isKeyWindow
                    else { return }
                    self.recoverApplicationFocusIfReady(in: window)
                }
            })
    }

    private func installSleepObservers() {
        if workspaceSleepObserver == nil {
            // Shares `captureFocusRepairBeforeSettling()` +
            // `settleTransientOverlayIfNeeded()` with the resignation handler
            // above — NOT its pointer-acceptance-disabling: sleep isn't
            // app-to-app deactivation. Only `didBecomeActiveNotification`
            // restores `acceptsApplicationPointerEvents` — the
            // `didWakeNotification` observer below is a guarded recovery
            // trigger only and deliberately leaves pointer acceptance alone
            // (see its own comment for why). The focus capture DOES need to
            // run here too —
            // whichever of sleep or resignation fires first is the one and
            // only chance to record what was focused before `settleHidden()`
            // redirects it to the window with no memory of the target;
            // skipping the capture on sleep would silently defeat
            // resignation's capture if resignation fires afterward, since by
            // then there is nothing left in the sidebar to notice as focused.
            // On its own center (see `workspaceNotificationCenter`'s doc
            // comment), not folded into `applicationActivityObservations`.
            workspaceSleepObserver = workspaceNotificationCenter.addObserver(
                forName: NSWorkspace.willSleepNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.captureFocusRepairBeforeSettling()
                    self.settleTransientOverlayIfNeeded()
                }
            }
        }
        if workspaceWakeObserver == nil {
            // The ONLY reliable trigger for `recoverApplicationFocusIfReady`
            // when the app/window were already active and key going into
            // sleep: a real wake with no intervening app-activation
            // transition fires neither `didBecomeActiveNotification` nor
            // `didBecomeKeyNotification` (both are activation-transition
            // notifications, not wake notifications), which would otherwise
            // strand a `pendingFocusRepair` captured by the sleep observer
            // above with nothing left to consume it. Does NOT touch
            // `acceptsApplicationPointerEvents` — sleep never disabled it
            // (that stays exclusive to resignation, see above), and forcing
            // it back on here would be wrong if resignation fired before
            // sleep and `didBecomeActiveNotification` hasn't happened yet:
            // the app would still be genuinely inactive.
            // `recoverApplicationFocusIfReady` is idempotent/safely
            // re-entrant — every precondition (pending repair, app active,
            // window key) is re-checked inside it, so a redundant fire
            // alongside the other three triggers is a no-op.
            workspaceWakeObserver = workspaceNotificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let window = self.view.window else { return }
                    self.recoverApplicationFocusIfReady(in: window)
                }
            }
        }
    }

    private func windowDidBecomeKey(_ window: NSWindow) {
        guard pendingFocusRepair != nil else { return }
        guard window === view.window else { return }
        recoverApplicationFocusIfReady(in: window)
    }

    private func recoverApplicationFocusIfReady(in window: NSWindow) {
        guard pendingFocusRepair != nil,
            applicationIsActive(),
            window === view.window,
            window.isVisible,
            window.isKeyWindow
        else { return }
        reduceApplicationFocusRecovery(for: window)
        guard let recovery = pendingFocusRepair else { return }

        let outcome = onSidebarFocusHandoff?(recovery.request)
        let keyboardSucceeded =
            !recovery.request.requiresKeyboardFocus
            || outcome.map { hasVerifiedKeyboardFocus($0, in: window) } == true
        let accessibilitySucceeded =
            !recovery.request.requiresAccessibilityFocus
            || outcome.map { hasVerifiedAccessibilityFocus($0, in: window) } == true
        if keyboardSucceeded, accessibilitySucceeded {
            if recovery.request.requiresAccessibilityFocus,
                let element = recovery.sidebarAccessibilityElement as? NSAccessibilityProtocol,
                sidebarContainsAccessibilityElement(element)
            {
                element.setAccessibilityFocused(false)
            }
            pendingFocusRepair = nil
            return
        }
        pendingFocusRepair = SidebarApplicationFocusRecovery(
            request: SidebarFocusHandoffRequest(
                requiresKeyboardFocus: !keyboardSucceeded,
                requiresAccessibilityFocus: !accessibilitySucceeded),
            sidebarAccessibilityElement: accessibilitySucceeded
                ? nil : recovery.sidebarAccessibilityElement)
    }

    private func reduceApplicationFocusRecovery(for window: NSWindow) {
        guard let recovery = pendingFocusRepair,
            window.isVisible,
            window.isKeyWindow
        else { return }
        let requiresKeyboardFocus =
            recovery.request.requiresKeyboardFocus
            && !hasVisibleKeyboardFocusOutsideSidebar(in: window)
        let requiresAccessibilityFocus =
            recovery.request.requiresAccessibilityFocus
            && !hasVisibleAccessibilityFocusOutsideSidebar(in: window)
        guard requiresKeyboardFocus || requiresAccessibilityFocus else {
            pendingFocusRepair = nil
            return
        }
        pendingFocusRepair = SidebarApplicationFocusRecovery(
            request: SidebarFocusHandoffRequest(
                requiresKeyboardFocus: requiresKeyboardFocus,
                requiresAccessibilityFocus: requiresAccessibilityFocus),
            sidebarAccessibilityElement: requiresAccessibilityFocus
                ? recovery.sidebarAccessibilityElement : nil)
    }

    func removeApplicationActivityObservers() {
        applicationActivityObservations.forEach(interactionNotificationCenter.removeObserver)
        applicationActivityObservations.removeAll()
        if let workspaceSleepObserver {
            workspaceNotificationCenter.removeObserver(workspaceSleepObserver)
        }
        workspaceSleepObserver = nil
        if let workspaceWakeObserver {
            workspaceNotificationCenter.removeObserver(workspaceWakeObserver)
        }
        workspaceWakeObserver = nil
    }

    /// Settle-only subset shared by app resignation and system sleep:
    /// invalidate stale pointer tracking and collapse a presented overlay.
    /// Deliberately excludes resignation-specific bookkeeping (pointer-
    /// acceptance flags) — see the sleep observer registration for why. Does
    /// NOT exclude focus-repair capture: `settleHidden()` below redirects any
    /// stranded sidebar focus straight to the window with no memory of what
    /// was focused, so `captureFocusRepairBeforeSettling()` must always run
    /// first — whichever of sleep/resignation fires first is the one that
    /// gets the one chance to capture; if it settles without capturing,
    /// there is nothing left to capture by the time the other one runs.
    private func settleTransientOverlayIfNeeded() {
        onTrackingAvailabilityLost?()
        if isSidebarHidden {
            settleHidden()
        }
    }
}
