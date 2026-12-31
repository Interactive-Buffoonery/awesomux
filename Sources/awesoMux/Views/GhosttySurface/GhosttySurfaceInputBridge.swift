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
            // instantly clearing a notification the user hadn't read yet.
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

    func consumeDiscardedSurfaceKeyEvent(_ event: NSEvent) -> Bool {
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
    func deferKeyEventUntilSurfaceCreation(_ event: NSEvent) -> Bool {
        guard surface == nil,
            lifecycleState.pendingSurfaceCreationWorkItem != nil || lifecycleState.bridgePreflightTask != nil,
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
            event.keyCode == 0x35 || event.charactersIgnoringModifiers == "\u{1b}"
        {
            endSearch()
            return
        }

        markNeedsAttentionPromptAnswered()

        let action = event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS
        inputState.keyTextAccumulator = []
        defer { inputState.keyTextAccumulator = nil }

        let translationEvent = translatedKeyEvent(event, surface: surface)
        let markedTextBefore = hasMarkedText()
        guard interpretKeyDown(translationEvent, markedTextBefore: markedTextBefore) else { return }
        dispatchInterpretedKey(
            action, event: event, surface: surface, translationEvent: translationEvent, markedTextBefore: markedTextBefore)
    }

    private func translatedKeyEvent(_ event: NSEvent, surface: ghostty_surface_t) -> NSEvent {
        let translatedModifierFlags = GhosttyInputMapper.modifierFlags(
            original: event.modifierFlags,
            translatedGhosttyMods: ghostty_surface_key_translation_mods(
                surface,
                GhosttyInputMapper.modifiers(event.modifierFlags)
            )
        )
        let translationEvent: NSEvent =
            if translatedModifierFlags == event.modifierFlags {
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
        return translationEvent
    }

    private func interpretKeyDown(_ translationEvent: NSEvent, markedTextBefore: Bool) -> Bool {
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
            return false
        }

        syncPreedit(clearIfNeeded: markedTextBefore)
        return true
    }

    private func dispatchInterpretedKey(
        _ action: ghostty_input_action_e, event: NSEvent, surface: ghostty_surface_t,
        translationEvent: NSEvent, markedTextBefore: Bool
    ) {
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

        dispatchAccumulatedText(action, event: event, surface: surface, translationEvent: translationEvent, composing: composing)
    }

    private func dispatchAccumulatedText(
        _ action: ghostty_input_action_e, event: NSEvent, surface: ghostty_surface_t,
        translationEvent: NSEvent, composing: Bool
    ) {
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
}
