import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import GhosttyKit

extension GhosttySurfaceNSView: NSUserInterfaceValidations {
    override func becomeFirstResponder() -> Bool {
        guard acceptsFirstResponder else { return false }
        let didBecome = super.becomeFirstResponder()

        if didBecome {
            runtime.setSecureInputFocused(true, for: paneID)
            if let surface {
                ghostty_surface_set_focus(surface, true)
            }
            nudgeAmxAttachAttention()
            // Route focus activation through `setActivePane`, which re-arms the
            // selection dwell for the now-active pane. Acknowledging directly
            // here bypassed the dwell's 500ms read guard and unread-growth check,
            // instantly clearing a notification the user hadn't read yet (S3).
            //
            // Must run even while the native surface is still spawning
            // (cold start, respawn window): click-to-focus makes this view
            // first responder unconditionally, and leaving `activePaneID`
            // stale would let the stale-active pane's per-mount vacant-focus
            // reclaim — which treats a peer surface as vacant — steal focus
            // back on every render pass (keystroke misdirection).
            sessionStore.setActivePane(id: paneID, in: sessionID)
        }

        return didBecome
    }

    override func resignFirstResponder() -> Bool {
        let didResign = super.resignFirstResponder()

        if didResign, let surface {
            // A pane-focus switch (e.g. clicking into a different split) can
            // happen mid-IME-composition. Without cancelling here, the
            // half-composed preedit text stays frozen and visible in this
            // now-unfocused pane indefinitely — `insertText` only clears it
            // on the next keystroke back in THIS pane.
            if hasMarkedText() {
                unmarkText()
            }
            ghostty_surface_set_focus(surface, false)
        }
        if didResign {
            resetPendingSurfaceKeyEvents()
            setAccessibilityFocused(false)
            runtime.setSecureInputFocused(false, for: paneID)
        }

        return didResign
    }

    func clearPendingSurfaceKeyEvents() {
        inputState.pendingSurfaceKeyEventGeneration &+= 1
        inputState.pendingSurfaceKeyEvents.removeAll()
        inputState.pendingSurfaceKeyWindow = nil
    }

    func resetPendingSurfaceKeyEvents() {
        clearPendingSurfaceKeyEvents()
        inputState.surfaceInputDiscarded = false
    }

    func discardPendingSurfaceKeyEvents(includingCurrentEvent: Bool = false) {
        let hadPendingInput = includingCurrentEvent || !inputState.pendingSurfaceKeyEvents.isEmpty
        clearPendingSurfaceKeyEvents()
        if hadPendingInput && !inputState.surfaceInputDiscarded {
            inputState.surfaceInputDiscarded = true
            NSSound.beep()
        }
    }

    private func consumeDiscardedSurfaceKeyEvent(_ event: NSEvent) -> Bool {
        guard inputState.surfaceInputDiscarded else { return false }
        // Escape acknowledges the discarded command; it is not sent to the
        // new shell. Focus changes also start a fresh input interval.
        if event.keyCode == 0x35 && !event.isARepeat {
            resetPendingSurfaceKeyEvents()
        } else {
            NSSound.beep()
        }
        return true
    }

    /// Keep the cold-start geometry wait without losing keys already addressed
    /// to this view. The queue belongs to one uninterrupted focus interval.
    private func deferKeyEventUntilSurfaceCreation(_ event: NSEvent) -> Bool {
        guard surface == nil,
            (lifecycleState.pendingSurfaceCreationWorkItem != nil || lifecycleState.bridgePreflightTask != nil),
            terminalIsFocused,
            sessionStore.selectedSessionID == sessionID,
            sessionStore.session(id: sessionID)?.layout.pane(id: paneID) != nil
        else { return false }

        guard !inputState.surfaceInputDiscarded else { return true }
        // Do not deliver a partial command after a long attach or an overflow.
        let firstEvent = inputState.pendingSurfaceKeyEvents.first ?? event
        guard inputState.pendingSurfaceKeyEvents.count < 256,
            ProcessInfo.processInfo.systemUptime - firstEvent.timestamp <= 2
        else {
            discardPendingSurfaceKeyEvents(includingCurrentEvent: true)
            return true
        }
        inputState.pendingSurfaceKeyWindow = window
        inputState.pendingSurfaceKeyEvents.append(event)
        return true
    }

    func deliverPendingSurfaceKeyEvents() {
        // A spawned SSH client may still be asking for credentials. Neither a
        // direct attach nor a local amx carrier proves remote shell readiness.
        if pane.executionPlan.remoteTarget != nil {
            discardPendingSurfaceKeyEvents()
            return
        }
        guard !inputState.surfaceInputDiscarded else { return }
        let events = inputState.pendingSurfaceKeyEvents
        let targetWindow = inputState.pendingSurfaceKeyWindow
        if let firstEvent = events.first,
            ProcessInfo.processInfo.systemUptime - firstEvent.timestamp > 2
        {
            discardPendingSurfaceKeyEvents()
            return
        }
        clearPendingSurfaceKeyEvents()
        let generation = inputState.pendingSurfaceKeyEventGeneration
        guard let expectedSurface = surface,
            targetWindow === window,
            terminalIsFocused,
            sessionStore.selectedSessionID == sessionID,
            sessionStore.session(id: sessionID)?.layout.pane(id: paneID) != nil
        else { return }

        for event in events {
            // A binding can close the pane or move focus during replay.
            guard inputState.pendingSurfaceKeyEventGeneration == generation,
                surface == expectedSurface, terminalIsFocused,
                sessionStore.selectedSessionID == sessionID,
                sessionStore.session(id: sessionID)?.layout.pane(id: paneID) != nil
            else { return }
            switch event.type {
            case .keyDown: keyDown(with: event)
            case .keyUp: keyUp(with: event)
            case .flagsChanged: flagsChanged(with: event)
            default: break
            }
        }
    }

    override func keyDown(with event: NSEvent) {
        runtime.cancelCommandRetry(toPane: paneID)
        if DocumentKeyViewTraversal.direction(for: event) != nil,
            sessionStore.session(id: sessionID)?.layout.firstDocumentGroup != nil,
            DocumentKeyViewTraversal.handle(event, in: window, from: self)
        {
            return
        }
        if consumeDiscardedSurfaceKeyEvent(event) { return }
        if deferKeyEventUntilSurfaceCreation(event) { return }
        guard let surface else {
            interpretKeyEvents([event])
            return
        }

        if searchState.isPresented,
           (event.keyCode == 0x35 || event.charactersIgnoringModifiers == "\u{1b}") {
            endSearch()
            return
        }

        markNeedsAttentionPromptAnswered()

        let action = event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS
        inputState.keyTextAccumulator = []
        defer { inputState.keyTextAccumulator = nil }

        let translatedModifierFlags = GhosttyInputMapper.modifierFlags(
            original: event.modifierFlags,
            translatedGhosttyMods: ghostty_surface_key_translation_mods(
                surface,
                GhosttyInputMapper.modifiers(event.modifierFlags)
            )
        )
        let translationEvent: NSEvent = if translatedModifierFlags == event.modifierFlags {
            event
        } else {
            NSEvent.keyEvent(
                with: event.type,
                location: event.locationInWindow,
                modifierFlags: translatedModifierFlags,
                timestamp: event.timestamp,
                windowNumber: event.windowNumber,
                context: nil,
                characters: event.characters(byApplyingModifiers: translatedModifierFlags) ?? "",
                charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "",
                isARepeat: event.isARepeat,
                keyCode: event.keyCode
            ) ?? event
        }
        let markedTextBefore = hasMarkedText()

        // Some IMEs swap the active keyboard layout mid-keystroke (e.g.
        // temporarily switching to a Latin layout while composing); skip the
        // lookup entirely while already composing since layout churn there
        // is expected IME behavior, not a signal to bail.
        let keyboardIdBefore: String? = markedTextBefore ? nil : GhosttyKeyboardLayout.id

        // `interpretKeyEvents` below may itself invoke `doCommand(by:)`,
        // which reads `inputState.lastPerformKeyEvent` to decide whether to redispatch
        // (see `GhosttySurfaceTextInputClient.doCommand`). That field is
        // scoped to a specific `performKeyEquivalent` pass, so stale state
        // left over from an earlier, already-resolved key equivalent must
        // not leak into this unrelated `interpretKeyEvents` call. Mirrors
        // Ghostty's `SurfaceView_AppKit.keyDown`.
        inputState.lastPerformKeyEvent = nil

        interpretKeyEvents([translationEvent])

        // Mirrors `keyboardIdBefore` above: only look up the (Carbon,
        // non-trivial) current keyboard layout when we weren't already
        // composing. Passing `GhosttyKeyboardLayout.id` directly as a call
        // argument would defeat this short-circuit — Swift evaluates all
        // arguments eagerly, unlike the `&&` this was ported from.
        let keyboardIdAfter: String? = markedTextBefore ? nil : GhosttyKeyboardLayout.id

        if GhosttySurfaceIMEPolicy.layoutChangedDuringComposition(
            markedTextBefore: markedTextBefore,
            keyboardIdBefore: keyboardIdBefore,
            keyboardIdAfter: keyboardIdAfter
        ) {
            // The layout changed and we weren't already composing — assume
            // an IME consumed this key and bail rather than double-processing.
            return
        }

        syncPreedit(clearIfNeeded: markedTextBefore)

        let composing = hasMarkedText() || markedTextBefore

        if markedTextBefore, let accumulatedText = inputState.keyTextAccumulator, !accumulatedText.isEmpty {
            // The IME just committed preedit text while handling this key
            // (Korean IME: composing a character, then arrow-navigating away
            // commits it). Send the committed text as its own key events —
            // not the pressed key itself, which the IME already consumed —
            // then replay the actual key only if it's one that should still
            // reach the terminal post-commit (e.g. the arrow that triggered
            // the commit).
            for text in accumulatedText {
                if GhosttySurfaceIMEPolicy.shouldSuppressComposingControlInput(text, composing: composing) {
                    continue
                }
                sendCommittedPreeditText(action, text: text, surface: surface)
            }

            if GhosttySurfaceIMEPolicy.shouldReplayCommittedPreeditKey(
                keyCode: translationEvent.keyCode,
                modifierFlags: translationEvent.modifierFlags
            ) {
                // No `text:` here — matches Ghostty's `keyAction(..., composing:
                // false)` call at the replay site, which omits `text` entirely
                // (defaults to nil). The replayed keys are always arrow keys,
                // whose `characters` fall in the private-use function-key range
                // `ghosttyText(for:)` already filters to nil, so this is also
                // the behaviorally-identical choice, not just a literal port.
                sendKeyEvent(
                    action,
                    event: event,
                    surface: surface,
                    composing: false,
                    translationModifierFlags: translationEvent.modifierFlags
                )
            }
            return
        }

        guard let accumulatedText = inputState.keyTextAccumulator, !accumulatedText.isEmpty else {
            // A raw control character (e.g. ctrl+h) arriving mid-composition
            // belongs to the IME, not the terminal.
            if GhosttySurfaceIMEPolicy.shouldSuppressComposingControlInput(event.characters, composing: composing) {
                return
            }

            sendKeyEvent(
                action,
                event: event,
                surface: surface,
                text: ghosttyText(for: translationEvent),
                composing: composing,
                translationModifierFlags: translationEvent.modifierFlags
            )
            return
        }

        for text in accumulatedText {
            // Drop bare control characters the IME accumulated while
            // composing so they don't leak through to the terminal.
            if GhosttySurfaceIMEPolicy.shouldSuppressComposingControlInput(text, composing: composing) {
                continue
            }

            sendKeyEvent(
                action,
                event: event,
                surface: surface,
                text: text,
                translationModifierFlags: translationEvent.modifierFlags
            )
        }
    }

    override func keyUp(with event: NSEvent) {
        guard !inputState.surfaceInputDiscarded else { return }
        if deferKeyEventUntilSurfaceCreation(event) { return }
        guard Self.terminalKeyUpDispatchValidation(
            hasSurface: surface != nil,
            isFirstResponder: window?.firstResponder === self
        ),
        let surface else {
            return
        }

        sendKeyEvent(GHOSTTY_ACTION_RELEASE, event: event, surface: surface)
    }

    static func terminalKeyUpDispatchValidation(
        hasSurface: Bool,
        isFirstResponder: Bool
    ) -> Bool {
        hasSurface && isFirstResponder
    }

    override func flagsChanged(with event: NSEvent) {
        guard !inputState.surfaceInputDiscarded else { return }
        if deferKeyEventUntilSurfaceCreation(event) { return }
        guard let surface else {
            return
        }

        if hasMarkedText() {
            return
        }

        guard let action = GhosttyInputMapper.flagsChangedAction(
            keyCode: event.keyCode,
            modifierFlags: event.modifierFlags
        ) else {
            return
        }

        sendKeyEvent(action, event: event, surface: surface)

        // INT-632: covers the stationary-mouse cases that `sendMousePosition`'s
        // continuous injection can't see (no motion event fires while the
        // pointer is still). ⌘-down arms hover for "mouse already resting on
        // a link, then presses ⌘" — mirroring libghostty's hover-refresh on
        // physical Shift in its `keyCallback`. ⌘-up fires the SAME probe
        // with plain mods (nothing injected once ⌘ leaves the flags): the
        // key event's mods-changed branch clears only the visuals, and a
        // stale `over_link` would open a link on a later motionless PLAIN
        // click. Not perfectly byte-identical to physical ⌘⇧ — this path
        // can emit one same-cell-deduped motion report where the key path
        // emits none; accepted, bounded to one event per ⌘ transition.
        //
        // Guards: flagsChanged goes to the FIRST RESPONDER, not the view
        // under the pointer, so a ⌘ chord with the mouse elsewhere must not
        // fabricate a position report (`currentMousePositionInView` returns
        // nil off-view), and mid-drag it must not interrupt the TUI's drag
        // stream (`hasNoMouseButtonHeld`, the same invariant every other
        // non-drag position sender holds).
        if GhosttyInputMapper.isCommandKeyCode(event.keyCode),
           hasNoMouseButtonHeld,
           ghostty_surface_mouse_captured(surface),
           let pos = currentMousePositionInView() {
            nativeMouseLink.withLock { $0.beginPositionUpdate() }
            ghostty_surface_mouse_pos(
                surface,
                pos.x,
                pos.y,
                GhosttyInputMapper.mouseModifiers(event.modifierFlags, mouseCaptured: true)
            )
            nativeMouseLink.withLock { $0.endPositionUpdate() }
            inputState.reportedMousePosition = pos
            inputState.reportedMouseSurfaceIdentity = currentMouseSurfaceIdentity
        }

        // INT-453: ⌘ pressed while already resting on a link promotes the peek to
        // instant (no new `updateMouseOverLink` fires for an unchanged link).
        if GhosttyInputMapper.isCommandKeyCode(event.keyCode),
            event.modifierFlags.contains(.command)
        {
            promoteLinkPeekForCommandIfHovering()
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if DocumentKeyViewTraversal.direction(for: event) != nil,
            window?.firstResponder === self,
            sessionStore.session(id: sessionID)?.layout.firstDocumentGroup != nil,
            DocumentKeyViewTraversal.handle(event, in: window, from: self)
        {
            return true
        }

        if Self.isApplicationCommandShortcut(event),
           NSApp.mainMenu?.performKeyEquivalent(with: event) == true {
            return true
        }

        if event.type == .keyDown, window?.firstResponder === self,
            consumeDiscardedSurfaceKeyEvent(event)
        {
            return true
        }

        guard event.type == .keyDown,
              window?.firstResponder === self,
              let surface else {
            return false
        }

        // Ask libghostty whether this exact key sequence resolves to a
        // configured binding (Ghostty reference: SurfaceView_AppKit.swift
        // performKeyEquivalent, ~1290-1319, via `ghostty_surface_key_is_binding`).
        // A recognized binding is safe to encode immediately: the terminal
        // already knows what to do with it, so there's nothing to gain by
        // giving AppKit's text-editing responder chain (`doCommand(by:)`)
        // first crack — and doing so risks it silently swallowing the key
        // instead (see `performNonBindingKeyEquivalent`).
        if isGhosttyBinding(event, surface: surface) {
            runtime.cancelCommandRetry(toPane: paneID)
            return sendKeyEvent(
                event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS,
                event: event,
                surface: surface,
                text: ghosttyText(for: event)
            )
        }

        return performNonBindingKeyEquivalent(event, surface: surface)
    }

    /// Whether libghostty has a configured binding for this exact key event.
    /// Mirrors `Ghostty.Surface.keyIsBinding` — we only need the yes/no here,
    /// not the returned `ghostty_binding_flags_e` (awesoMux has no
    /// key-sequence/key-table concept to gate on, unlike Ghostty's own
    /// `MenuShortcutManager`-driven menu dispatch).
    func isGhosttyBinding(_ event: NSEvent, surface: ghostty_surface_t) -> Bool {
        var keyEvent = ghostty_input_key_s()
        keyEvent.action = GHOSTTY_ACTION_PRESS
        keyEvent.keycode = UInt32(event.keyCode)
        keyEvent.mods = GhosttyInputMapper.modifiers(event.modifierFlags)
        keyEvent.consumed_mods = GhosttyInputMapper.modifiers(
            event.modifierFlags.subtracting([.control, .command])
        )
        keyEvent.composing = false
        keyEvent.unshifted_codepoint = unshiftedCodepoint(for: event)

        var flags = ghostty_binding_flags_e(0)
        return (event.characters ?? "").withCString { ptr in
            keyEvent.text = ptr
            return ghostty_surface_key_is_binding(surface, keyEvent, &flags)
        }
    }

    /// Handles a command/control-modified key that is NOT a libghostty
    /// binding. Delegates the decision to `GhosttyKeyEquivalentPolicy` (pure,
    /// unit-tested) and only does the AppKit-side dispatch here.
    ///
    /// `surface` is unused directly but kept in the signature to mirror
    /// `isGhosttyBinding`'s call shape and make the call site read as
    /// "we already confirmed there's a live surface."
    func performNonBindingKeyEquivalent(_ event: NSEvent, surface: ghostty_surface_t) -> Bool {
        let (decision, updatedLastPerformKeyEvent) = GhosttyKeyEquivalentPolicy.decideNonBindingKeyEquivalent(
            charactersIgnoringModifiers: event.charactersIgnoringModifiers,
            characters: event.characters,
            modifierFlags: event.modifierFlags,
            timestamp: event.timestamp,
            lastPerformKeyEvent: inputState.lastPerformKeyEvent
        )
        inputState.lastPerformKeyEvent = updatedLastPerformKeyEvent

        switch decision {
        case .ignore, .waitForResponderChain:
            return false

        case let .encode(equivalent), let .redispatch(equivalent):
            return dispatchKeyEquivalent(equivalent, from: event)
        }
    }

    /// Builds a synthetic keyDown carrying `equivalent` as its characters and
    /// routes it through our own `keyDown(with:)` — reusing the full
    /// translation/IME-aware encode path rather than duplicating it here.
    /// Mirrors Ghostty's `finalEvent` construction in `performKeyEquivalent`.
    func dispatchKeyEquivalent(_ equivalent: String, from event: NSEvent) -> Bool {
        guard let finalEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: event.locationInWindow,
            modifierFlags: event.modifierFlags,
            timestamp: event.timestamp,
            windowNumber: event.windowNumber,
            context: nil,
            characters: equivalent,
            charactersIgnoringModifiers: equivalent,
            isARepeat: event.isARepeat,
            keyCode: event.keyCode
        ) else {
            return false
        }

        // `keyDown(with:)` below can reenter synchronously: `interpretKeyEvents`
        // may call `doCommand(by:)`, whose default case can redispatch via
        // `NSApp.sendEvent`, which can route right back through
        // `performKeyEquivalent` → `dispatchKeyEquivalent` → here, nested
        // inside the ORIGINAL `keyDown`'s own `interpretKeyEvents` call. The
        // nested `keyDown(with: finalEvent)` unconditionally resets
        // `inputState.keyTextAccumulator = []` on entry and nils it via its own `defer`
        // on exit — without saving/restoring here, that clobbers whatever
        // the enclosing (outer) `keyDown` call had already accumulated,
        // silently dropping IME input. `inputState.keyTextAccumulator` is a
        // per-keystroke ephemeral batch (unlike `inputState.markedText`, which is
        // legitimately shared, continuously-updated IME UI state with no
        // "outer vs. nested" distinction) — save/restore is scoped to this
        // one field.
        let savedAccumulator = inputState.keyTextAccumulator
        defer { inputState.keyTextAccumulator = savedAccumulator }

        keyDown(with: finalEvent)
        return true
    }

    static func isApplicationCommandShortcut(_ event: NSEvent) -> Bool {
        event.type == .keyDown
            && event.modifierFlags
                .intersection(.deviceIndependentFlagsMask)
                .contains(.command)
    }

    static func isCommandSubmitKey(_ event: NSEvent, text: String?) -> Bool {
        if event.keyCode == 0x24 || event.keyCode == 0x4C {
            return true
        }

        return text?.contains(where: { $0 == "\n" || $0 == "\r" }) == true
    }

    static let submittedSSHCommandCaptureLimit = 2_048

    static func isBackspace(_ event: NSEvent, text: String?) -> Bool {
        event.keyCode == 0x33
            || text?.contains(where: { $0 == "\u{7f}" || $0 == "\u{8}" }) == true
    }

    static func applySubmittedSSHCommandLineControl(
        _ event: NSEvent,
        to inputState: GhosttySurfaceInputState
    ) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch event.keyCode {
        case 48, 53, 115, 116, 117, 119, 121, 123, 124, 125, 126:
            // Completion, vi mode, navigation, history, and forward deletion
            // can change the line without matching the captured append order.
            inputState.disableSubmittedSSHCommandCapture()
            return true
        default:
            break
        }
        if modifiers.contains(.option) {
            inputState.disableSubmittedSSHCommandCapture()
            return true
        }
        guard modifiers.contains(.control) else {
            return false
        }
        if modifiers.isDisjoint(with: [.command, .option, .shift]), event.characters == "\u{3}" {
            inputState.resetSubmittedSSHCommandCapture()
        } else {
            inputState.disableSubmittedSSHCommandCapture()
        }
        return true
    }

    static func isPossibleSubmittedSSHCommandPrefix(_ input: String) -> Bool {
        let trimmed = input.drop(while: \.isWhitespace)
        guard !trimmed.isEmpty else {
            return true
        }
        let command = trimmed.prefix(while: { !$0.isWhitespace })
        return "ssh".hasPrefix(String(command))
    }

    override func mouseDown(with event: NSEvent) {
        // A click on the hovered link opens through the existing open-URL gate;
        // dismiss the peek preview first (transient would also close, but this
        // clears state deterministically and keeps click-through intact).
        dismissLinkPeek()
        inputState.armedLinkClickValue = nil
        inputState.armedMarkdownClick = nil
        inputState.appOwnedMarkdownClickActive = false
        // Any new press cancels a prior click's deferred open — this is what
        // turns the second press of a double-click into a cancellation.
        inputState.pendingLinkOpenWorkItem?.cancel()
        inputState.pendingLinkOpenWorkItem = nil
        // No extra `makeFirstResponder` here — `localEventLeftMouseDown`
        // (below) already transferred focus for this click, via a global
        // event monitor that runs BEFORE the responder chain.
        //
        // INT-607: that monitor's `return nil` was meant to also PREVENT this
        // override from running at all for a focus-only click (mirrors
        // Ghostty's `SurfaceView_AppKit.mouseDown`), so the click would never
        // be forwarded to whatever mouse-mode TUI is running in the
        // newly-focused pane. Live diagnostic capture proved that prevention
        // does not hold: `localEventLeftMouseDown` logs `consumed-focus-transfer`
        // and THIS override still fires for the same click a millisecond
        // later — on every focus-transfer click observed, not intermittently.
        // With the shared monitor, this override remains the authoritative
        // decision point: the policy's focus-only latch, set by the monitor's
        // prediction, is consumed here to decide whether THIS click's press
        // should reach libghostty at all — not just whether to un-arm a release
        // suppression after the fact.
        let wasFocusOnlyClick = inputState.mouseButtonPolicy.isFocusOnlyLeftClickArmed
        let currentSurface = surface
        let shouldCheckMouseCapture = !wasFocusOnlyClick
            && inputState.hasPendingFocusTransferClick
            && event.clickCount > 1
        let mouseCaptured = if shouldCheckMouseCapture, let currentSurface {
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
               sendMouseButton(.press, button: GHOSTTY_MOUSE_LEFT, event: event) {
                sendMouseButton(.release, button: GHOSTTY_MOUSE_LEFT, event: event)
            }
        }

        // The policy suppresses the paired release unless this press has a
        // current surface identity. That covers cold-start/respawn windows and
        // lets the later mouseUp verify it is still talking to the same native
        // surface incarnation.
        let hasRemoteFileContext =
            sessionStore.session(id: sessionID)?.layout.pane(id: paneID).map {
                RemoteMarkdownReadRouting.isRemoteFileContext($0)
            } == true
            && event.modifierFlags.intersection([.control, .option, .shift]).isEmpty
        if let markdown = markdownClick(at: event) {
            inputState.appOwnedMarkdownClickActive = true
            if event.clickCount == 1 { inputState.armedMarkdownClick = markdown }
        } else if event.clickCount == 1, !event.modifierFlags.contains(.command) {
            if hasRemoteFileContext {
                if GhosttyMarkdownClickProbe.isCurrent(
                    press: mousePosition(for: event), reported: inputState.reportedMousePosition,
                    surface: currentMouseSurfaceIdentity, reportedSurface: inputState.reportedMouseSurfaceIdentity)
                {
                    inputState.armedLinkClickValue = nativeMouseLink.withLock { $0.isUpdatingPosition ? nil : $0.value }
                }
            } else {
                inputState.armedLinkClickValue = inputState.mouseOverLink
            }
        }
        sendMouseButton(.press, button: GHOSTTY_MOUSE_LEFT, event: event)
        markNeedsAttentionPromptAnsweredFromCapturedMouse()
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
            inputState.armedLinkClickValue = nil
            return
        }

        sendMouseButton(.release, button: GHOSTTY_MOUSE_LEFT, event: event)
        markNeedsAttentionPromptAnsweredFromCapturedMouse()

        if let markdown = inputState.armedMarkdownClick {
            inputState.armedMarkdownClick = nil
            deferMarkdownClick(markdown)
            return
        }

        // INT-453: complete plain-click link activation (armed at press,
        // cancelled by drag). Routed through the same funnel as
        // libghostty-driven opens, so document routing and the
        // resolve/classify/block-confirm gates are identical — a plain click
        // on a blocked link must raise the confirm, never fail silently.
        // Deferred by the double-click interval: the next press cancels, so
        // word/line selection inside a hyperlink never opens it.
        if let value = inputState.armedLinkClickValue {
            inputState.armedLinkClickValue = nil
            guard !event.modifierFlags.contains(.command) else {
                // ⌘ acquired mid-gesture: libghostty's release path owns it.
                return
            }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.inputState.pendingLinkOpenWorkItem = nil
                Task { @MainActor in
                    await GhosttyRuntime.openURLAction(OpenURLAction(value), from: self)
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
    // consumed by `mouseDown` above — see INT-607 comment there for why this
    // monitor's OWN `nil` return can no longer be trusted to prevent dispatch
    // on its own.
    // The shared monitor has already resolved this surface by window hit-test,
    // so overlay clicks never reach this method.
    func localEventLeftMouseDown(_ event: NSEvent) -> NSEvent? {
        guard let window,
              event.window != nil,
              window == event.window else {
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
            // another thread between here and there (adversarial review,
            // round 1). Cleared by `defer`, so the flag cannot outlive the
            // gesture that set it.
            inputState.rightClickMenuRouteArmed = true
            defer { inputState.rightClickMenuRouteArmed = false }
            // AppKit consults `menu(for:)` from here and pops the menu.
            super.rightMouseDown(with: event)
            return
        }

        // Same cold-start/respawn race as the left button (INT-607 follow-up,
        // caught by adversarial review): don't allow a release through if the
        // press itself never reached a live surface.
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
        // Same cold-start/respawn race as the left button (INT-607 follow-up).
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
        // here would close the peek the moment it opened (review finding). A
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
        addTrackingArea(NSTrackingArea(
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
        // INT-607: the shipped mouseMoved/mouseEntered guard doesn't cover this
        // handler — if AppKit is dispatching mouseDragged with no button
        // physically held (the "AppKit's own button-tracking state confused"
        // lead), this log line proves it directly.
        logMouseDiagnostic(event: "mouse-dragged")
        // A drag is a selection gesture, not a click — never open the link the
        // press started on.
        inputState.armedLinkClickValue = nil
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

        // True Ghostty parity (`SurfaceView_AppKit.scrollWheel`): send ONLY the
        // wheel report, no pre-scroll `ghostty_surface_mouse_pos`. The always-on
        // `.mouseMoved` tracking area (see `updateTrackingAreas`) keeps
        // libghostty's pointer current on hover, so the report lands at the right
        // cell without an extra position push — and crucially we no longer inject
        // a stray mouse-MOTION report before every wheel event, which Ghostty
        // never does (INT-523: awesoMux was interleaving motion+wheel into the
        // inner app's stream where Ghostty sends clean wheel reports).
        //
        // 2x multiplier on PRECISE deltas (matches Ghostty): one physical scroll
        // maps to fewer, larger wheel reports instead of a flood of tiny ones.
        var x = event.scrollingDeltaX
        var y = event.scrollingDeltaY
        if event.hasPreciseScrollingDeltas {
            x *= 2
            y *= 2
        }

        ghostty_surface_mouse_scroll(
            surface,
            x,
            y,
            GhosttyInputMapper.scrollMods(event)
        )
    }

    @IBAction func copy(_ sender: Any?) {
        performBindingAction("copy_to_clipboard")
    }

    @IBAction func paste(_ sender: Any?) {
        performBindingAction("paste_from_clipboard")
    }

    // Ghostty (`SurfaceView_AppKit.swift:1627-1633`) triggers the same
    // `paste_from_clipboard` binding action as `paste(_:)` — libghostty's
    // clipboard-paste handling already strips formatting, so there's no
    // separate "plain text" binding action to call.
    @IBAction func pasteAsPlainText(_ sender: Any?) {
        performBindingAction("paste_from_clipboard")
    }

    // Ghostty: `SurfaceView_AppKit.swift:1635-1641`.
    @IBAction func pasteSelection(_ sender: Any?) {
        performBindingAction("paste_from_selection")
    }

    @IBAction override func selectAll(_ sender: Any?) {
        performBindingAction("select_all")
    }

    // Ghostty: `SurfaceView_AppKit.swift:1659-1665`.
    @IBAction func selectionForFind(_ sender: Any?) {
        performBindingAction("search_selection")
    }

    /// INT-197: the Edit menu's Copy/Paste/Select All items (nil-target,
    /// Cmd-C/V/A) validate against this view when it's the menu's resolved
    /// target. Enabling them here — instead of the old `performKeyEquivalent`
    /// keyCode dispatch — lets AppKit route the shortcuts through the menu
    /// item, which restores VoiceOver's "Copy, Edit menu" announcement and
    /// delegates keyboard-layout translation to the menu's own key-equivalent
    /// matching. When another responder (sidebar field, findbar) is first
    /// responder, the menu resolves to *that* responder, so this view yields
    /// structurally. And if resolution walks the responder chain up to this
    /// view while the surface itself is not first responder (e.g. an internal
    /// child is focused), the `isFirstResponder` gate disables the terminal
    /// edit actions — that fallthrough is intentional, not a gap.
    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        // Both trailing arguments are `@autoclosure`: AppKit revalidates every
        // Edit-menu item on every Cmd-modified keystroke, and neither the
        // render-mutex lock behind `ghostty_surface_has_selection` nor the
        // pasteboard IPC behind `declaresSupportedContent` may run for an
        // action that does not consult it.
        //
        // The pasteboard check reads metadata only — see
        // `declaresSupportedContent`. Reading its contents here would trip
        // macOS 15's paste-permission alert every time a menu opens.
        Self.terminalEditActionValidation(
            action: item.action,
            hasSurface: surface != nil,
            isFirstResponder: window?.firstResponder === self,
            hasSelection: surface.map { ghostty_surface_has_selection($0) } ?? false,
            pasteboardHasSupportedContent:
                TerminalPasteboardString
                .declaresSupportedContent(NSPasteboard.general)
        ) ?? true
    }

    /// Pure decision for `validateUserInterfaceItem`. `nil` means "not one of
    /// the gated terminal edit actions" — the caller falls back to AppKit's
    /// default of auto-enabling any action the target responds to, so a dead
    /// surface only disables the gated actions, not everything else routed at
    /// this view. Every gated action funnels into `performBindingAction`,
    /// which silently no-ops on a dead surface, and a menu item that can't do
    /// anything should say so.
    ///
    /// `hasSelection` and `pasteboardHasSupportedContent` have no defaults on
    /// purpose. There is exactly one production call site, and a default that
    /// preserved the old answer would leave the added gates dead there while
    /// tests still passed. They are `@autoclosure` so each `case` forces only
    /// the one it needs — both are expensive at the call site, and this runs
    /// per Edit-menu item on every Cmd-modified keystroke. `&&` already
    /// short-circuits, so the cheap gates still come first.
    static func terminalEditActionValidation(
        action: Selector?,
        hasSurface: Bool,
        isFirstResponder: Bool,
        hasSelection: @autoclosure () -> Bool,
        pasteboardHasSupportedContent: @autoclosure () -> Bool
    ) -> Bool? {
        switch action {
        case #selector(GhosttySurfaceNSView.copy(_:)),
             #selector(GhosttySurfaceNSView.selectionForFind(_:)):
            return hasSurface && isFirstResponder && hasSelection()
        case #selector(GhosttySurfaceNSView.paste(_:)),
            #selector(GhosttySurfaceNSView.pasteAsPlainText(_:)):
            return hasSurface && isFirstResponder && pasteboardHasSupportedContent()
        // `pasteSelection` reads the terminal's own selection clipboard, not
        // the general pasteboard, and `selectAll` needs neither input.
        case #selector(GhosttySurfaceNSView.selectAll(_:)),
            #selector(GhosttySurfaceNSView.pasteSelection(_:)):
            return hasSurface && isFirstResponder
        default:
            return nil
        }
    }

    /// Returns whether the completion actually reached libghostty. `false`
    /// means the surface was torn down (process exited, view disposed)
    /// while its confirm dialog was still up — callers must not treat that
    /// as a real outcome (e.g. announcing success/cancellation to VoiceOver
    /// for a completion that silently no-opped).
    ///
    /// A `confirmed` completion delivers the data as a single text/plain
    /// representation; an unconfirmed one denies the native request — the
    /// prompt path's cancel/drop shapes both route here, while raw read
    /// completions use `completeReadRequest` (an unconfirmed read delivery
    /// is not a denial).
    @discardableResult
    func completeClipboardRequest(
        data: String,
        state: UnsafeMutableRawPointer?,
        confirmed: Bool
    ) -> Bool {
        guard let surface, let state else {
            return false
        }
        guard confirmed else {
            ghostty_surface_deny_clipboard_request(surface, state)
            return true
        }

        return data.withCString { cData in
            "text/plain".withCString { mime in
                var content = ghostty_clipboard_content_s(
                    mime: mime,
                    data: cData,
                    len: data.utf8.count
                )
                // The completion struct borrows `content` for the duration of
                // the completion call below; take the pointer explicitly so
                // the borrow outlives both statements.
                withUnsafeMutablePointer(to: &content) { contentPointer in
                    var complete = ghostty_clipboard_complete_s(
                        contents: contentPointer,
                        contents_len: 1,
                        available: nil,
                        available_len: 0,
                        confirmed: true,
                        remember: false
                    )
                    ghostty_surface_complete_clipboard_request(surface, &complete, state)
                }
                return true
            }
        }
    }

    /// Completes a clipboard READ started by the runtime callback: the served
    /// representations plus, for listing requests, the available-type listing.
    /// Returns whether the completion actually reached libghostty (see
    /// `completeClipboardRequest` above).
    @discardableResult
    func completeReadRequest(
        contents: [(mime: String, data: Data)],
        available: [String],
        state: UnsafeMutableRawPointer?
    ) -> Bool {
        guard let surface, let state else {
            return false
        }

        // Copy everything into C memory for the duration of the call.
        var cStrings: [UnsafeMutablePointer<CChar>] = []
        var cDatas: [UnsafeMutableRawPointer] = []
        defer {
            cStrings.forEach { free($0) }
            cDatas.forEach { $0.deallocate() }
        }

        var cContents: [ghostty_clipboard_content_s] = []
        for entry in contents {
            guard let mime = strdup(entry.mime) else { continue }
            cStrings.append(mime)
            let buffer = UnsafeMutableRawPointer.allocate(
                byteCount: max(entry.data.count, 1),
                alignment: 1
            )
            cDatas.append(buffer)
            entry.data.withUnsafeBytes { source in
                if let base = source.baseAddress {
                    buffer.copyMemory(from: base, byteCount: source.count)
                }
            }
            cContents.append(
                ghostty_clipboard_content_s(
                    mime: mime,
                    data: buffer.assumingMemoryBound(to: CChar.self),
                    len: entry.data.count
                )
            )
        }

        var cAvailable: [UnsafePointer<CChar>] = []
        for mime in available {
            guard let copied = strdup(mime) else { continue }
            cStrings.append(copied)
            cAvailable.append(UnsafePointer(copied))
        }

        cContents.withUnsafeBufferPointer { contentsBuffer in
            cAvailable.withUnsafeBufferPointer { availableBuffer in
                var complete = ghostty_clipboard_complete_s(
                    contents: contentsBuffer.baseAddress,
                    contents_len: contentsBuffer.count,
                    available: availableBuffer.baseAddress,
                    available_len: availableBuffer.count,
                    confirmed: false,
                    remember: false
                )
                ghostty_surface_complete_clipboard_request(surface, &complete, state)
            }
        }
        return true
    }

    /// Denies a pending clipboard request outright. Returns whether the
    /// request actually reached libghostty (surface still alive).
    @discardableResult
    func denyClipboardRequest(state: UnsafeMutableRawPointer?) -> Bool {
        guard let surface, let state else {
            return false
        }
        ghostty_surface_deny_clipboard_request(surface, state)
        return true
    }

    @discardableResult
    func sendKeyEvent(
        _ action: ghostty_input_action_e,
        event: NSEvent,
        surface: ghostty_surface_t,
        text: String? = nil,
        composing: Bool = false,
        translationModifierFlags: NSEvent.ModifierFlags? = nil
    ) -> Bool {
        var keyEvent = ghostty_input_key_s()
        keyEvent.action = action
        keyEvent.keycode = UInt32(event.keyCode)
        keyEvent.mods = GhosttyInputMapper.modifiers(event.modifierFlags)
        keyEvent.consumed_mods = GhosttyInputMapper.modifiers(
            (translationModifierFlags ?? event.modifierFlags)
                .subtracting([.control, .command])
        )
        keyEvent.text = nil
        keyEvent.composing = composing
        keyEvent.unshifted_codepoint = unshiftedCodepoint(for: event)
        let shouldRefreshShellActivity = shouldRefreshShellActivityForCommandSubmit(
            action: action,
            event: event,
            text: text
        )
        let isCommandSubmit = action == GHOSTTY_ACTION_PRESS
            && Self.isCommandSubmitKey(event, text: text)
        let submittedAtObservedShellPrompt =
            isCommandSubmit
            && promptMarkerIsAwayFromPrompt() == false
        let submittedFromLocalShell =
            submittedAtObservedShellPrompt
            && documentNudgeForegroundComm().map(ShellRecognition.isRecognizedShell) == true
        prepareShellActivityCommandSubmit(
            shouldRefreshShellActivity: shouldRefreshShellActivity
        )

        // Only attach `text` for printable input. Control characters (< 0x20)
        // are encoded by libghostty's KeyEncoder from `keycode` + `mods`; if we
        // pass them as text the encoder skips that path and the byte goes out
        // raw. Concretely: Shift-Tab arrives as U+0019 (BackTab) and would
        // bypass the CSI Z encoding the terminal expects — Claude Code's
        // mode toggle, reverse-tab completion, etc. all break. Mirrors
        // Ghostty's reference SurfaceView_AppKit.keyAction.
        guard let text, let firstByte = text.utf8.first, firstByte >= 0x20 else {
            let handled = ghostty_surface_key(surface, keyEvent)
            observeSubmittedSSHCommandInput(
                action: action,
                event: event,
                text: text,
                handled: handled,
                isCommandSubmit: isCommandSubmit,
                submittedAtObservedShellPrompt: submittedAtObservedShellPrompt,
                submittedFromLocalShell: submittedFromLocalShell
            )
            scheduleShellActivityRefreshIfCommandSubmitted(
                handled: handled,
                shouldRefreshShellActivity: shouldRefreshShellActivity
            )
            return handled
        }

        let handled = text.withCString { cText in
            keyEvent.text = cText
            return ghostty_surface_key(surface, keyEvent)
        }
        observeSubmittedSSHCommandInput(
            action: action,
            event: event,
            text: text,
            handled: handled,
            isCommandSubmit: isCommandSubmit,
            submittedAtObservedShellPrompt: submittedAtObservedShellPrompt,
            submittedFromLocalShell: submittedFromLocalShell
        )
        scheduleShellActivityRefreshIfCommandSubmitted(
            handled: handled,
            shouldRefreshShellActivity: shouldRefreshShellActivity
        )
        return handled
    }

    /// Best-effort safety/presentation signal: printable input, Backspace, and
    /// Ctrl-C line resets are observed. Navigation, completion, history, paste,
    /// and unmodeled editing disable capture until Ctrl-C or typing on a fresh
    /// line; Enter re-arms capture but does not reconstruct ignored input.
    /// Terminal modes and custom `stty` bindings are not modeled.
    /// The declared `PaneExecutionPlan` remains the authority
    /// for remote work.
    func observeSubmittedSSHCommandInput(
        action: ghostty_input_action_e,
        event: NSEvent,
        text: String?,
        handled: Bool,
        isCommandSubmit: Bool,
        submittedAtObservedShellPrompt: Bool,
        submittedFromLocalShell: Bool = false
    ) {
        guard handled else {
            return
        }
        if action == GHOSTTY_ACTION_REPEAT {
            if !Self.applySubmittedSSHCommandLineControl(event, to: inputState) {
                inputState.disableSubmittedSSHCommandCapture()
            }
            return
        }
        guard action == GHOSTTY_ACTION_PRESS else { return }

        if isCommandSubmit {
            let command = inputState.submittedSSHCommandBuffer
            inputState.resetSubmittedSSHCommandCapture()
            if !command.isEmpty || submittedFromLocalShell {
                recordSubmittedCommand(
                    command,
                    submittedAtObservedShellPrompt: submittedAtObservedShellPrompt,
                    submittedFromLocalShell: submittedFromLocalShell
                )
            }
            return
        }

        if Self.applySubmittedSSHCommandLineControl(event, to: inputState) {
            return
        }

        guard !inputState.submittedSSHCommandCaptureDisabled else {
            return
        }
        if Self.isBackspace(event, text: text) {
            if !inputState.submittedSSHCommandBuffer.isEmpty {
                inputState.submittedSSHCommandBuffer.removeLast()
            }
            return
        }
        guard let text, !text.isEmpty else {
            return
        }
        inputState.submittedSSHCommandBuffer.append(text)
        if inputState.submittedSSHCommandBuffer.count > Self.submittedSSHCommandCaptureLimit
            || !Self.isPossibleSubmittedSSHCommandPrefix(inputState.submittedSSHCommandBuffer)
        {
            inputState.disableSubmittedSSHCommandCapture()
        }
    }

    static func shouldResetAgentIdentityForSubmittedSSH(
        command: String,
        agentKind: AgentKind,
        submittedAtObservedShellPrompt: Bool,
        isSSHCommand: Bool? = nil
    ) -> Bool {
        submittedAtObservedShellPrompt
            && agentKind != .shell
            && (isSSHCommand ?? RemoteSSHCommandTarget.isSSHCommand(command))
    }

    func recordSubmittedCommand(
        _ command: String,
        submittedAtObservedShellPrompt: Bool,
        submittedFromLocalShell: Bool = false
    ) {
        let liveAgentKind =
            sessionStore.session(id: sessionID)?
            .layout.pane(id: paneID)?.agentKind ?? .shell
        let isSSHCommand = RemoteSSHCommandTarget.isSSHCommand(command)
        if Self.shouldResetAgentIdentityForSubmittedSSH(
            command: command,
            agentKind: liveAgentKind,
            submittedAtObservedShellPrompt: submittedAtObservedShellPrompt,
            isSSHCommand: isSSHCommand
        ) {
            applyAgentRuntimeEvent(
                AgentRuntimeEvent(
                    source: .unknown,
                    executionState: .idle,
                    phase: .sessionEnd
                ))
        }
        sessionStore.noteSubmittedCommand(
            sessionID: sessionID,
            paneID: paneID,
            command: command,
            submittedFromLocalShell: submittedFromLocalShell
        )
        replenishPendingSSHForegroundProbeBudget()
    }

    /// Sends IME-committed preedit text as its own key event, deliberately
    /// bypassing keycode/mods (matches Ghostty's `committedPreeditTextAction`,
    /// `SurfaceView_AppKit.swift:1490-1505`): this text was already fully
    /// resolved by the IME, so there's no real key/modifier combination to
    /// attach — encoding it with `keycode: 0, mods: NONE` tells libghostty's
    /// KeyEncoder to treat it purely as text.
    @discardableResult
    func sendCommittedPreeditText(
        _ action: ghostty_input_action_e,
        text: String,
        surface: ghostty_surface_t
    ) -> Bool {
        if !text.isEmpty { inputState.disableSubmittedSSHCommandCapture() }
        var keyEvent = ghostty_input_key_s()
        keyEvent.action = action
        keyEvent.keycode = 0
        keyEvent.text = nil
        keyEvent.composing = false
        keyEvent.mods = GHOSTTY_MODS_NONE
        keyEvent.consumed_mods = GHOSTTY_MODS_NONE
        keyEvent.unshifted_codepoint = 0

        return text.withCString { cText in
            keyEvent.text = cText
            return ghostty_surface_key(surface, keyEvent)
        }
    }

    var isShellPane: Bool {
        // A headless surface can still hold the restored session after a fresh shell starts.
        sessionStore.session(id: sessionID)?.layout.pane(id: paneID)?.agentKind == .shell
    }

    func shouldRefreshShellActivityForCommandSubmit(
        action: ghostty_input_action_e,
        event: NSEvent,
        text: String?
    ) -> Bool {
        action == GHOSTTY_ACTION_PRESS
            && isShellPane
            && Self.isCommandSubmitKey(event, text: text)
    }

    func scheduleShellActivityRefreshIfCommandSubmitted(
        handled: Bool,
        shouldRefreshShellActivity: Bool
    ) {
        guard handled,
              shouldRefreshShellActivity else {
            return
        }

        runtime.scheduleShellActivityRefreshAfterCommandSubmit(for: paneID, in: sessionStore)
    }

    func prepareShellActivityCommandSubmit(
        shouldRefreshShellActivity: Bool
    ) {
        guard shouldRefreshShellActivity else {
            return
        }

        // Clear this pane's command-finished idle latch BEFORE the global
        // refresh so the submit's own sample reads the true prompt-marker
        // state instead of a stale latch left by the previous command.
        shellCommandFinishedIdleLatched = false
        runtime.refreshShellActivity(in: sessionStore)
    }

    func ghosttyText(for event: NSEvent) -> String? {
        guard let characters = event.characters, !characters.isEmpty else {
            return nil
        }

        if characters.count == 1,
           let scalar = characters.unicodeScalars.first {
            if scalar.value < 0x20 {
                return event.characters(
                    byApplyingModifiers: event.modifierFlags.subtracting(.control)
                )
            }

            if scalar.value >= 0xF700 && scalar.value <= 0xF8FF {
                return nil
            }
        }

        return characters
    }

    func unshiftedCodepoint(for event: NSEvent) -> UInt32 {
        guard event.type == .keyDown || event.type == .keyUp,
              let characters = event.characters(byApplyingModifiers: []),
              let scalar = characters.unicodeScalars.first else {
            return 0
        }

        return scalar.value
    }

    /// Whether a libghostty binding action puts USER-authored text into the
    /// pane, which answers a pending prompt exactly as typing does. Paste never
    /// passes through `keyDown` — ⌘V and the Edit menu both route straight to
    /// the `paste*` IBActions — so `performBindingAction` is the one shared
    /// choke point all three paste variants funnel through. Copy, select-all
    /// and search share that funnel and must NOT count: they move nothing into
    /// the terminal.
    static func bindingActionDeliversUserText(_ action: String) -> Bool {
        action.hasPrefix("paste_")
    }

    /// A paste with nothing behind it answers no prompt. `paste_from_clipboard`
    /// reads the general pasteboard; `paste_from_selection` reads Ghostty's own
    /// selection buffer, which has no AppKit seam here, so only the clipboard
    /// variant can be pre-checked.
    private static func pasteActionHasContent(_ action: String) -> Bool {
        guard action == "paste_from_clipboard" else { return true }
        return NSPasteboard.general.string(forType: .string)?.isEmpty == false
    }

    @discardableResult
    func performBindingAction(_ action: String) -> Bool {
        if inputState.surfaceInputDiscarded
            && (Self.bindingActionDeliversUserText(action) || action.hasPrefix("text:"))
        {
            NSSound.beep()
            return false
        }
        guard let surface else {
            return false
        }

        let accepted = action.withCString { cAction in
            ghostty_surface_binding_action(
                surface,
                cAction,
                UInt(action.lengthOfBytes(using: .utf8))
            )
        }

        // Mark the prompt answered only once libghostty has ACCEPTED a paste
        // that had something to deliver — marking on mere action recognition
        // cleared the prompt for an empty clipboard or a rejected binding,
        // dropping the row out of Needs Input with zero bytes sent (INT-819).
        // Ghostty's unsafe-paste confirmation resolves asynchronously inside
        // libghostty with no callback out to us, so a paste the user cancels at
        // that sheet still marks answered; the next real prompt re-raises it.
        observeBindingAction(action, accepted: accepted, hasContent: Self.pasteActionHasContent(action))

        return accepted
    }

    func observeBindingAction(_ action: String, accepted: Bool, hasContent: Bool) {
        guard accepted, Self.bindingActionDeliversUserText(action) else { return }
        inputState.disableSubmittedSSHCommandCapture()
        if hasContent { markNeedsAttentionPromptAnswered() }
    }

    @discardableResult
    func writeFromChrome(_ text: String) -> Bool {
        guard sendText(text) else { return false }
        window?.makeFirstResponder(self)
        return true
    }

    @discardableResult
    func sendText(_ text: String) -> Bool {
        guard !inputState.surfaceInputDiscarded else {
            NSSound.beep()
            return false
        }
        guard let surface, !text.isEmpty else {
            return false
        }

        inputState.disableSubmittedSSHCommandCapture()

        // The other non-`keyDown` way user text reaches the agent: a text drop
        // (`performDragOperation` → `insertText`), dictation / the character
        // viewer (`insertText` outside any keyDown cycle), and chrome-driven
        // sends (path bar, palette, remote handoff) via `writeFromChrome`. All
        // of them answer a pending prompt just as typing would.
        markNeedsAttentionPromptAnswered()

        let shouldRefreshShellActivity =
            isShellPane
            && text.contains(where: { $0 == "\n" || $0 == "\r" })
        prepareShellActivityCommandSubmit(
            shouldRefreshShellActivity: shouldRefreshShellActivity
        )

        text.withCString { cText in
            ghostty_surface_text(
                surface,
                cText,
                UInt(text.lengthOfBytes(using: .utf8))
            )
        }

        if shouldRefreshShellActivity {
            runtime.scheduleShellActivityRefreshAfterCommandSubmit(for: paneID, in: sessionStore)
        }
        return true
    }

    func syncPreedit(clearIfNeeded: Bool = true) {
        guard let surface else {
            return
        }

        if inputState.markedText.length > 0 {
            let text = inputState.markedText.string
            text.withCString { cText in
                ghostty_surface_preedit(
                    surface,
                    cText,
                    UInt(text.lengthOfBytes(using: .utf8))
                )
            }
        } else if clearIfNeeded {
            ghostty_surface_preedit(surface, nil, 0)
        }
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

        // INT-632: only the left button ever opens a link, so only the left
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

        // INT-632: continuous injection while captured + ⌘ held keeps
        // libghostty's over_link hover state fresh through cursor drift —
        // see `GhosttyInputMapper.mouseModifiers` for why one-shot isn't
        // enough and why the motion-report trade-off is accepted.
        //
        // INT-453: the capture state feeds `armLinkHover` (plain-hover link
        // detection, which the peek dwell needs, is safe only on an uncaptured
        // surface), so button-free motion reads it every event where the old
        // code short-circuited behind a ⌘ test. Plain DRAGS must skip the read
        // entirely: `mouse_captured` takes libghostty's renderer mutex, the
        // render thread holds that mutex through selection redraws, and one
        // extra acquire per drag-motion event beachballed live text selection
        // (smoke round 2) — a held button already disables `armLinkHover`, so
        // the read buys nothing there. ⌘-drags keep it for the INT-632 bypass.
        // The read-then-push pair is not atomic against the IO thread flipping
        // mouse mode, so one motion event can straddle the transition with a
        // stale decision — the same window the ⌘-shift bypass has always had.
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

    // INT-138: NO clamp. libghostty treats negative coordinates as the "cursor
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

    /// INT-632: `flagsChanged` events aren't mouse events — `locationInWindow`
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

    /// INT-607 (mouse-move selection bug, unresolved by PR #292) diagnostic —
    /// rides the existing `AWESOMUX_TERMINAL_DIAGNOSTICS` toggle
    /// (`script/build_and_run.sh --terminal-diagnostics`) rather than a
    /// one-off env var, so it's on-demand and doesn't need its own cleanup
    /// pass. `NSEvent.pressedMouseButtons` is logged on every call site so a
    /// live capture can show whether AppKit is dispatching `mouseDragged` while
    /// no button is actually held.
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
