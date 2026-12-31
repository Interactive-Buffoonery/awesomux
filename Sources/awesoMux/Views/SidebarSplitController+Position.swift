import AppKit
import AwesoMuxConfig
import AwesoMuxCore

final class SidebarSubviewOrder {
    let sidebar: NSView
    let detail: NSView
    let position: AppearanceConfig.SidebarPosition

    init(sidebar: NSView, detail: NSView, position: AppearanceConfig.SidebarPosition) {
        self.sidebar = sidebar
        self.detail = detail
        self.position = position
    }

    func compare(_ lhs: NSView, _ rhs: NSView) -> ComparisonResult {
        let lhsRank = rank(of: lhs)
        let rhsRank = rank(of: rhs)
        if lhsRank != rhsRank { return lhsRank < rhsRank ? .orderedAscending : .orderedDescending }
        if lhs === rhs { return .orderedSame }
        let lhsAddress = UInt(bitPattern: Unmanaged.passUnretained(lhs).toOpaque())
        let rhsAddress = UInt(bitPattern: Unmanaged.passUnretained(rhs).toOpaque())
        return lhsAddress < rhsAddress ? .orderedAscending : .orderedDescending
    }

    private func rank(of view: NSView) -> Int {
        let leading = position == .left ? sidebar : detail
        let trailing = position == .left ? detail : sidebar
        if view === leading { return 0 }
        if view === trailing { return 1 }
        return 2
    }
}

extension SidebarSplitController {

    // MARK: - Public API

    /// Move the divider so the sidebar pane is `width` points wide, clamped to
    /// `[collapsedWidth, maxSidebarWidth]`. Un-animated.
    func setSidebarWidth(_ width: CGFloat) {
        selectedSidebarWidth = width
        // A deliberate request decides whether the rail is the user's choice: if
        // they're asking for a rail-band width, honor it and don't auto-expand on a
        // later window-widen; otherwise they want an expanded sidebar.
        userChoseRail = width < SidebarWidthPolicy.railThreshold
        // Seed the restore target from the *requested* expanded width, not just
        // rendered ones: a cold launch into a too-narrow window clamps the render
        // straight to the rail, so restore-on-grow would otherwise hand back the
        // policy default instead of the user's persisted width.
        recordIfExpanded(width)
        if isSidebarHidden {
            pendingWidth = width
            return
        }
        guard isViewLoaded, splitView.bounds.width > 0 else {
            pendingWidth = width
            return
        }
        applyPosition(width)
    }

    func setSelectedSidebarWidth(_ width: CGFloat) {
        selectedSidebarWidth = Self.clampedWidth(width, maxWidth: .greatestFiniteMagnitude)
        userChoseRail = selectedSidebarWidth < SidebarWidthPolicy.railThreshold
        recordIfExpanded(selectedSidebarWidth)
        pendingWidth = selectedSidebarWidth
        switch hostMode {
        case .overlay:
            layoutOverlayPreservingAnimation()
            onLiveWidthChange?(selectedSidebarWidth)
        case .persistent:
            setSidebarWidth(selectedSidebarWidth)
        case .hidden:
            break
        }
    }

    @discardableResult
    func setOverlayPresentedImmediately(_ presented: Bool) -> Bool {
        setOverlayPresented(presented, transition: .immediate, reduceMotion: true)
    }

    @discardableResult
    func setOverlayPresented(
        _ presented: Bool,
        transition: SidebarOverlayTransition,
        reduceMotion: Bool
    ) -> Bool {
        guard isSidebarHidden else { return false }
        if presented {
            guard sidebarHostView.layer != nil, overlayAnimator != nil else {
                settleHidden()
                return false
            }
            let wasStablyHidden = hostMode == .hidden
            sidebarHostClipView.isHidden = false
            layoutOverlay(presented: false)
            hostMode = .overlay(width: selectedSidebarWidth)
            installInteractionMonitor()
            hostPresentationState.settle(
                mode: hostMode, effectiveVisibleWidth: selectedSidebarWidth)
            if wasStablyHidden {
                onLiveWidthChange?(sidebarHostClipView.bounds.width)
                overlayAnimator?.cancelAndSettle(
                    presented: false,
                    width: sidebarHostClipView.bounds.width,
                    position: sidebarPosition)
            }
        } else {
            let hasAccessibilityFocus = sidebarAccessibilityFocusIsActive
            guard !hasAccessibilityFocus, interactionMonitor?.isActive != true else {
                interactionMonitor?.synchronizeActiveState()
                return true
            }
            sidebarChild.view.setAccessibilityHidden(true)
        }
        overlayAnimator?.setPresented(
            presented,
            width: sidebarHostClipView.bounds.width,
            position: sidebarPosition,
            transition: transition,
            reduceMotion: reduceMotion
        ) { [weak self] _ in
            self?.finishOverlayTransition(presented: presented)
        }
        return true
    }

    var maxSidebarWidth: CGFloat {
        max(SidebarWidthPolicy.collapsedWidth, paneExtent - terminalMinimumWidth)
    }

    func setSidebarHidden(_ hidden: Bool) {
        setPersistentSidebarVisible(!hidden)
    }

    @discardableResult
    func setPersistentSidebarVisible(_ visible: Bool) -> Bool {
        guard !isFinalized else { return false }
        return applyPersistentSidebarVisible(visible) == .applied
    }

    func deliverPersistentSidebarVisible(
        _ visible: Bool
    ) -> SidebarVisibilityDeliveryResult {
        guard !isFinalized else { return .deferredUntilHostReady }
        guard
            isViewLoaded,
            splitView.bounds.width > 0,
            sidebarHostView.layer != nil
        else { return .deferredUntilHostReady }
        return applyPersistentSidebarVisible(visible)
    }

    private func applyPersistentSidebarVisible(
        _ visible: Bool
    ) -> SidebarVisibilityDeliveryResult {
        if visible {
            if !isSidebarHidden, case .persistent = hostMode { return .applied }
            return performAtomicPersistentShow()
        } else {
            if isSidebarHidden, hostMode == .hidden { return .applied }
            return performAtomicPersistentHide()
        }
    }

    func setEdgeTrackingEnabled(_ enabled: Bool) {
        guard enabled != isEdgeTrackingEnabled else { return }
        isEdgeTrackingEnabled = enabled
        guard isViewLoaded else { return }
        edgeTrackingView.isHidden = !enabled
        if enabled {
            installEdgeMouseMovedMonitorIfNeeded()
        } else {
            removeEdgeMouseMovedMonitor()
            edgeTrackingView.invalidatePointer()
        }
    }

    func sidebarPointerChanged(_ inside: Bool) {
        interactionMonitor?.pointerChanged(inside)
    }

    func resampleSidebarPointer() -> Bool? {
        guard isViewLoaded, let window = view.window else { return nil }
        let windowPoint = window.convertPoint(fromScreen: currentMouseLocation())
        edgeTrackingView.synchronizePointer(locationInWindow: windowPoint)
        let sidebarPoint = sidebarChild.view.convert(windowPoint, from: nil)
        return sidebarChild.view.bounds.contains(sidebarPoint)
    }

    func installCommandHandlers(on proxy: SidebarSplitProxy) {
        guard !isFinalized else { return }
        proxy.setSelectedWidth = { [weak self] width in
            self?.setSelectedSidebarWidth(width)
        }
        proxy.setOverlayVisible = { [weak self] visible, transition, reduceMotion in
            self?.setOverlayPresented(
                visible, transition: transition, reduceMotion: reduceMotion) == true
        }
        proxy.setPersistentVisible = { [weak self] visible in
            guard let self else { return .deferredUntilHostReady }
            return self.deliverPersistentSidebarVisible(visible)
        }
        proxy.setPosition = { [weak self] position in
            self?.setSidebarPosition(position)
        }
        proxy.sidebarPointerChanged = { [weak self] inside in
            self?.sidebarPointerChanged(inside)
        }
        proxy.resampleSidebarPointer = { [weak self] in
            self?.resampleSidebarPointer()
        }
        installedCommandProxy = proxy
        installedCommandHostGeneration = proxy.commandHostDidInstall()
        didPublishUsableCommandHost = false
        publishCommandHostUsableIfNeeded()
    }

    func publishCommandHostUsableIfNeeded() {
        guard
            !isFinalized,
            !didPublishUsableCommandHost,
            let proxy = installedCommandProxy,
            let generation = installedCommandHostGeneration,
            isViewLoaded,
            splitView.bounds.width > 0,
            sidebarHostView.layer != nil
        else { return }
        didPublishUsableCommandHost = true
        proxy.commandHostBecameUsable(for: generation)
    }

    func simulateDividerDragCompletionForTesting() {
        splitView.onDragEnded?()
    }

    var edgeTrackingViewForTesting: SidebarEdgeTrackingView { edgeTrackingView }
    var splitPaneViewsForTesting: [NSView] { splitView.subviews }
    var splitViewForTesting: NSSplitView { splitView }
    var dividerThicknessForTesting: CGFloat { splitView.dividerThickness }
    var sidebarHostViewForTesting: NSView { sidebarHostView }
    var sidebarHostClipViewForTesting: SidebarHostClipView { sidebarHostClipView }
    var hostModeForTesting: SidebarHostMode { hostMode }

    static func dividerCoordinate(
        forSidebarWidth width: CGFloat,
        paneExtent: CGFloat,
        position: AppearanceConfig.SidebarPosition
    ) -> CGFloat {
        let extent = paneExtent.isFinite ? max(0, paneExtent) : 0
        let safeWidth = width.isFinite ? min(max(0, width), extent) : 0
        return position == .left ? safeWidth : extent - safeWidth
    }

    static func sidebarWidth(
        forDividerCoordinate coordinate: CGFloat,
        paneExtent: CGFloat,
        position: AppearanceConfig.SidebarPosition
    ) -> CGFloat {
        let extent = paneExtent.isFinite ? max(0, paneExtent) : 0
        let safeCoordinate = coordinate.isFinite ? min(max(0, coordinate), extent) : 0
        return position == .left ? safeCoordinate : extent - safeCoordinate
    }

    static func clampedWidth(_ proposed: CGFloat, maxWidth: CGFloat) -> CGFloat {
        SidebarWidthPolicy.constrainedLiveWidth(for: proposed, maxWidth: maxWidth)
    }

    /// What a layout-pass reclamp should do. Pure, so the drag-gating policy is
    /// unit-testable without a live `NSSplitView`.
    enum ReclampAction: Equatable {
        case restoreExpanded(CGFloat)
        case clamp(CGFloat)
        case none
    }

    /// Decide the reclamp for one layout pass.
    ///
    /// Restore-on-grow is suppressed during an active divider drag: layout ticks
    /// run inside the drag's nested run loop and `userChoseRail` only flips on
    /// commit, so a sidebar being dragged toward the rail from an expanded start
    /// would satisfy `shouldRestoreExpanded` and get yanked back out — the rail
    /// becomes unreachable by dragging (regression from INT-535 #206).
    ///
    /// The terminal-starvation clamp is NOT suppressed during a drag: a window
    /// shrink concurrent with the drag (display disconnect, Stage Manager) must
    /// still pull the sidebar in so the terminal can't fall below its minimum.
    /// `constrainMaxCoordinate` misses window resizes (see `viewDidLayout`), so the
    /// clamp is the only guard there; it can't fight a real drag because the user
    /// can't drag the divider past `constrainMaxCoordinate` in the first place.
    static func reclampAction(
        currentWidth: CGFloat,
        maxWidth: CGFloat,
        lastExpandedWidth: CGFloat,
        userChoseRail: Bool,
        isDraggingDivider: Bool
    ) -> ReclampAction {
        if !isDraggingDivider,
            SidebarWidthPolicy.shouldRestoreExpanded(
                currentWidth: currentWidth, maxWidth: maxWidth, userChoseRail: userChoseRail
            )
        {
            return .restoreExpanded(lastExpandedWidth)
        }
        let clamped = clampedWidth(currentWidth, maxWidth: maxWidth)
        return clamped == currentWidth ? .none : .clamp(clamped)
    }
}
