import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import GhosttyKit

extension GhosttySurfaceNSView {
    var windowIsVisible: Bool {
        window?.occlusionState.contains(.visible) ?? false
    }

    var terminalIsFocused: Bool {
        window?.isKeyWindow == true && window?.firstResponder === self
    }

    var sessionIsSelectedInKeyWindow: Bool {
        window?.isKeyWindow == true && sessionStore.selectedSessionID == sessionID
    }

    func updateWindowObservation() {
        if lifecycleState.observedWindow !== window {
            clearPendingSurfaceKeyEvents()
        }

        removeWindowObservers()
        lifecycleState.observedWindow = window
        guard let window else {
            lifecycleState.lastKnownOcclusionVisible = false
            return
        }

        lifecycleState.lastKnownOcclusionVisible = windowIsVisible

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidChangeOcclusionState),
            name: NSWindow.didChangeOcclusionStateNotification,
            object: window
        )
        // didBecomeKey + activeSpaceDidChange are belt-and-suspenders for
        // tiling window managers (AeroSpace, yabai) that don't always toggle
        // NSWindow.OcclusionState the way Mission Control / Spaces do.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidBecomeKey),
            name: NSWindow.didBecomeKeyNotification,
            object: window
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidResignKey),
            name: NSWindow.didResignKeyNotification,
            object: window
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(activeSpaceDidChange),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )
        // Repace libghostty's internal CVDisplayLink when the window moves to a
        // screen with a different refresh rate (mirrors Ghostty.app's
        // windowDidChangeScreen). Also fires on initial placement.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidChangeScreen),
            name: NSWindow.didChangeScreenNotification,
            object: window
        )
    }

    private func removeWindowObservers() {
        // Scope removal to the previously-observed window so we don't sweep
        // away unrelated occlusion observers if any are added later.
        if let observedWindow = lifecycleState.observedWindow {
            NotificationCenter.default.removeObserver(
                self,
                name: NSWindow.didChangeOcclusionStateNotification,
                object: observedWindow
            )
            NotificationCenter.default.removeObserver(
                self,
                name: NSWindow.didBecomeKeyNotification,
                object: observedWindow
            )
            NotificationCenter.default.removeObserver(
                self,
                name: NSWindow.didResignKeyNotification,
                object: observedWindow
            )
            NotificationCenter.default.removeObserver(
                self,
                name: NSWindow.didChangeScreenNotification,
                object: observedWindow
            )
        }
        NSWorkspace.shared.notificationCenter.removeObserver(
            self,
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )

    }
    @objc func windowDidChangeScreen(_ notification: Notification) {
        updateSurfaceDisplayID()
    }

    @objc func windowDidChangeOcclusionState(_ notification: Notification) {
        // Capture once: the refresh decision and the libghostty notification
        // must agree on the same occlusion snapshot.
        let isVisible = windowIsVisible

        guard let surface else {
            let wasVisible = lifecycleState.lastKnownOcclusionVisible
            lifecycleState.lastKnownOcclusionVisible = isVisible
            if isVisible, !wasVisible {
                scheduleSurfaceCreationIfNeeded()
            }
            return
        }

        if let state = lifecycleState.lastAppliedSurfaceBackingState {
            if state.isVisible != isVisible {
                lifecycleState.lastAppliedSurfaceBackingState = SurfaceBackingState(
                    geometry: state.geometry,
                    isVisible: isVisible
                )
                pushSurfaceOcclusion(surface, isVisible: isVisible, source: "occlusion-change")
            }
        } else {
            // Geometry hasn't been applied yet (surface freshly created and
            // not laid out, or rebuilt after a free). Push occlusion now and
            // let the next geometry update fill in size/scale — applying
            // either half is fine; libghostty just needs at least one
            // visibility hint before it pauses the render loop.
            pushSurfaceOcclusion(surface, isVisible: isVisible, source: "occlusion-change-pre-geometry")
        }

        // Edge-gate: occlusion fires liberally during Mission Control,
        // Spaces, and Stage Manager transitions. Only act on the visibility
        // edges. With N panes mounted, each notification fires every surface's
        // handler — without this gate that's an "occlusion storm" of redundant
        // refreshes per visibility flap.
        let wasVisible = lifecycleState.lastKnownOcclusionVisible
        lifecycleState.lastKnownOcclusionVisible = isVisible
        if isVisible, !wasVisible {
            refreshSurfaceDisplay()
            // Re-pace the display link in case the window returned on a
            // different screen, and register with the centralized sampler.
            updateSurfaceDisplayID()
            runtime.noteSurfaceVisibility(paneID: paneID, isVisible: true)
            replenishPendingSSHForegroundProbeBudget()
        } else if !isVisible, wasVisible {
            runtime.noteSurfaceVisibility(paneID: paneID, isVisible: false)
        }
    }

    @objc func windowDidResignKey(_ notification: Notification) {
        cancelAccessibilityOutputAnnouncement()
        resetPendingSurfaceKeyEvents()
    }

    @objc func windowDidBecomeKey(_ notification: Notification) {
        // Tiling-WM safety net: AeroSpace/yabai may bring the window forward
        // via paths that don't toggle NSWindowOcclusionState. didBecomeKey
        // is a more reliable "user is looking at this window again" signal.
        guard windowIsVisible else { return }
        guard surface != nil else {
            scheduleSurfaceCreationIfNeeded()
            return
        }
        refreshSurfaceDisplay()
        // Tiling WMs may not toggle occlusion, so re-pace the display link and
        // (idempotently) resume the sampler here too. Backstops the nil-screen
        // case where `windowDidChangeScreen` no-op'd mid-drag.
        updateSurfaceDisplayID()
        runtime.noteSurfaceVisibility(paneID: paneID, isVisible: true)
        replenishPendingSSHForegroundProbeBudget()
        // Re-keying a window keeps its first responder, so focus is not re-sent.
        if window?.firstResponder === self { nudgeAmxAttachAttention() }
    }

    @objc func activeSpaceDidChange(_ notification: Notification) {
        // Same belt-and-suspenders as didBecomeKey but covers the case where
        // the user returns to the awesoMux workspace without bringing the
        // window forward (e.g. it was already key on the destination Space).
        guard windowIsVisible else { return }
        guard surface != nil else {
            scheduleSurfaceCreationIfNeeded()
            return
        }
        refreshSurfaceDisplay()
        updateSurfaceDisplayID()
        runtime.noteSurfaceVisibility(paneID: paneID, isVisible: true)
        replenishPendingSSHForegroundProbeBudget()
    }

}
