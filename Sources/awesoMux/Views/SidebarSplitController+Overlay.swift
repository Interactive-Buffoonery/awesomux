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

extension SidebarSplitController {

    /// Preserves whatever's currently focused inside a hidden-but-overlaid
    /// sidebar before a settle (`settleHidden()`, called from
    /// `settleTransientOverlayIfNeeded()`) redirects it to the window with no
    /// memory of the original target. `didBecomeActiveNotification`/
    /// `didBecomeKeyNotification`/`GhosttySurfaceFocusReadiness`/
    /// `didWakeNotification` all consume `pendingFocusRepair` unconditionally
    /// on whatever caused it (via `recoverApplicationFocusIfReady`), so
    /// capturing here is sufficient — no bespoke wake-side capture logic is
    /// needed, only the wake-side consumption trigger the sleep observer's
    /// comment describes.
    private func captureFocusRepairBeforeSettling() {
        if isSidebarHidden {
            let existingRecovery = pendingFocusRepair
            let currentAccessibilityFocus = sidebarAccessibilityFocusIsActive
            let currentKeyboardFocus =
                sidebarKeyboardFocusView(for: view.window?.firstResponder) != nil
            let requiresKeyboardFocus =
                existingRecovery?.request.requiresKeyboardFocus == true || currentKeyboardFocus
            let requiresAccessibilityFocus =
                existingRecovery?.request.requiresAccessibilityFocus == true
                || currentAccessibilityFocus
            if requiresKeyboardFocus || requiresAccessibilityFocus {
                let currentSidebarAccessibilityElement =
                    currentAccessibilityFocus ? focusedSidebarAccessibilityElement : nil
                pendingFocusRepair = SidebarApplicationFocusRecovery(
                    request: SidebarFocusHandoffRequest(
                        requiresKeyboardFocus: requiresKeyboardFocus,
                        requiresAccessibilityFocus: requiresAccessibilityFocus),
                    sidebarAccessibilityElement: requiresAccessibilityFocus
                        ? currentSidebarAccessibilityElement
                            ?? existingRecovery?.sidebarAccessibilityElement
                        : nil)
                _ = clearSidebarKeyboardFocusIfNeeded(in: view.window)
            }
        } else {
            pendingFocusRepair = nil
        }
    }

    func finishOverlayTransition(presented: Bool) {
        if presented {
            sidebarChild.view.setAccessibilityHidden(false)
            hostPresentationState.settle(
                mode: hostMode, effectiveVisibleWidth: sidebarHostClipView.bounds.width)
        } else {
            settleHidden()
        }
    }

    func layoutOverlayPreservingAnimation(deferringPublication: Bool = false) {
        let oldWidth = sidebarHostClipView.bounds.width
        layoutOverlay(presented: true)
        let newWidth = sidebarHostClipView.bounds.width
        hostMode = .overlay(width: newWidth)
        if deferringPublication {
            // viewDidLayout path: writing @Observable state synchronously inside an
            // AppKit layout pass invalidates the SwiftUI titlebar that owns this
            // representable and can re-enter layout (the codebase's documented
            // crash class). Frames are already applied above; publish one hop later.
            DispatchQueue.main.async { [weak self] in
                guard let self, case .overlay = self.hostMode else { return }
                self.publishOverlayLayout(oldWidth: oldWidth, newWidth: newWidth)
            }
        } else {
            publishOverlayLayout(oldWidth: oldWidth, newWidth: newWidth)
        }
    }

    private func publishOverlayLayout(oldWidth: CGFloat, newWidth: CGFloat) {
        hostPresentationState.settle(mode: hostMode, effectiveVisibleWidth: newWidth)
        guard oldWidth > 0, oldWidth != newWidth,
            let requestedPresented = overlayAnimator?.requestedPresentedState
        else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        overlayAnimator?.reframe(
            fromWidth: oldWidth,
            toWidth: newWidth,
            position: sidebarPosition,
            transition: .hover,
            reduceMotion: reduceMotion
        ) { [weak self] _ in
            self?.finishOverlayTransition(presented: requestedPresented)
        }
    }

    func layoutOverlay(presented: Bool) {
        let width = Self.dividerCoordinate(
            forSidebarWidth: selectedSidebarWidth, paneExtent: paneExtent, position: .left)
        let originX = sidebarPosition == .left ? 0 : view.bounds.maxX - width
        sidebarHostClipView.frame = CGRect(x: originX, y: 0, width: width, height: view.bounds.height)
        sidebarHostView.frame = sidebarHostClipView.bounds
        sidebarHostView.autoresizingMask = [.width, .height]
        sidebarChild.view.frame = sidebarHostView.bounds
        let hiddenTranslation = sidebarPosition == .left ? -width : width
        sidebarHostClipView.presentationTranslationX = { [weak overlayAnimator] in
            overlayAnimator?.currentTranslation ?? (presented ? 0 : hiddenTranslation)
        }
    }

    var paneExtent: CGFloat {
        max(0, splitView.bounds.width - splitView.dividerThickness)
    }

    func setDividerPosition(_ width: CGFloat) {
        let coordinate = Self.dividerCoordinate(
            forSidebarWidth: width, paneExtent: paneExtent, position: sidebarPosition
        )
        isSettingPositionProgrammatically = true
        splitView.setPosition(coordinate, ofDividerAt: 0)
        isSettingPositionProgrammatically = false
    }

    func applyPosition(_ width: CGFloat) {
        let target = Self.clampedWidth(width, maxWidth: maxSidebarWidth)
        setDividerPosition(target)
        let rendered = sidebarPaneWidth
        hostMode = .persistent(width: rendered)
        recordIfExpanded(rendered)
        // Report the rendered pane width, not just the requested target. AppKit
        // can preserve a wider child during first layout or constraint pressure;
        // SwiftUI's sidebar mode must follow the pane that actually rendered.
        onLiveWidthChange?(rendered)
        hostPresentationState.settle(mode: hostMode, effectiveVisibleWidth: rendered)
    }

    func applyHiddenPosition() {
        // `sidebarPaneWidth > 0` is load-bearing: re-issuing setPosition(0) on an
        // already-collapsed pane from viewDidLayout is what caused the hidden
        // cold-launch layout recursion (see persistedHiddenColdLaunch regression
        // test). Do not "simplify" this guard back to a bounds-only check.
        guard isViewLoaded, splitView.bounds.width > 0, sidebarPaneWidth > 0 else { return }
        setDividerPosition(0)
    }

    /// Remember the last expanded width so restore-on-grow has a target. Rail
    /// widths are deliberately ignored — they are never a restore destination.
    func recordIfExpanded(_ width: CGFloat) {
        if width >= SidebarWidthPolicy.railThreshold {
            lastExpandedPaneWidth = width
        }
    }

    func reclampToBounds() {
        guard !isSidebarHidden, splitView.bounds.width > 0 else { return }
        switch Self.reclampAction(
            currentWidth: sidebarPaneWidth,
            maxWidth: maxSidebarWidth,
            lastExpandedWidth: lastExpandedPaneWidth,
            userChoseRail: userChoseRail,
            isDraggingDivider: splitView.isTrackingDividerDrag
        ) {
        case let .restoreExpanded(width), let .clamp(width):
            applyPosition(width)
        case .none:
            break
        }
    }

    // MARK: - NSSplitViewDelegate

    func splitView(
        _ splitView: NSSplitView,
        constrainMinCoordinate proposedMinimumPosition: CGFloat,
        ofSubviewAt dividerIndex: Int
    ) -> CGFloat {
        if isSidebarHidden { return sidebarPosition == .left ? 0 : paneExtent }
        return sidebarPosition == .left
            ? SidebarWidthPolicy.collapsedWidth
            : terminalMinimumWidth
    }

    func splitView(
        _ splitView: NSSplitView,
        constrainMaxCoordinate proposedMaximumPosition: CGFloat,
        ofSubviewAt dividerIndex: Int
    ) -> CGFloat {
        if isSidebarHidden { return sidebarPosition == .left ? 0 : paneExtent }
        return sidebarPosition == .left
            ? maxSidebarWidth
            : paneExtent - SidebarWidthPolicy.collapsedWidth
    }

    /// The sidebar is either the tight rail or a readable full-rows width — never
    /// parked in the dead zone between. Snapping a proposed divider position in that
    /// zone to the nearer edge means dragging out of the rail jumps straight to full
    /// rows (no wide, empty rail), and dragging in jumps straight to the tight rail.
    func splitView(
        _ splitView: NSSplitView,
        constrainSplitPosition proposedPosition: CGFloat,
        ofSubviewAt dividerIndex: Int
    ) -> CGFloat {
        if isSidebarHidden { return sidebarPosition == .left ? 0 : paneExtent }
        let width = Self.sidebarWidth(
            forDividerCoordinate: proposedPosition, paneExtent: paneExtent, position: sidebarPosition
        )
        let rail = SidebarWidthPolicy.collapsedWidth
        let full = SidebarWidthPolicy.railThreshold
        guard width > rail, width < full else { return proposedPosition }
        let snapped = width < (rail + full) / 2 ? rail : full
        return Self.dividerCoordinate(
            forSidebarWidth: snapped, paneExtent: paneExtent, position: sidebarPosition
        )
    }

    /// Sidebar holds its absolute width; the detail/terminal pane absorbs window
    /// resize. (Bare-NSSplitView equivalent of a high sidebar holdingPriority.)
    func splitView(_ splitView: NSSplitView, shouldAdjustSizeOfSubview view: NSView) -> Bool {
        view !== sidebarPaneContainer
    }

    func splitViewDidResizeSubviews(_ notification: Notification) {
        // Mirror the reserved pane into the host on every resize (divider drag,
        // programmatic setPosition, window layout). The sync is idempotent and
        // no-ops while hidden, so it is safe ahead of the echo-suppression guard.
        syncSidebarHostFrame()
        guard !isSettingPositionProgrammatically, !isSidebarHidden else {
            return
        }
        let width = sidebarPaneWidth
        // A user divider drag into expanded territory is the other source of a
        // restore target, so record it here too.
        recordIfExpanded(width)
        onLiveWidthChange?(width)
        hostMode = .persistent(width: width)
        hostPresentationState.settle(mode: hostMode, effectiveVisibleWidth: width)
    }
}
