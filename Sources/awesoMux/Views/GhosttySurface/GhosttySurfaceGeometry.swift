import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import GhosttyKit

extension GhosttySurfaceNSView {
    func mountedSizeDidChange(_ size: CGSize) {
        updateSurfaceSize(size, creatingIfNeeded: true)
    }

    func sizeDidChange(_ size: CGSize) {
        updateSurfaceSize(size, creatingIfNeeded: false)
    }

    func updateSurfaceSize(
        _ size: CGSize,
        creatingIfNeeded: Bool,
        forceImmediateApply: Bool = false
    ) {
        contentSize = size

        if creatingIfNeeded {
            scheduleSurfaceCreationIfNeeded()
        }

        guard surface != nil,
            size.width > 0,
            size.height > 0
        else {
            return
        }

        let backingSize = backingSize(for: size)
        let xScale = backingSize.width / size.width
        let yScale = backingSize.height / size.height
        // `CGFloat.ulpOfOne` (~2.22e-16) is too tight — during display
        // reconfiguration (screen disconnect, main-display switch) the
        // per-axis backing scales can transiently disagree by more than that
        // even though they're conceptually the same value. `1e-6` keeps the
        // intent (catch a genuinely anisotropic backing) without DEBUG
        // crashes on normal screen-switching workflows.
        assert(abs(xScale - yScale) < 1e-6)
        let geometry = SurfaceBackingGeometry(
            pointSize: size,
            backingScale: xScale
        )
        let state = SurfaceBackingState(
            geometry: geometry,
            isVisible: windowIsVisible
        )

        switch SurfaceResizeUpdatePolicy.decision(
            lastApplied: lifecycleState.lastAppliedSurfaceBackingState,
            next: state,
            isInLiveResize: forceImmediateApply ? false : inLiveResize
        ) {
        case .applyImmediately:
            applySurfaceBackingState(state)

        case .deferUntilSettled:
            // Coalesced: a window live-resize is in progress. We suppress the
            // per-frame push and let `viewDidEndLiveResize` re-derive and apply
            // the settled size once the drag finishes. `contentSize` (set above)
            // keeps tracking the latest proposed size, so the flush is current.
            break

        case .skip:
            break
        }
    }

    func applySurfaceBackingState(_ state: SurfaceBackingState) {
        guard lifecycleState.lastAppliedSurfaceBackingState != state,
            let surface
        else {
            return
        }

        logSurfaceGeometryDiagnostics(
            event: "surface-set-size",
            geometry: state.geometry,
            visible: state.isVisible
        )

        ghostty_surface_set_content_scale(
            surface,
            state.geometry.scale,
            state.geometry.scale
        )
        ghostty_surface_set_size(surface, state.geometry.width, state.geometry.height)
        let nativeSize = ghostty_surface_size(surface)
        refreshBrowserInset()
        widestObservedScrollbackColumns = max(
            widestObservedScrollbackColumns,
            UInt64(nativeSize.columns)
        )
        logNativeSurfaceSizeDiagnostics(event: "surface-native-size-after-set")
        pushSurfaceOcclusion(surface, isVisible: state.isVisible, source: "backing-state-apply")
        lifecycleState.lastAppliedSurfaceBackingState = state
        invalidateSurfaceAfterResize()
    }

    /// A split collapse or pane swap can change containers within one window,
    /// skipping `viewDidMoveToWindow`. libghostty drives its own rendering
    /// and would keep the stale scale, size and occlusion.
    ///
    /// Invalidate now so `mount()`'s trailing `synchronizeLayout()` applies
    /// the new container's settled geometry immediately. Pushing here would
    /// use the previous container's `contentSize` and reflow the PTY twice.
    func surfaceWasRemounted() {
        lifecycleState.lastAppliedSurfaceBackingState = nil
        updateSurfaceDisplayID()
        if surface != nil, windowIsVisible {
            runtime.noteSurfaceVisibility(paneID: paneID, isVisible: true)
        }
    }

    /// Single funnel for `ghostty_surface_set_occlusion` so every visibility
    /// push is observable. Occlusion is what pauses/resumes libghostty's
    /// self-driven renderer; a surface that never sees a `visible=true` push
    /// after a remount stays paused and renders blank.
    func pushSurfaceOcclusion(
        _ surface: ghostty_surface_t,
        isVisible: Bool,
        source: String
    ) {
        ghostty_surface_set_occlusion(surface, isVisible)
        if Self.terminalDiagnosticsEnabled {
            Self.terminalDiagnosticsLogger.info(
                """
                terminal-diagnostics event=surface-occlusion-push \
                pane=\(self.paneID.uuidString.prefix(8), privacy: .public) \
                visible=\(isVisible, privacy: .public) \
                source=\(source, privacy: .public)
                """
            )
        }
    }

    func scheduleSurfaceCreationIfNeeded() {
        guard surface == nil,
            runtime.isReady,
            contentSize.width > 0,
            contentSize.height > 0
        else {
            return
        }

        guard windowIsVisible else {
            lifecycleState.coldStartCreationState = ColdStartSurfaceCreationState()
            lifecycleState.windowFrameSettleState = WindowFrameSettleState()
            logSurfaceGeometryDiagnostics(event: "surface-create-hidden-deferred")
            return
        }

        // A genuinely warm pane (a surface already exists, this pane never
        // entered the cold-start wait, AND its width is already at/above the
        // floor) is laid out into the already-settled window, so its first
        // proposal is the real width — spawn immediately. Everything else (a
        // cold-start pane, or a late-mounting sibling still below the floor)
        // falls through to the settle path. `createSurfaceIfNeeded` cancels any
        // pending work.
        let paneEnteredColdStartWait = lifecycleState.coldStartCreationState.anchorAt != nil
        if ColdStartSurfaceCreationPolicy.canSpawnImmediately(
            isColdStartPhase: isColdStartSurfacePhase,
            paneEnteredColdStartWait: paneEnteredColdStartWait,
            width: contentSize.width
        ) {
            createSurfaceIfNeeded()
            return
        }

        scheduleSettledSurfaceCreation()
    }
    private func scheduleSettledSurfaceCreation() {

        // Cold start: SwiftUI/AppKit can step the window through intermediate
        // frames while scene placement, screen constraints, and split layout
        // settle. Spawning mid-ramp bakes a too-narrow PTY that one-shot
        // `.zshrc` tools (fastfetch) never reflow. Hold until the
        // window frame stops moving, THEN run the width settle. `windowIsVisible`
        // above already implies a non-nil window; the guard is defensive so a
        // surprise nil window re-checks rather than silently skipping the frame
        // settle and falling back to the pre-fix width-only path.
        guard let window else {
            scheduleColdStartRecheck(event: "surface-create-awaiting-window")
            return
        }
        // A split sourced from a live surface in this window needs only to
        // settle its new pane width. Restored panes still need both checks.
        let isInteractiveSplit = runtime.isInteractiveSplit(self, in: window)
        if !isInteractiveSplit {
            switch WindowFrameSettlePolicy.decision(
                state: &lifecycleState.windowFrameSettleState,
                windowFrame: window.frame,
                now: ContinuousClock.now
            ) {
            case .proceed:
                break
            case .wait:
                scheduleColdStartRecheck(event: "surface-create-window-frame-settling")
                return
            }
        }

        switch ColdStartSurfaceCreationPolicy.decision(
            state: &lifecycleState.coldStartCreationState,
            width: contentSize.width,
            now: ContinuousClock.now,
            allowsNarrowSettledWidth: isInteractiveSplit
        ) {
        case .create:
            createSurfaceIfNeeded()

        case .wait:
            // Re-check on a backstop timer: width changes re-drive scheduling via
            // the layout path, but a width that goes quiet still needs one poll to
            // confirm it held long enough to count as settled.
            scheduleColdStartRecheck(event: "surface-create-cold-start-deferred")
        }
    }

    /// Schedule one backstop re-check of surface creation. Shared by the
    /// window-frame settle and the cold-start width settle — both clear on
    /// timing the layout path doesn't always re-surface on its own.
    private func scheduleColdStartRecheck(event: String) {
        lifecycleState.pendingSurfaceCreationWorkItem?.cancel()
        // `asyncAfter(deadline:)` to `.main` guarantees main-thread execution,
        // but the closure is not statically MainActor-isolated — assert it so
        // the contract survives a future `nonisolated`/refactor, matching the
        // `deinit` and notification-block convention in this file pair.
        let workItem = DispatchWorkItem {
            MainActor.assumeIsolated { [weak self] in
                guard let self else { return }
                self.lifecycleState.pendingSurfaceCreationWorkItem = nil
                self.scheduleSurfaceCreationIfNeeded()
            }
        }
        lifecycleState.pendingSurfaceCreationWorkItem = workItem
        logSurfaceGeometryDiagnostics(event: event)
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.coldStartCreationPollInterval,
            execute: workItem
        )
    }

    func backingSize(for size: CGSize) -> NSSize {
        if window != nil {
            return convertToBacking(NSRect(origin: .zero, size: size)).size
        }

        let scale = NSScreen.main?.backingScaleFactor ?? 2
        return NSSize(width: size.width * scale, height: size.height * scale)
    }

    func applyTerminalBackstopBackgroundColor() {
        // The finalized config includes the selected Ghostty, bundled, or custom background.
        layer?.backgroundColor = runtime.terminalBackgroundColor.cgColor
        refreshBrowserInset()
    }

    func resetLayerAfterNativeSurfaceTeardown() {
        let replacementLayer = CALayer()
        replacementLayer.contentsScale =
            window?.screen?.backingScaleFactor
            ?? window?.backingScaleFactor
            ?? layer?.contentsScale
            ?? NSScreen.main?.backingScaleFactor
            ?? 2
        replacementLayer.needsDisplayOnBoundsChange = true
        replacementLayer.frame = bounds

        // Ghostty's macOS Metal renderer re-hosts by assigning `view.layer`
        // before `wantsLayer` (vendor/ghostty/src/renderer/Metal.zig); the iOS
        // path adds a sublayer instead. This reset relies on that macOS
        // invariant being preserved upstream.
        layer = replacementLayer
        wantsLayer = true
        applyTerminalBackstopBackgroundColor()
        setNeedsDisplay(bounds)
    }

    func logNativeSurfaceSizeDiagnostics(event: String) {
        guard Self.terminalDiagnosticsEnabled,
            let surface
        else {
            return
        }

        let size = ghostty_surface_size(surface)
        Self.terminalDiagnosticsLogger.info(
            """
            terminal-diagnostics event=\(event, privacy: .public) \
            pane=\(self.paneID.uuidString.prefix(8), privacy: .public) \
            native_px=\(size.width_px)x\(size.height_px, privacy: .public) \
            cell_px=\(size.cell_width_px)x\(size.cell_height_px, privacy: .public) \
            grid=\(size.columns)x\(size.rows, privacy: .public)
            """
        )
    }

    func logSurfaceGeometryDiagnostics(
        event: String,
        geometry: SurfaceBackingGeometry? = nil,
        visible: Bool? = nil
    ) {
        guard Self.terminalDiagnosticsEnabled else { return }

        let geometryFields: String
        if let geometry {
            geometryFields = """
                backing_px=\(geometry.width)x\(geometry.height) \
                backing_scale=\(GhosttySurfaceDiagnosticsFormat.coordinateDescription(geometry.scale))
                """
        } else {
            geometryFields = "backing_px=unset backing_scale=unset"
        }

        let visibleField = visible.map { String($0) } ?? "unset"
        Self.terminalDiagnosticsLogger.info(
            """
            terminal-diagnostics event=\(event, privacy: .public) \
            pane=\(self.paneID.uuidString.prefix(8), privacy: .public) \
            bounds_points=\(GhosttySurfaceDiagnosticsFormat.sizeDescription(self.bounds.size), privacy: .public) \
            frame_points=\(GhosttySurfaceDiagnosticsFormat.sizeDescription(self.frame.size), privacy: .public) \
            window_attached=\(self.window != nil, privacy: .public) \
            visible=\(visibleField, privacy: .public) \
            \(geometryFields, privacy: .public)
            """
        )
    }

    func refreshSurfaceDisplay() {
        guard let surface else {
            return
        }

        ghostty_surface_refresh(surface)
        needsDisplay = true
    }

    // A resized Ghostty surface may already have accepted the new PTY geometry
    // while AppKit keeps stale layer contents around the old bounds. Refresh
    // Ghostty and invalidate both view and layer bounds so prompt redraws do
    // not leave duplicated pixels after sidebar snaps or split changes.
    private func invalidateSurfaceAfterResize() {
        refreshSurfaceDisplay()
        setNeedsDisplay(bounds)
        layer?.setNeedsDisplay()
        layer?.setNeedsDisplay(bounds)
    }

}
