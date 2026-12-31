import AppKit
import AwesoMuxConfig
import AwesoMuxCore

extension SidebarSplitController {

    /// One host: the split's sidebar pane is an empty width reservation; the
    /// sidebar renders from this root-level container, which mirrors the pane
    /// frame whenever the sidebar is persistently visible. In HIDDEN mode the
    /// overlay path (`layoutOverlay`) is the geometry authority instead — the two
    /// are mutually exclusive on `isSidebarHidden`.
    func syncSidebarHostFrame() {
        guard !isSidebarHidden else { return }
        let paneFrame = sidebarPaneContainer.frame
        let transformIsIdentity =
            sidebarHostView.layer.map { CATransform3DIsIdentity($0.transform) } ?? true
        // splitViewDidResizeSubviews fires this per divider-drag frame; skip the
        // whole write set when nothing it settles has changed.
        if lastSyncedPaneFrame == paneFrame, !sidebarHostClipView.isHidden, transformIsIdentity {
            return
        }
        sidebarHostClipView.frame = paneFrame
        sidebarHostView.frame = sidebarHostClipView.bounds
        sidebarChild.view.frame = sidebarHostView.bounds
        if let layer = sidebarHostView.layer, !CATransform3DIsIdentity(layer.transform) {
            layer.transform = CATransform3DIdentity
        }
        if sidebarHostClipView.isHidden {
            sidebarHostClipView.isHidden = false
        }
        sidebarHostClipView.presentationTranslationX = { 0 }
        lastSyncedPaneFrame = paneFrame
    }

    /// A hidden ancestor does not force AppKit to resign a first responder on every
    /// path — `endEditing`/`makeFirstResponder(nil)` can be refused, or the key-view
    /// loop can re-land focus inside the sidebar. A keyboard user must never have
    /// focus inside an invisible subtree, so after a hide redirect any stranded
    /// sidebar responder to a known-good destination. Focus still being in the
    /// sidebar here means the handoff never established a destination, so the window
    /// itself is the only good fallback.
    func redirectStrandedSidebarFocusIfNeeded() {
        guard let window = view.window,
            let responder = window.firstResponder as? NSView,
            responder === sidebarChild.view || responder.isDescendant(of: sidebarChild.view)
        else { return }
        window.makeFirstResponder(window)
    }

    func settleHidden() {
        lastSyncedPaneFrame = nil
        interactionMonitor?.pointerChanged(false)
        overlayAnimator?.cancelAndSettle(
            presented: false, width: sidebarHostView.bounds.width, position: sidebarPosition)
        sidebarHostView.layer?.setAffineTransform(.identity)
        sidebarHostClipView.isHidden = true
        hostMode = .hidden
        sidebarChild.view.setAccessibilityHidden(true)
        hostPresentationState.settle(mode: .hidden, effectiveVisibleWidth: 0)
        removeInteractionMonitor()
        redirectStrandedSidebarFocusIfNeeded()
    }

    var sidebarAccessibilityFocusIsActive: Bool {
        if let hasActiveSidebarAccessibilityFocus {
            return hasActiveSidebarAccessibilityFocus()
        }
        if let interactionMonitor {
            return interactionMonitor.hasAccessibilityFocus
        }
        return focusedSidebarAccessibilityElement != nil
    }

    var focusedSidebarAccessibilityElement: Any? {
        if let sidebarAccessibilityFocusedElement {
            guard let element = sidebarAccessibilityFocusedElement() else { return nil }
            return sidebarContainsAccessibilityElement(element) ? element : nil
        }
        if let interactionMonitor {
            return interactionMonitor.focusedAccessibilityElementInsideSidebar
        }
        let element = currentFocusedAccessibilityElement
        guard let element else { return nil }
        return sidebarContainsAccessibilityElement(element) ? element : nil
    }

    var currentFocusedAccessibilityElement: Any? {
        interactionFocusedAccessibilityElement?()
            ?? NSApp.accessibilityFocusedUIElement
    }

    func sidebarContainsAccessibilityElement(_ element: Any) -> Bool {
        interactionMonitor?.containsAccessibilityElement(element)
            ?? SidebarInteractionMonitor.containsAccessibilityElement(
                element, in: sidebarChild.view)
    }

    func installInteractionMonitor() {
        guard isViewLoaded, case .overlay = hostMode, interactionMonitor == nil else { return }
        interactionMonitor = SidebarInteractionMonitor(
            sidebarRoot: sidebarChild.view,
            focusedAccessibilityElement: interactionFocusedAccessibilityElement,
            notificationCenter: interactionNotificationCenter,
            isAccessibilityRefreshRelevant: { [weak self] in
                guard let self, case .overlay = self.hostMode else { return false }
                return true
            },
            accessibilityRefreshDelay: interactionAccessibilityRefreshDelay,
            onActiveChange: { [weak self] active in
                self?.onSidebarInteractionChanged?(active)
            })
    }

    func removeInteractionMonitor() {
        interactionMonitor?.detach()
        interactionMonitor = nil
    }

    func settleDetached() {
        pendingFocusRepair = nil
        lastSyncedPaneFrame = nil
        removeApplicationActivityObservers()
        removeEdgeMouseMovedMonitor()
        edgeTrackingView.invalidatePointer()
        removeInteractionMonitor()
        guard isViewLoaded else { return }
        overlayAnimator?.cancelAndSettle(
            presented: false,
            width: sidebarHostClipView.bounds.width,
            position: sidebarPosition)
        sidebarHostView.layer?.removeAnimation(forKey: SidebarOverlayAnimator.animationKey)
        if isSidebarHidden {
            settleHidden()
        } else {
            // The sidebar stays in the permanent root host; a reattach layout
            // re-mirrors it via `syncSidebarHostFrame`. Hiding the host here matches
            // the prior detach resting state and avoids a stale frame flash.
            sidebarHostView.layer?.transform = CATransform3DIdentity
            sidebarHostClipView.isHidden = true
            sidebarChild.view.setAccessibilityHidden(true)
            hostMode = .persistent(width: sidebarPaneWidth)
            hostPresentationState.settle(
                mode: hostMode, effectiveVisibleWidth: sidebarPaneWidth)
        }
    }

    func settleAttached() {
        guard !isFinalized else { return }
        installApplicationActivityObserversIfNeeded()
        installEdgeMouseMovedMonitorIfNeeded()
        if case .overlay = hostMode {
            installInteractionMonitor()
        }
        guard !isSidebarHidden, case .persistent = hostMode else { return }
        sidebarChild.view.setAccessibilityHidden(false)
        // A detach hid the clip and left a stale frame; re-mirror the pane and
        // un-hide it now instead of waiting for a later layout tick, which could
        // leave a persistently-visible sidebar invisible after reattach. Self-no-ops
        // when hidden.
        syncSidebarHostFrame()
        hostPresentationState.settle(
            mode: hostMode, effectiveVisibleWidth: sidebarPaneWidth)
    }

    private func clearExternalCallbacks() {
        onLiveWidthChange = nil
        onCommitWidth = nil
        onSidebarFocusHandoff = nil
        onEdgePointerMove = nil
        onEdgeExit = nil
        onTrackingAvailabilityLost = nil
        hasActiveSidebarAccessibilityFocus = nil
        sidebarAccessibilityFocusedElement = nil
        onSidebarInteractionChanged = nil
    }

    func finalizeOwnedLifecycle() {
        guard !isFinalized else { return }
        isFinalized = true
        interactionMonitor?.detach()
        interactionMonitor = nil
        clearExternalCallbacks()
        guard isViewLoaded else { return }
        settleDetached()
    }

    func settleFinal() {
        finalizeOwnedLifecycle()
    }

    func installEdgeMouseMovedMonitorIfNeeded() {
        guard
            isEdgeTrackingEnabled,
            isViewLoaded,
            let owningWindow = view.window
        else { return }
        if let localMouseMovedWindow, localMouseMovedWindow !== owningWindow {
            removeEdgeMouseMovedMonitor()
        }
        guard localMouseMovedMonitor == nil else { return }
        let previouslyAcceptedEvents = owningWindow.acceptsMouseMovedEvents
        owningWindow.acceptsMouseMovedEvents = true
        guard
            let monitor = addLocalMouseMovedMonitor(
                .mouseMoved,
                { [weak self] event in
                    guard
                        let self,
                        self.acceptsApplicationPointerEvents,
                        let owningWindow = self.view.window,
                        event.window === owningWindow
                    else { return event }
                    self.edgeTrackingView.synchronizePointer(locationInWindow: event.locationInWindow)
                    return event
                })
        else {
            owningWindow.acceptsMouseMovedEvents = previouslyAcceptedEvents
            return
        }
        localMouseMovedWindow = owningWindow
        windowAcceptedMouseMovesBeforeTracking = previouslyAcceptedEvents
        localMouseMovedMonitor = monitor
    }

    func removeEdgeMouseMovedMonitor() {
        if let localMouseMovedMonitor {
            removeLocalMouseMovedMonitor(localMouseMovedMonitor)
        }
        localMouseMovedWindow?.acceptsMouseMovedEvents =
            windowAcceptedMouseMovesBeforeTracking
        self.localMouseMovedMonitor = nil
        localMouseMovedWindow = nil
        windowAcceptedMouseMovesBeforeTracking = false
    }
}
