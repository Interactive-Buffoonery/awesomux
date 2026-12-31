import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import GhosttyKit

extension GhosttySurfaceNSView {
    override func mouseDown(with event: NSEvent) {
        clearPendingLinkClicks()
        // No extra `makeFirstResponder` here — `localEventLeftMouseDown`
        // transfers focus via a global event monitor before the responder chain.
        // Its `nil` return does not reliably prevent this override from running.
        // Consume the monitor's focus-only latch here so a focus-transfer click
        // cannot reach the newly focused pane's mouse-mode TUI.
        let wasFocusOnlyClick = inputState.mouseButtonPolicy.isFocusOnlyLeftClickArmed
        let currentSurface = surface
        let shouldCheckMouseCapture =
            !wasFocusOnlyClick
            && inputState.hasPendingFocusTransferClick
            && event.clickCount > 1
        let mouseCaptured =
            if shouldCheckMouseCapture, let currentSurface {
                ghostty_surface_mouse_captured(currentSurface)
            } else {
                false
            }
        let leftMouseDownDecision = GhosttyMouseFocusClickPolicy.decideLeftMouseDown(
            isFocusOnlyClick: wasFocusOnlyClick,
            hasPendingFocusTransferClick: inputState.hasPendingFocusTransferClick,
            clickCount: event.clickCount,
            hasSurface: currentSurface != nil,
            mouseCaptured: mouseCaptured
        )
        inputState.hasPendingFocusTransferClick = leftMouseDownDecision.hasPendingFocusTransferClick

        logMouseDiagnostic(
            event: "mouse-down",
            extra: "focusOnly=\(wasFocusOnlyClick) pendingFocusClick=\(self.inputState.hasPendingFocusTransferClick)"
        )

        guard
            inputState.mouseButtonPolicy.mouseDown(
                button: .left,
                surfaceIdentity: currentMouseSurfaceIdentity
            ) == .send
        else {
            return
        }

        switch leftMouseDownDecision.decision {
        case .suppressFocusTransfer:
            return
        case let .sendPress(replaySuppressedFocusClick):
            if replaySuppressedFocusClick,
                sendMouseButton(.press, button: GHOSTTY_MOUSE_LEFT, event: event)
            {
                sendMouseButton(.release, button: GHOSTTY_MOUSE_LEFT, event: event)
            }
        }

        armLinkClick(for: event)
        sendMouseButton(.press, button: GHOSTTY_MOUSE_LEFT, event: event)
        markNeedsAttentionPromptAnsweredFromCapturedMouse()
    }

    private func clearPendingLinkClicks() {
        // A click on the hovered link opens through the existing open-URL gate;
        // dismiss the peek preview first (transient would also close, but this
        // clears state deterministically and keeps click-through intact).
        dismissLinkPeek()
        inputState.armedLinkClick = nil
        inputState.armedMarkdownClick = nil
        inputState.appOwnedMarkdownClickActive = false
        // Any new press cancels a prior click's deferred open — this is what
        // turns the second press of a double-click into a cancellation.
        inputState.pendingLinkOpenWorkItem?.cancel()
        inputState.pendingLinkOpenWorkItem = nil
    }

    private func armLinkClick(for event: NSEvent) {
        // The policy suppresses the paired release unless this press has a
        // current surface identity. That covers cold-start/respawn windows and
        // lets the later mouseUp verify it is still talking to the same native
        // surface incarnation.
        let linkPane = sessionStore.session(id: sessionID)?.layout.pane(id: paneID)
        let hasRemoteFileContext =
            linkPane.map { RemoteMarkdownReadRouting.isRemoteFileContext($0) } == true
            && event.modifierFlags.isDisjoint(with: [.control, .option, .shift])
        if let markdown = markdownClick(at: event) {
            inputState.appOwnedMarkdownClickActive = true
            if event.clickCount == 1 { inputState.armedMarkdownClick = markdown }
        } else if event.clickCount == 1, !event.modifierFlags.contains(.command) {
            let value: String?
            if hasRemoteFileContext {
                if GhosttyMarkdownClickProbe.isCurrent(
                    press: mousePosition(for: event), reported: inputState.reportedMousePosition,
                    surface: currentMouseSurfaceIdentity, reportedSurface: inputState.reportedMouseSurfaceIdentity)
                {
                    value = nativeMouseLink.withLock { $0.isUpdatingPosition ? nil : $0.value }
                } else {
                    value = nil
                }
            } else {
                value = inputState.mouseOverLink
            }
            inputState.armedLinkClick = value.map { ($0, linkPane?.isLocalBrowserSource == true) }
        }
    }

    override func mouseUp(with event: NSEvent) {
        let decision = inputState.mouseButtonPolicy.mouseUp(
            button: .left,
            surfaceIdentity: currentMouseSurfaceIdentity
        )
        logMouseDiagnostic(event: "mouse-up", extra: "decision=\(decision)")

        defer { inputState.appOwnedMarkdownClickActive = false }
        guard decision == .send else {
            inputState.armedMarkdownClick = nil
            inputState.armedLinkClick = nil
            return
        }

        sendMouseButton(.release, button: GHOSTTY_MOUSE_LEFT, event: event)
        markNeedsAttentionPromptAnsweredFromCapturedMouse()

        if let markdown = inputState.armedMarkdownClick {
            inputState.armedMarkdownClick = nil
            deferMarkdownClick(markdown)
            return
        }

        // Complete plain-click link activation (armed at press,
        // cancelled by drag). Routed through the same funnel as
        // libghostty-driven opens, so document routing and the
        // resolve/classify/block-confirm gates are identical — a plain click
        // on a blocked link must raise the confirm, never fail silently.
        // Deferred by the double-click interval: the next press cancels, so
        // word/line selection inside a hyperlink never opens it.
        if let click = inputState.armedLinkClick {
            inputState.armedLinkClick = nil
            guard !event.modifierFlags.contains(.command) else {
                // ⌘ acquired mid-gesture: libghostty's release path owns it.
                return
            }
            let clickedSurface = currentMouseSurfaceIdentity
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.inputState.pendingLinkOpenWorkItem = nil
                Task { @MainActor in
                    guard self.window != nil, self.currentMouseSurfaceIdentity == clickedSurface else { return }
                    await GhosttyRuntime.openURLAction(
                        OpenURLAction(click.value), from: self, localDestination: click.isLocal ? nil : .defaultBrowser)
                }
            }
            inputState.pendingLinkOpenWorkItem = work
            DispatchQueue.main.asyncAfter(
                deadline: .now() + NSEvent.doubleClickInterval,
                execute: work
            )
        }
    }

    // Runs on a global local event monitor, BEFORE the responder chain sees
    // `leftMouseDown` — mirrors Ghostty's `SurfaceView_AppKit`
    // `localEventLeftMouseDown`. Predicts "this click transfers pane focus,
    // it should not act on the app inside" via the policy's focus-only latch,
    // consumed by `mouseDown` above — see the comment there for why this
    // monitor's OWN `nil` return can no longer be trusted to prevent dispatch
    // on its own.
    // The shared monitor has already resolved this surface by window hit-test,
    // so overlay clicks never reach this method.
    func localEventLeftMouseDown(_ event: NSEvent) -> NSEvent? {
        guard let window,
            event.window != nil,
            window == event.window
        else {
            return event
        }

        inputState.mouseButtonPolicy.clearFocusOnlyLeftClick()

        guard window.firstResponder !== self else {
            logMouseDiagnostic(event: "mouse-focus-monitor", extra: "branch=already-focused")
            return event
        }

        if NSApp.isActive, window.isKeyWindow {
            // Window/app already focused: this click is ONLY switching pane
            // focus within the split — it must not act on whatever mouse-mode
            // TUI is running in the target pane. `mouseDown` is the one that
            // actually enforces that now (see its comment); this monitor only
            // records the prediction and still returns `event` (not `nil`),
            // since consuming here doesn't reliably stop dispatch anyway.
            window.makeFirstResponder(self)
            inputState.mouseButtonPolicy.armFocusOnlyLeftClick()
            logMouseDiagnostic(event: "mouse-focus-monitor", extra: "branch=consumed-focus-transfer")
            return event
        }

        // Window/app not yet active: let the click proceed normally so
        // AppKit can activate the app/window AND deliver the click — matches
        // native macOS click-to-focus-and-act conventions (not
        // `acceptsFirstMouse`, which would swallow the click's meaning).
        window.makeFirstResponder(self)
        logMouseDiagnostic(event: "mouse-focus-monitor", extra: "branch=inactive-app-passthrough")
        return event
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)

        let currentSurface = surface
        let route = GhosttySurfaceContextMenuPolicy.rightClickRoute(
            hasSurface: currentSurface != nil,
            mouseCaptured: currentSurface.map { ghostty_surface_mouse_captured($0) } ?? false
        )

        if route == .presentMenu {
            // Nothing reaches libghostty on this path, so pre-arm the release
            // suppression before AppKit's menu tracking loop starts: it may or
            // may not deliver `rightMouseUp` afterwards, and the terminal must
            // not see a release for a press it never got.
            _ = inputState.mouseButtonPolicy.mouseDown(button: .right, surfaceIdentity: nil)
            // This decision is authoritative across the `super` handoff:
            // `menu(for:)` must not re-read capture state, which can flip on
            // another thread between here and there. Cleared by `defer`, so the
            // flag cannot outlive the gesture that set it.
            inputState.rightClickMenuRouteArmed = true
            defer { inputState.rightClickMenuRouteArmed = false }
            // AppKit consults `menu(for:)` from here and pops the menu.
            super.rightMouseDown(with: event)
            return
        }

        // Same cold-start/respawn race as the left button: don't allow a
        // release through if the press itself never reached a live surface.
        guard
            inputState.mouseButtonPolicy.mouseDown(
                button: .right,
                surfaceIdentity: currentMouseSurfaceIdentity
            ) == .send
        else {
            return
        }
        sendMouseButton(.press, button: GHOSTTY_MOUSE_RIGHT, event: event)
        markNeedsAttentionPromptAnsweredFromCapturedMouse()
    }

    override func rightMouseUp(with event: NSEvent) {
        guard
            inputState.mouseButtonPolicy.mouseUp(
                button: .right,
                surfaceIdentity: currentMouseSurfaceIdentity
            ) == .send
        else {
            return
        }

        sendMouseButton(.release, button: GHOSTTY_MOUSE_RIGHT, event: event)
        markNeedsAttentionPromptAnsweredFromCapturedMouse()
    }

    override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        // Same cold-start/respawn race as the left button.
        // One shared flag covers all non-left/right button numbers, matching
        // this file's existing choice not to track them individually elsewhere.
        guard
            inputState.mouseButtonPolicy.mouseDown(
                button: .other,
                surfaceIdentity: currentMouseSurfaceIdentity
            ) == .send
        else {
            return
        }
        sendMouseButton(
            .press,
            button: GhosttyInputMapper.mouseButton(event.buttonNumber),
            event: event
        )
        markNeedsAttentionPromptAnsweredFromCapturedMouse()
    }

    override func otherMouseUp(with event: NSEvent) {
        guard
            inputState.mouseButtonPolicy.mouseUp(
                button: .other,
                surfaceIdentity: currentMouseSurfaceIdentity
            ) == .send
        else {
            return
        }

        sendMouseButton(
            .release,
            button: GhosttyInputMapper.mouseButton(event.buttonNumber),
            event: event
        )
        markNeedsAttentionPromptAnsweredFromCapturedMouse()
    }

    private func markNeedsAttentionPromptAnsweredFromCapturedMouse() {
        guard let surface, ghostty_surface_mouse_captured(surface) else {
            return
        }
        markNeedsAttentionPromptAnswered()
    }
}
