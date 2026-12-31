import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import GhosttyKit
import os

extension GhosttySurfaceNSView {
    /// Tell libghostty which display this surface is on so its internal
    /// CVDisplayLink paces to the correct refresh rate. Mirrors Ghostty.app's
    /// `windowDidChangeScreen` handler. Without it, libghostty falls back to the
    /// active-displays default, which can mispace vsync on a non-primary screen.
    func updateSurfaceDisplayID() {
        guard let surface,
            let screenNumber = window?.screen?.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
            ] as? NSNumber
        else {
            return
        }
        ghostty_surface_set_display_id(surface, screenNumber.uint32Value)
    }

    @MainActor
    func disposeNativeSurface(resetHostedLayer: Bool = false) {
        discardPendingSurfaceKeyEvents()
        clearNativeRemotePwd()
        terminalEventState.nativeRemotePwdOrigin = nil
        terminalEventState.nativeRemotePwdSnapshot = nil
        invalidateBridgePreflight()
        // Mounted exit-supervision/heal paths opt in so they don't show the
        // previous renderer contents while deciding whether to respawn.
        if resetHostedLayer, surface != nil, !lifecycleState.nativeSurfaceWasDisposed {
            resetLayerAfterNativeSurfaceTeardown()
        }

        // Stop the status watcher whenever the surface goes away. Idempotent and
        // runs ahead of the surface guard so a watcher armed before a
        // failed/absent surface is still torn down (it holds an evtFD; a missed
        // stop leaks it). The enactor keeps the channel/reason/recovery record so
        // exit supervision — which disposes as the front half of a respawn — can
        // still read them.
        commandBridgeEnactor.notifyNativeSurfaceDisposed()
        // The bypass latch describes an in-flight gesture on THIS
        // surface incarnation — a respawn mid-gesture must not staple a
        // synthetic Shift onto a release the new surface never saw a press
        // for. Not reset in update(session:pane:...): that runs on every
        // SwiftUI pass, including mid-drag, and would defeat the latch.
        inputState.leftClickLinkBypassActive = false
        accessibilitySelectionChangeWorkItem?.cancel()
        accessibilitySelectionChangeWorkItem = nil
        cancelAccessibilityOutputAnnouncement()
        terminalEventState.progressReportExpiryWorkItem?.cancel()
        terminalEventState.progressReportExpiryWorkItem = nil
        terminalEventState.progressReportThrottleWorkItem?.item.cancel()
        terminalEventState.progressReportThrottleWorkItem = nil
        terminalEventState.lastProgressReportStoreWrite = nil
        flushTerminalTitleThrottle()
        resetSearchStateForSurfaceTeardown()
        scrollbar = nil
        scrollContainer?.surfaceMetricsDidChange()
        widestObservedScrollbackColumns = 0
        runtime.noteSurfaceVisibility(paneID: paneID, isVisible: false)
        // A VoiceOver accessor firing mid-heal (surface == nil) would
        // otherwise cache an empty read that outlives the surface it was
        // taken from, into the next surface's life.
        terminalAccessibilityScreenContentsCache.invalidate()
        // Both of sampleAgentStateFromVisibleText()'s dedupe gates must
        // reset together: `terminalEventState.lastDetectedVisibleText` is checked FIRST and
        // returns early on a match, so resetting only
        // `terminalEventState.lastAccessibilityReportedVisibleText` leaves that outer gate
        // stale — a respawned surface whose first sample happens to match
        // the old surface's last text (e.g. both idle at an empty prompt)
        // would return before the accessibility comparison is ever reached,
        // silently suppressing both the accessibility refresh and agent-state
        // re-detection for that first post-respawn tick.
        terminalEventState.lastDetectedVisibleText = ""
        terminalEventState.lastDetectedAgentKind = nil
        terminalEventState.lastDetectedForegroundIncarnation = nil
        terminalEventState.lastObservedAgentText = nil
        terminalEventState.codexQuestion = nil
        terminalEventState.sshForegroundObservation = nil
        terminalEventState.lastAccessibilityReportedVisibleText = nil
        terminalEventState.lastAccessibilityScrollbar = nil

        nativeMouseLink.withLock { $0 = GhosttyNativeLinkState() }
        // Deinit passes false: dismissing the link peek forms a weak
        // reference, which traps on a deallocating object.
        if resetHostedLayer { updateMouseOverLink(nil) }
        guard let surface else {
            lifecycleState.mouseSurfaceIncarnationID = nil
            return
        }

        guard !lifecycleState.nativeSurfaceWasDisposed else {
            assertionFailure("native Ghostty surface disposed more than once")
            return
        }

        lifecycleState.nativeSurfaceWasDisposed = true
        self.surface = nil
        lifecycleState.mouseSurfaceIncarnationID = nil
        lifecycleState.lastAppliedSurfaceBackingState = nil
        runtime.freeSurface(surface)
        nativeMouseLink.withLock { $0 = GhosttyNativeLinkState() }
    }

    func clearRemoteMarkdownFetchProgress() {
        remoteMarkdownFetchProgressIndicator?.removeFromSuperview()
        remoteMarkdownFetchProgressIndicator = nil
    }

    func syncRemoteMarkdownFetchProgress(isBusy: Bool) {
        if isBusy {
            // A remount can leave the property pointing at a spinner that is
            // no longer in this view's hierarchy. Treat that as missing and
            // recreate so chrome is not orphaned off-screen.
            if let existing = remoteMarkdownFetchProgressIndicator, existing.superview === self {
                return
            }
            clearRemoteMarkdownFetchProgress()
            let progressIndicator = NSProgressIndicator()
            progressIndicator.style = .spinning
            progressIndicator.controlSize = .small
            progressIndicator.translatesAutoresizingMaskIntoConstraints = false
            progressIndicator.setAccessibilityLabel(
                TerminalAccessibilityAnnouncer.remoteMarkdownLoadingAnnouncement
            )
            addSubview(progressIndicator)
            NSLayoutConstraint.activate([
                progressIndicator.centerXAnchor.constraint(equalTo: centerXAnchor),
                progressIndicator.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
            progressIndicator.startAnimation(nil)
            remoteMarkdownFetchProgressIndicator = progressIndicator
        } else {
            clearRemoteMarkdownFetchProgress()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            // Detach can drop the spinner subview; remount must reshow while
            // the identity-keyed waiter is still in flight.
            RemoteMarkdownFetchProgressCoordinator.shared.registerSurface(
                self,
                sessionID: sessionID,
                paneID: paneID
            )
        }
        if window == nil {
            clearAccessibilityFocusRequest()
            if remoteMarkdownFetchProgressIndicator?.superview !== self {
                remoteMarkdownFetchProgressIndicator = nil
            }
            // Detaching (workspace switch, pane close) must not leave a peek
            // popover orphaned against a windowless view, nor let a deferred
            // click-open fire against a detached pane.
            dismissLinkPeek()
            inputState.armedLinkClick = nil
            inputState.armedMarkdownClick = nil
            inputState.appOwnedMarkdownClickActive = false
            inputState.pendingLinkOpenWorkItem?.cancel()
            inputState.pendingLinkOpenWorkItem = nil
        }

        // Fires on both attach (window != nil) and detach (window == nil).
        // updateWindowObservation handles both directions; everything else
        // here must be safe to call when window is nil.
        let surfaceExistedBeforeMount = surface != nil
        if Self.terminalDiagnosticsEnabled {
            Self.terminalDiagnosticsLogger.info(
                """
                terminal-diagnostics event=surface-window-move \
                pane=\(self.paneID.uuidString.prefix(8), privacy: .public) \
                attached=\(self.window != nil, privacy: .public) \
                surface_existed=\(surfaceExistedBeforeMount, privacy: .public) \
                window_visible=\(self.windowIsVisible, privacy: .public)
                """
            )
        }
        updateWindowObservation()
        updateSurfaceDisplayID()
        sizeDidChange(contentSize)

        // Returning to a workspace can reattach a stale frame. A newly
        // created surface has nothing to clear.
        if window != nil, surfaceExistedBeforeMount {
            refreshSurfaceDisplay()
        }

        // Keep the runtime's centralized sampler registry aligned with window
        // attachment. A destination window can already be visible, so attach must
        // register directly instead of waiting for an occlusion edge.
        if window == nil {
            runtime.noteSurfaceVisibility(paneID: paneID, isVisible: false)
            scheduleOrphanRescueCheckAfterDetach()
        } else if surface != nil, windowIsVisible {
            runtime.noteSurfaceVisibility(paneID: paneID, isVisible: true)
            replenishPendingSSHForegroundProbeBudget()
        }
    }

    /// A split collapse can detach this view AFTER the surviving single-pane
    /// container already adopted it: SwiftUI may give the outgoing split
    /// subtree one more update pass with the stale layout, which steals the
    /// view into a container that is then dismantled. The surviving container
    /// still claims the view but gets no further `updateNSView` in an idle
    /// app. Without another `mount()` the pane stays blank. Give workspace
    /// switches, pane drags and closes one run loop to settle, then nudge
    /// SwiftUI if the pane still belongs on screen. A false positive costs
    /// one no-op render.
    private func scheduleOrphanRescueCheckAfterDetach() {
        // Unlike scheduleColdStartRecheck's DispatchWorkItem, a closure passed
        // directly to DispatchQueue.main.async IS statically MainActor-isolated
        // (SDK annotation) — no assumeIsolated wrapper needed here.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.isOrphanedLiveSurfaceView() else { return }
            if Self.terminalDiagnosticsEnabled {
                Self.terminalDiagnosticsLogger.info(
                    """
                    terminal-diagnostics event=surface-orphan-rescue \
                    pane=\(self.paneID.uuidString.prefix(8), privacy: .public)
                    """
                )
                // A rescue that doesn't land would otherwise fail silently and
                // leave the pane blank with a log line claiming it was
                // handled — check back after the nudged render pass and record
                // the miss. Diagnostics-only: production schedules nothing.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    guard let self, self.isOrphanedLiveSurfaceView() else { return }
                    Self.terminalDiagnosticsLogger.info(
                        """
                        terminal-diagnostics event=surface-orphan-rescue-failed \
                        pane=\(self.paneID.uuidString.prefix(8), privacy: .public)
                        """
                    )
                }
            }
            self.runtime.noteOrphanedSurfaceView(paneID: self.paneID)
        }
    }

    /// True when this view should be on screen but isn't: still detached,
    /// still the runtime's cached view for its pane, and the pane is still
    /// part of the SELECTED session's layout. Workspace switches fail the
    /// selection check; genuine closes fail the cache-identity check
    /// (`discardSurface` evicts before detaching).
    private func isOrphanedLiveSurfaceView() -> Bool {
        window == nil
            && runtime.cachedSurfaceView(for: paneID) === self
            && sessionStore.selectedSessionID == sessionID
            && sessionStore.session(id: sessionID)?.layout.visiblePaneIDs.contains(paneID) == true
    }

    // Take focus when nothing meaningful holds it: nil responder, the window
    // itself (sentinel for "no view claimed focus"), or a peer terminal
    // surface (so pane-switch / split / new-pane flows can still hand off
    // keyboard focus). Anything else — sidebar text fields, sheets, the
    // workspace filter — is preserved.
    //
    // The peer-surface arm is safe ONLY because `becomeFirstResponder` calls
    // `sessionStore.setActivePane` whenever a surface view takes focus (with
    // or without a live native surface — see GhosttySurfaceInputBridge), so a
    // peer holding focus while WE are the active pane is always a stale
    // handoff, never a pane the user deliberately focused. Any new code path
    // that makes a surface first responder MUST keep that coupling, or the
    // ungated per-mount reclaim will repeatedly steal focus mid-typing.
    func requestFocusIfWindowHasNoTarget() {
        guard acceptsFirstResponder, let window else {
            return
        }

        let responder = window.firstResponder
        let isVacant =
            responder == nil
            || responder === window
            || responder is GhosttySurfaceNSView
        let claimed = isVacant && window.makeFirstResponder(self)
        if Self.terminalDiagnosticsEnabled {
            Self.terminalDiagnosticsLogger.info(
                """
                terminal-diagnostics event=surface-focus-reclaim \
                pane=\(self.paneID.uuidString.prefix(8), privacy: .public) \
                claimed=\(claimed, privacy: .public) \
                responder=\(responder.map { String(describing: type(of: $0)) } ?? "nil", privacy: .public)
                """
            )
        }
    }
}
