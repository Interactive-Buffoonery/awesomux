import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import GhosttyKit

extension GhosttySurfaceNSView {
    // A held button always produces `mouseDragged`/`rightMouseDragged`/
    // `otherMouseDragged`, never `mouseMoved`/`mouseEntered`/`mouseExited` — but
    // AppKit can still deliver a stray boundary/hover event mid-gesture
    // (trackpad-driven ambiguity, an event racing a click's dispatch) with a
    // button still physically held. Reporting position to libghostty in that
    // state risks it treating the event as drag-adjacent for whatever
    // left-over press/selection state it's tracking, so every non-drag
    // position/boundary sender (the three handlers below plus the ⌘-probe
    // in `flagsChanged`) shares this same "only when nothing is
    // actually held" gate — independent of whether `mouseDown` actually ran
    // for the current gesture (see its own comment: it always does now).
    var hasNoMouseButtonHeld: Bool {
        NSEvent.pressedMouseButtons == 0
    }

    override func mouseMoved(with event: NSEvent) {
        logMouseDiagnostic(event: "mouse-moved", extra: "gated=\(!self.hasNoMouseButtonHeld)")

        guard hasNoMouseButtonHeld else {
            return
        }

        sendMousePosition(event)
    }

    // Mirrors Ghostty's `mouseEntered`/`mouseExited`: reset libghostty's
    // pointer position at tracking-area boundaries. Without `mouseExited`
    // sending (-1, -1), libghostty keeps believing the pointer is at its
    // last in-bounds cell after the cursor leaves the surface — mouse-mode
    // reports and selection logic that gate on "is the pointer in the
    // viewport" never see it leave.
    override func mouseEntered(with event: NSEvent) {
        logMouseDiagnostic(event: "mouse-entered", extra: "gated=\(!self.hasNoMouseButtonHeld)")

        // Re-entering over a NON-link cell emits no new `MOUSE_OVER_LINK`
        // (nil → nil dedups), so a peek left open while the pointer crossed its
        // own popover would otherwise never dismiss. No-ops when nothing is
        // shown; a link cell re-arms normally via the hover callback.
        if inputState.mouseOverLink == nil {
            scheduleLinkPeekDismiss()
        }

        guard hasNoMouseButtonHeld else {
            return
        }

        sendMousePosition(event)
    }

    override func mouseExited(with event: NSEvent) {
        logMouseDiagnostic(event: "mouse-exited", extra: "gated=\(!self.hasNoMouseButtonHeld)")

        // Pointer left the surface — schedule the graced dismiss rather than an
        // immediate one: a `.maxY` popover flipped below a top-edge anchor covers
        // the cursor and fires a transient `mouseExited`, and an instant dismiss
        // here would close the peek the moment it opened. A
        // genuine departure still dismisses after the short grace.
        scheduleLinkPeekDismiss()

        guard let surface else {
            return
        }

        // A drag in progress keeps delivering `mouseDragged` even after the
        // cursor leaves our bounds, so don't stomp its position with (-1,-1).
        guard hasNoMouseButtonHeld else {
            return
        }

        inputState.reportedMousePosition = nil
        inputState.reportedMouseSurfaceIdentity = nil
        ghostty_surface_mouse_pos(
            surface,
            -1,
            -1,
            GhosttyInputMapper.modifiers(event.modifierFlags)
        )
    }

    // Install the tracking area that makes `mouseMoved` actually fire on hover —
    // mirrors Ghostty.app's `SurfaceView_AppKit.updateTrackingAreas`. Without it
    // libghostty's pointer position only updated on click/drag, so hover-over-link
    // detection never fired (no pointing-hand cursor, no link highlight) and wheel
    // events in mouse-mode TUIs reported at a stale cell. `.activeAlways` so mouse
    // reports still flow when unfocused; `.inVisibleRect` scopes to the visible
    // portion inside the scroll wrapper.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(
            NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .mouseMoved, .inVisibleRect, .activeAlways],
                owner: self,
                userInfo: nil
            ))
    }

    override func resetCursorRects() {
        super.resetCursorRects()

        // Link-hover pointing-hand is an awesoMux-only affordance (Ghostty's
        // own app only shows a URL banner on hover, see `SurfaceView.swift`
        // around line 139 — it doesn't touch the cursor there), so it takes
        // priority over whatever shape the terminal program last requested.
        if inputState.mouseOverLink != nil {
            addCursorRect(bounds, cursor: .pointingHand)
        } else if let terminalCursorShape = inputState.terminalCursorShape {
            addCursorRect(bounds, cursor: terminalCursorShape)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        // The hover handlers' button guard does not cover mouseDragged. Log the
        // physical button state to diagnose AppKit dispatching drags with none held.
        logMouseDiagnostic(event: "mouse-dragged")
        // A drag is a selection gesture, not a click — never open the link the
        // press started on.
        inputState.armedLinkClick = nil
        inputState.armedMarkdownClick = nil
        sendMousePosition(event)
    }

    override func rightMouseDragged(with event: NSEvent) {
        sendMousePosition(event)
    }

    override func otherMouseDragged(with event: NSEvent) {
        sendMousePosition(event)
    }

    override func scrollWheel(with event: NSEvent) {
        // Scrolling moves the content under a peek anchored at a fixed cursor
        // point; dismiss rather than let it float over unrelated text.
        dismissLinkPeek()

        guard let surface else {
            return
        }

        // Match Ghostty's `SurfaceView_AppKit.scrollWheel`: send only the wheel
        // report, without a pre-scroll `ghostty_surface_mouse_pos`. The tracking
        // area keeps the pointer current; an extra position push injects a stray
        // mouse-motion report into the TUI's wheel stream.
        //
        // 2x multiplier on PRECISE deltas (matches Ghostty): one physical scroll
        // maps to fewer, larger wheel reports instead of a flood of tiny ones.
        var deltaX = event.scrollingDeltaX
        var deltaY = event.scrollingDeltaY
        if event.hasPreciseScrollingDeltas {
            deltaX *= 2
            deltaY *= 2
        }

        ghostty_surface_mouse_scroll(
            surface,
            deltaX,
            deltaY,
            GhosttyInputMapper.scrollMods(event)
        )
    }

    /// Returns whether the button state actually reached libghostty. Mouse
    /// handlers ask `GhosttySurfaceMouseButtonPolicy` before calling this so a
    /// press that missed the current surface — or reached an older surface
    /// incarnation — cannot let its paired release through later.
    @discardableResult
    func sendMouseButton(
        _ state: MouseButtonState,
        button: ghostty_input_mouse_button_e,
        event: NSEvent
    ) -> Bool {
        guard let surface else {
            return false
        }

        // Only the left button ever opens a link, so only the left
        // button ever gets the bypass. Compute the decision once at press —
        // never at release, see `inputState.leftClickLinkBypassActive`'s doc comment —
        // and reuse it unchanged for the paired release. No hover gate here:
        // libghostty's own (continuously refreshed) over_link state decides
        // whether the click opens a link; our job is only to make the mods
        // match what physical ⌘⇧ would send.
        var mods = GhosttyInputMapper.modifiers(event.modifierFlags)
        if button == GHOSTTY_MOUSE_LEFT {
            if state == .press {
                inputState.leftClickLinkBypassActive =
                    ghostty_surface_mouse_captured(surface)
                    && event.modifierFlags.contains(.command)
            }
            if inputState.leftClickLinkBypassActive {
                mods = ghostty_input_mods_e(mods.rawValue | GHOSTTY_MODS_SHIFT.rawValue)
            }
        }

        // Native mouseButtonCallback updates its cached modifiers before link
        // activation, so removing Super leaves the raw-path opener in control.
        if button == GHOSTTY_MOUSE_LEFT, inputState.appOwnedMarkdownClickActive {
            mods = ghostty_input_mods_e(mods.rawValue & ~GHOSTTY_MODS_SUPER.rawValue)
        }

        // Ghostty's `SurfaceView_AppKit.mouseDown`/`mouseUp` never send a
        // position report before the button event — the tracking area keeps
        // libghostty's pointer current. A pre-button position report is a
        // second, redundant input the inner mouse-mode app has to consume.
        ghostty_surface_mouse_button(
            surface,
            state.ghosttyState,
            button,
            mods
        )
        return true
    }

    func sendMousePosition(_ event: NSEvent) {
        guard let surface else {
            return
        }

        // Continuous injection while captured + ⌘ held keeps
        // libghostty's over_link hover state fresh through cursor drift —
        // see `GhosttyInputMapper.mouseModifiers` for why one-shot isn't
        // enough and why the motion-report trade-off is accepted.
        //
        // Button-free hover needs the capture state to arm link peeks safely.
        // Skip the read on plain drags. A held button disables `armLinkHover`,
        // and taking libghostty's renderer mutex on every motion stalled text
        // selection during redraw. ⌘-drags still need the read for the bypass.
        // The IO thread can flip mouse mode between read and push, leaving
        // one motion event with a stale decision.
        let pos = mousePosition(for: event)
        let buttonFree = hasNoMouseButtonHeld
        let needsCaptureState = buttonFree || event.modifierFlags.contains(.command)
        let captured = needsCaptureState && ghostty_surface_mouse_captured(surface)
        nativeMouseLink.withLock { $0.beginPositionUpdate() }
        ghostty_surface_mouse_pos(
            surface,
            pos.x,
            pos.y,
            GhosttyInputMapper.mouseModifiers(
                event.modifierFlags,
                mouseCaptured: event.modifierFlags.contains(.command) && captured,
                // Button-free gate keeps drag motion byte-identical to today —
                // selection/drag mods must never grow a fake Super bit.
                armLinkHover: buttonFree && !captured
            )
        )
        nativeMouseLink.withLock { $0.endPositionUpdate() }
        inputState.reportedMousePosition = pos
        inputState.reportedMouseSurfaceIdentity = currentMouseSurfaceIdentity
    }

    // NO clamp. libghostty treats negative coordinates as the "cursor
    // left the viewport" sentinel (same contract upstream relies on:
    // `SurfaceView_AppKit.swift` mouseMoved/mouseEntered pass raw
    // `frame.height - pos.y`, and its drags delegate straight to mouseMoved —
    // no `max(0, …)` anywhere). A drag that exits the top/left edge must be
    // able to report negatives so mouse-mode/selection logic sees the pointer
    // leave; clamping to 0 pins it to an edge cell instead. Call sites that
    // genuinely require an in-bounds point use `currentMousePositionInView()`,
    // which guards with `bounds.contains` and returns nil off-view.
    nonisolated static func viewMousePosition(viewLocalPoint: CGPoint, boundsHeight: CGFloat) -> CGPoint {
        CGPoint(x: viewLocalPoint.x, y: boundsHeight - viewLocalPoint.y)
    }

    func mousePosition(for event: NSEvent) -> CGPoint {
        Self.viewMousePosition(
            viewLocalPoint: convert(event.locationInWindow, from: nil),
            boundsHeight: bounds.height
        )
    }

    /// `flagsChanged` events aren't mouse events — `locationInWindow`
    /// on them isn't a documented-reliable source of the current pointer
    /// position the way it is for real mouse events. `NSEvent.mouseLocation`
    /// (screen coordinates, always current regardless of event type) is the
    /// correct primitive for "where is the mouse right now," independent of
    /// what triggered this call.
    ///
    /// Returns nil when the pointer isn't over this view: libghostty treats
    /// only NEGATIVE coordinates as "outside the viewport," so a clamped
    /// out-of-bounds point would fabricate an in-viewport report and undo
    /// the (-1,-1) pointer-left sentinel `mouseExited` sent.
    func currentMousePositionInView() -> CGPoint? {
        guard let window else {
            return nil
        }
        let windowPoint = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        let localPoint = convert(windowPoint, from: nil)
        guard bounds.contains(localPoint) else {
            return nil
        }
        return Self.viewMousePosition(viewLocalPoint: localPoint, boundsHeight: bounds.height)
    }

    /// Mouse-move selection diagnostic, gated by `AWESOMUX_TERMINAL_DIAGNOSTICS`
    /// (`script/build_and_run.sh --terminal-diagnostics`). `NSEvent.pressedMouseButtons`
    /// shows whether AppKit is dispatching `mouseDragged` with no button held.
    func logMouseDiagnostic(event: String, extra: @autoclosure @escaping () -> String = "") {
        guard Self.terminalDiagnosticsEnabled else {
            return
        }

        Self.terminalDiagnosticsLogger.info(
            """
            terminal-diagnostics event=\(event, privacy: .public) \
            pane=\(self.paneID.uuidString.prefix(8), privacy: .public) \
            pressed=\(NSEvent.pressedMouseButtons, privacy: .public) \
            \(extra(), privacy: .public)
            """
        )
    }
}

enum MouseButtonState {
    case press
    case release

    var ghosttyState: ghostty_input_mouse_state_e {
        switch self {
        case .press:
            GHOSTTY_MOUSE_PRESS
        case .release:
            GHOSTTY_MOUSE_RELEASE
        }
    }
}
