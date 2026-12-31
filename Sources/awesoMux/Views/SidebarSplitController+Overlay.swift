import AppKit
import AwesoMuxConfig
import AwesoMuxCore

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
    func captureFocusRepairBeforeSettling() {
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
