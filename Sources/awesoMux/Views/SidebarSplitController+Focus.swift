import AppKit
import AwesoMuxConfig
import AwesoMuxCore

extension SidebarSplitController {

    // MARK: - Internals

    private func handOffSidebarFocusIfNeeded(requiresAccessibilityFocus: Bool) -> Bool {
        let window = view.window
        let responderView = window?.firstResponder as? NSView
        let sidebarKeyboardFocus = sidebarKeyboardFocusView(for: responderView)
        let keyboardFocusIsInSidebar = sidebarKeyboardFocus != nil
        guard keyboardFocusIsInSidebar || requiresAccessibilityFocus else { return true }
        let originalResponder = keyboardFocusOwner(for: responderView)
        let originalSidebarAccessibilityElement =
            requiresAccessibilityFocus ? focusedSidebarAccessibilityElement : nil

        let request = SidebarFocusHandoffRequest(
            requiresKeyboardFocus: keyboardFocusIsInSidebar,
            requiresAccessibilityFocus: requiresAccessibilityFocus)
        let outcome = onSidebarFocusHandoff?(request)
        let keyboardHandoffSucceeded =
            !keyboardFocusIsInSidebar
            || outcome.map { hasVerifiedKeyboardFocus($0, in: window) } == true
        let accessibilityHandoffSucceeded =
            !requiresAccessibilityFocus
            || outcome.map { hasVerifiedAccessibilityFocus($0, in: window) } == true
        guard keyboardHandoffSucceeded, accessibilityHandoffSucceeded else {
            restoreSidebarFocus(
                responder: originalResponder,
                accessibilityElement: originalSidebarAccessibilityElement,
                in: window)
            return false
        }
        if requiresAccessibilityFocus,
            let element = originalSidebarAccessibilityElement as? NSAccessibilityProtocol,
            sidebarContainsAccessibilityElement(element)
        {
            element.setAccessibilityFocused(false)
        }
        return true
    }

    func sidebarKeyboardFocusView(for responder: NSResponder?) -> NSView? {
        guard let view = responder as? NSView else { return nil }
        if let fieldEditor = view as? NSTextView,
            fieldEditor.isFieldEditor,
            let owner = fieldEditor.delegate as? NSView,
            owner === sidebarChild.view || owner.isDescendant(of: sidebarChild.view)
        {
            return owner
        }
        if view === sidebarChild.view || view.isDescendant(of: sidebarChild.view) {
            return view
        }
        return nil
    }

    func clearSidebarKeyboardFocusIfNeeded(in window: NSWindow?) -> Bool {
        guard let window,
            sidebarKeyboardFocusView(for: window.firstResponder) != nil
        else { return true }
        window.endEditing(for: nil)
        if sidebarKeyboardFocusView(for: window.firstResponder) == nil {
            return true
        }
        guard window.makeFirstResponder(nil) else { return false }
        return sidebarKeyboardFocusView(for: window.firstResponder) == nil
    }

    private func keyboardFocusOwner(for responder: NSResponder?) -> NSView? {
        guard let view = responder as? NSView else { return nil }
        if let fieldEditor = view as? NSTextView,
            fieldEditor.isFieldEditor,
            let owner = fieldEditor.delegate as? NSView
        {
            return owner
        }
        return view
    }

    func hasVisibleKeyboardFocusOutsideSidebar(in window: NSWindow?) -> Bool {
        guard let window, let responderView = window.firstResponder as? NSView,
            sidebarKeyboardFocusView(for: responderView) == nil
        else { return false }
        let focusView = keyboardFocusOwner(for: responderView) ?? responderView
        return isVisibleKeyView(focusView, in: window)
    }

    func hasVerifiedKeyboardFocus(
        _ outcome: SidebarFocusHandoffOutcome,
        in window: NSWindow?
    ) -> Bool {
        guard outcome.keyboardFocusSucceeded,
            let window,
            isValidHandoffDestination(outcome.destination, in: window),
            let responder = window.firstResponder
        else { return false }
        return keyboardFocusOwner(for: responder) === outcome.destination
    }

    func hasVerifiedAccessibilityFocus(
        _ outcome: SidebarFocusHandoffOutcome,
        in window: NSWindow?
    ) -> Bool {
        guard outcome.accessibilityFocusSucceeded,
            let window,
            isValidHandoffDestination(outcome.destination, in: window),
            outcome.destination.isAccessibilityFocused(),
            let focusedElement = currentFocusedAccessibilityElement
        else { return false }
        return SidebarInteractionMonitor.containsAccessibilityElement(
            focusedElement, in: outcome.destination)
    }

    private func isValidHandoffDestination(_ destination: NSView, in window: NSWindow) -> Bool {
        guard destination.window === window,
            let root = window.contentView,
            destination === root || destination.isDescendant(of: root),
            destination !== sidebarChild.view,
            !destination.isDescendant(of: sidebarChild.view)
        else { return false }
        return isVisibleKeyView(destination, in: window)
    }

    func hasVisibleAccessibilityFocusOutsideSidebar(in window: NSWindow) -> Bool {
        guard window.isVisible, window.isKeyWindow,
            let root = window.contentView,
            let element = currentFocusedAccessibilityElement,
            !sidebarContainsAccessibilityElement(element),
            SidebarInteractionMonitor.containsAccessibilityElement(element, in: root),
            let focusView = accessibilityFocusView(for: element)
        else { return false }
        return isVisibleKeyView(focusView, in: window)
    }

    private func accessibilityFocusView(for element: Any) -> NSView? {
        SidebarInteractionMonitor.accessibilityAncestorView(of: element)
    }

    private func isVisibleKeyView(_ view: NSView, in window: NSWindow) -> Bool {
        guard view.window === window, let root = window.contentView else { return false }
        var current: NSView? = view
        while let ancestor = current {
            if ancestor.isHidden || ancestor.alphaValue == 0 { return false }
            current = ancestor.superview
        }

        let clippedBounds = view.bounds.intersection(view.visibleRect)
        guard !clippedBounds.isEmpty else { return false }
        let frameInRoot = view.convert(clippedBounds, to: root)
        let rootVisibleBounds = root.bounds.intersection(root.visibleRect)
        return frameInRoot.intersects(rootVisibleBounds)
    }

    private func restoreSidebarFocus(
        responder: NSView?,
        accessibilityElement: Any?,
        in window: NSWindow?
    ) {
        guard isFocusHandoffReady(in: window) else { return }
        if let window, let responder, isVisibleKeyView(responder, in: window) {
            window.makeFirstResponder(responder)
        }
        if let accessibilityElement = accessibilityElement as? NSAccessibilityProtocol,
            sidebarContainsAccessibilityElement(accessibilityElement)
        {
            accessibilityElement.setAccessibilityFocused(true)
        }
    }

    private func isFocusHandoffReady(in window: NSWindow?) -> Bool {
        applicationIsActive() && window?.isVisible == true && window?.isKeyWindow == true
    }

    func performAtomicPersistentShow() -> SidebarVisibilityDeliveryResult {
        guard isViewLoaded, splitView.bounds.width > 0, sidebarHostView.layer != nil else {
            if isSidebarHidden {
                setEdgeTrackingEnabled(true)
            }
            return .deferredUntilHostReady
        }
        // The sidebar never moves — it already lives in `sidebarHostView`. This is
        // a pure geometry settle: the reserved pane expands and the host mirrors it.
        overlayAnimator?.cancelAndSettle(
            presented: true, width: sidebarHostClipView.bounds.width, position: sidebarPosition)
        sidebarHostView.layer?.removeAnimation(forKey: SidebarOverlayAnimator.animationKey)
        isSidebarHidden = false
        // Force a full re-mirror on show even if the pane frame matches the last
        // synced value (the host was hidden meanwhile).
        lastSyncedPaneFrame = nil
        let target = Self.clampedWidth(selectedSidebarWidth, maxWidth: maxSidebarWidth)
        pendingWidth = nil
        hostMode = .persistent(width: target)
        // Keep the zero-duration / disabled-actions wrapper: the layer-transform,
        // clip-visibility, divider, and a11y mutations can still expose one-frame
        // implicit-animation mismatches even though nothing reparents anymore.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            sidebarChild.view.setAccessibilityHidden(false)
            setDividerPosition(target)
            splitView.layoutSubtreeIfNeeded()
            syncSidebarHostFrame()
        }
        let rendered = sidebarPaneWidth
        hostMode = .persistent(width: rendered)
        recordIfExpanded(rendered)
        onLiveWidthChange?(rendered)
        hostPresentationState.settle(mode: hostMode, effectiveVisibleWidth: rendered)
        setEdgeTrackingEnabled(false)
        removeInteractionMonitor()
        pendingFocusRepair = nil
        return .applied
    }

    private func prepareFocusForPersistentHide() -> Bool {
        if isViewLoaded {
            let requiresAccessibilityFocus = sidebarAccessibilityFocusIsActive
            let requiresKeyboardFocus =
                sidebarKeyboardFocusView(for: view.window?.firstResponder) != nil
            if requiresKeyboardFocus || requiresAccessibilityFocus,
                !isFocusHandoffReady(in: view.window)
            {
                pendingFocusRepair = SidebarApplicationFocusRecovery(
                    request: SidebarFocusHandoffRequest(
                        requiresKeyboardFocus: requiresKeyboardFocus,
                        requiresAccessibilityFocus: requiresAccessibilityFocus),
                    sidebarAccessibilityElement: requiresAccessibilityFocus
                        ? focusedSidebarAccessibilityElement : nil)
                guard clearSidebarKeyboardFocusIfNeeded(in: view.window) else {
                    pendingFocusRepair = nil
                    return false
                }
            } else {
                guard
                    handOffSidebarFocusIfNeeded(
                        requiresAccessibilityFocus: requiresAccessibilityFocus)
                else { return false }
            }
        }
        return true
    }

    func performAtomicPersistentHide() -> SidebarVisibilityDeliveryResult {
        guard prepareFocusForPersistentHide() else { return .rejected }
        guard isViewLoaded, splitView.bounds.width > 0, sidebarHostView.layer != nil else {
            isSidebarHidden = true
            settleHidden()
            applyHiddenPosition()
            setEdgeTrackingEnabled(true)
            return .applied
        }
        pendingWidth = selectedSidebarWidth
        recordIfExpanded(sidebarPaneWidth)
        // Keep the zero-duration / disabled-actions wrapper around the settlement
        // block: the host frame collapse, layer-transform reset, clip-visibility,
        // divider, and a11y mutations can still expose one-frame implicit-animation
        // mismatches even though nothing reparents anymore.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            overlayAnimator?.cancelAndSettle(
                presented: false, width: sidebarHostClipView.bounds.width, position: sidebarPosition)
            sidebarHostView.layer?.removeAnimation(forKey: SidebarOverlayAnimator.animationKey)
            interactionMonitor?.pointerChanged(false)
            isSidebarHidden = true
            hostMode = .hidden
            applyHiddenPosition()
            splitView.layoutSubtreeIfNeeded()
            // The sidebar renders from the root container full-time; collapse the
            // host onto the now-zero-width spacer pane so a hidden sidebar has zero
            // width (the moved-into-collapsing-pane behavior the old dual host gave).
            sidebarHostClipView.frame = sidebarPaneContainer.frame
            sidebarHostView.frame = sidebarHostClipView.bounds
            sidebarChild.view.frame = sidebarHostView.bounds
            sidebarHostView.layer?.transform = CATransform3DIdentity
            sidebarHostClipView.isHidden = true
            sidebarChild.view.setAccessibilityHidden(true)
        }
        lastSyncedPaneFrame = nil
        removeInteractionMonitor()
        hostPresentationState.settle(mode: .hidden, effectiveVisibleWidth: 0)
        setEdgeTrackingEnabled(true)
        redirectStrandedSidebarFocusIfNeeded()
        return .applied
    }

    var sidebarPaneWidth: CGFloat {
        sidebarPaneContainer.frame.width
    }
}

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
    private func redirectStrandedSidebarFocusIfNeeded() {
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

    private var currentFocusedAccessibilityElement: Any? {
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

    private func removeInteractionMonitor() {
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
