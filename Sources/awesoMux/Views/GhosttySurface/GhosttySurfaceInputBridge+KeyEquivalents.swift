import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import GhosttyKit

extension GhosttySurfaceNSView {
    override func keyUp(with event: NSEvent) {
        guard !inputState.surfaceInputDiscarded else { return }
        if deferKeyEventUntilSurfaceCreation(event) { return }
        guard
            Self.terminalKeyUpDispatchValidation(
                hasSurface: surface != nil,
                isFirstResponder: window?.firstResponder === self
            ),
            let surface
        else {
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

        guard
            let action = GhosttyInputMapper.flagsChangedAction(
                keyCode: event.keyCode,
                modifierFlags: event.modifierFlags
            )
        else {
            return
        }

        sendKeyEvent(action, event: event, surface: surface)

        // Covers the stationary-mouse cases that `sendMousePosition`'s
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
            let pos = currentMousePositionInView()
        {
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

        // ⌘ pressed while already resting on a link promotes the peek to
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
            NSApp.mainMenu?.performKeyEquivalent(with: event) == true
        {
            return true
        }

        if event.type == .keyDown, window?.firstResponder === self,
            consumeDiscardedSurfaceKeyEvent(event)
        {
            return true
        }

        guard event.type == .keyDown,
            window?.firstResponder === self,
            let surface
        else {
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
        guard
            let finalEvent = NSEvent.keyEvent(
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
            )
        else {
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
}
