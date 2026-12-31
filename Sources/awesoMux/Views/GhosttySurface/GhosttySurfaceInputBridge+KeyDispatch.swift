import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import GhosttyKit

extension GhosttySurfaceNSView {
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
        let isCommandSubmit =
            action == GHOSTTY_ACTION_PRESS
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
        let handled: Bool
        if let printable = text, let firstByte = printable.utf8.first, firstByte >= 0x20 {
            handled = printable.withCString { cText in
                keyEvent.text = cText
                return ghostty_surface_key(surface, keyEvent)
            }
        } else {
            handled = ghostty_surface_key(surface, keyEvent)
        }
        if handled {
            observeSubmittedSSHCommandInput(
                action: action, event: event, text: text,
                submission: SubmissionContext(
                    isCommandSubmit: isCommandSubmit,
                    submittedAtObservedShellPrompt: submittedAtObservedShellPrompt,
                    submittedFromLocalShell: submittedFromLocalShell))
        }
        scheduleShellActivityRefreshIfCommandSubmitted(
            handled: handled,
            shouldRefreshShellActivity: shouldRefreshShellActivity
        )
        return handled
    }

    private struct SubmissionContext {
        let isCommandSubmit: Bool
        let submittedAtObservedShellPrompt: Bool
        let submittedFromLocalShell: Bool
    }

    /// Best-effort safety/presentation signal: printable input, Backspace, and
    /// Ctrl-C line resets are observed. Navigation, completion, history, paste,
    /// and unmodeled editing disable capture until Ctrl-C or typing on a fresh
    /// line; Enter re-arms capture but does not reconstruct ignored input.
    /// Terminal modes and custom `stty` bindings are not modeled.
    /// The declared `PaneExecutionPlan` remains the authority
    /// for remote work.
    private func observeSubmittedSSHCommandInput(
        action: ghostty_input_action_e, event: NSEvent, text: String?, submission: SubmissionContext
    ) {
        if action == GHOSTTY_ACTION_REPEAT {
            if !Self.applySubmittedSSHCommandLineControl(event, to: inputState) {
                inputState.disableSubmittedSSHCommandCapture()
            }
            return
        }
        guard action == GHOSTTY_ACTION_PRESS else { return }

        if submission.isCommandSubmit {
            let command = inputState.submittedSSHCommandBuffer
            inputState.resetSubmittedSSHCommandCapture()
            if !command.isEmpty || submission.submittedFromLocalShell {
                recordSubmittedCommand(
                    command,
                    submittedAtObservedShellPrompt: submission.submittedAtObservedShellPrompt,
                    submittedFromLocalShell: submission.submittedFromLocalShell
                )
            }
            return
        }

        captureSSHCommandText(event: event, text: text)
    }

    private func captureSSHCommandText(event: NSEvent, text: String?) {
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
        !pane.isBrowser && sessionStore.session(id: sessionID)?.layout.pane(id: paneID)?.agentKind == .shell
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
            shouldRefreshShellActivity
        else {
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
            let scalar = characters.unicodeScalars.first
        {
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
            let scalar = characters.unicodeScalars.first
        else {
            return 0
        }

        return scalar.value
    }
}
