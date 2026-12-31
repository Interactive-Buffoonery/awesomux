import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import GhosttyKit
import OSLog

extension GhosttySurfaceNSView {
    static let visibleTextChangeThrottle: TimeInterval = 0.5

    func sampleAgentStateFromVisibleText() {
        guard surface != nil, windowIsVisible else { return }
        let now = CACurrentMediaTime()
        guard now - terminalEventState.lastAgentDetectionSample >= Self.visibleTextChangeThrottle else {
            return
        }

        terminalEventState.lastAgentDetectionSample = now
        let visibleText = visibleTerminalText()
        // A browser has no agent to detect, but VoiceOver still follows its text.
        guard !pane.isBrowser else {
            if let visibleText, visibleText != terminalEventState.lastAccessibilityReportedVisibleText {
                accessibilityViewportChanged(to: visibleText)
            }
            return
        }
        let sshCommand = unmanagedSSHForeground(now: now)
        let liveKindForGate = sessionStore.session(id: sessionID)?.layout.pane(id: paneID)?.agentKind ?? .shell
        // Current controls must never come from user-scrollable history.
        let agentText = liveKindForGate == .codex || sshCommand != nil ? terminalText(relativeTo: GHOSTTY_POINT_ACTIVE) : visibleText
        guard visibleText != nil || agentText != nil else { return }
        // Pending questions need identity retries even without a text repaint.
        let foregroundIncarnation =
            agentText != nil
                && (agentText != terminalEventState.lastDetectedVisibleText || liveKindForGate != terminalEventState.lastDetectedAgentKind
                    || terminalEventState.codexQuestion != nil)
            ? codexQuestionForegroundIncarnation() : terminalEventState.lastDetectedForegroundIncarnation
        let evaluationPending =
            agentText.map {
                terminalEventState.hasUnevaluatedVisibleText(
                    $0, liveAgentKind: liveKindForGate, foregroundIncarnation: foregroundIncarnation)
            } ?? false
        guard
            (visibleText != nil && visibleText != terminalEventState.lastAccessibilityReportedVisibleText)
                || (agentText != nil && agentText != terminalEventState.lastObservedAgentText)
                || evaluationPending
        else { return }
        let foregroundCommand: String?
        if let sshCommand {
            foregroundCommand = sshCommand
        } else if agentText != nil, liveKindForGate == .codex {
            foregroundCommand =
                sessionStore.session(id: sessionID)?.layout.pane(id: paneID)?.freshRemoteForegroundComm()
                ?? documentNudgeForegroundComm()
        } else {
            foregroundCommand = nil
        }
        applyVisibleAgentSample(
            visibleText, agentText: agentText, now: now, liveAgentKind: liveKindForGate,
            foreground: .init(command: foregroundCommand, incarnation: foregroundIncarnation))
    }

    struct AgentForegroundSample {
        let command: String?
        let incarnation: AgentForegroundIncarnation?
    }

    func applyVisibleAgentSample(
        _ visibleText: String?, agentText: String?, now: TimeInterval, liveAgentKind: AgentKind,
        foreground: AgentForegroundSample
    ) {
        let foregroundCommand = foreground.command
        let foregroundIncarnation = foreground.incarnation
        guard sessionStore.session(id: sessionID)?.layout.pane(id: paneID) != nil else { return }
        let visibleTextChanged = visibleText != nil && visibleText != terminalEventState.lastAccessibilityReportedVisibleText
        let agentTextChanged = agentText != nil && agentText != terminalEventState.lastObservedAgentText
        // Accessibility follows the viewport the user is reading, independently of active Codex controls.
        if visibleTextChanged, let visibleText {
            accessibilityViewportChanged(to: visibleText)
            detectPullRequestLinks(in: visibleText)
        }
        guard let agentText else { return }
        if let question = terminalEventState.codexQuestion,
            let current = foregroundIncarnation, let previous = question.incarnation,
            current != previous
        {
            terminalEventState.codexQuestion = nil
            terminalEventState.lastDetectedVisibleText = ""
        }
        guard
            visibleTextChanged || agentTextChanged
                || terminalEventState.hasUnevaluatedVisibleText(
                    agentText, liveAgentKind: liveAgentKind, foregroundIncarnation: foregroundIncarnation)
        else {
            return
        }

        if agentTextChanged {
            terminalEventState.lastObservedAgentText = agentText
        }

        terminalEventState.hasObservedAgentActivity =
            terminalEventState.hasObservedAgentActivity
            || terminalEventState.agentOutputDetector.observesAgentContext(in: agentText)

        // Agent text changed: the underlying process is producing output.
        // Mark this as agent activity even if no state transition follows,
        // so a long-running `.thinking` task keeps its quit-risk freshness.
        // Conversely, when the process exits and text stops changing, no
        // marks happen and the staleness threshold catches the dead state.
        if agentTextChanged, terminalEventState.hasObservedAgentActivity {
            sessionStore.markAgentActivityObserved(id: sessionID, paneID: paneID)
        }

        detectVisibleAgentOutput(
            agentText, now: now, liveAgentKind: liveAgentKind, foregroundCommand: foregroundCommand,
            foregroundIncarnation: foregroundIncarnation)
    }

    func detectVisibleAgentOutput(
        _ agentText: String, now: TimeInterval, liveAgentKind: AgentKind, foregroundCommand: String?,
        foregroundIncarnation: AgentForegroundIncarnation?
    ) {
        if let foregroundCommand, ShellRecognition.normalizedCommandName(foregroundCommand) == "ssh",
            terminalEventState.sshForegroundObservation != nil
        {
            guard let command = unmanagedSSHForeground(now: now) else { return }
            if let controls = UnmanagedSSHAgentIdentity.detectedControls(inActiveText: agentText) {
                applyUnmanagedSSHControls(controls, text: agentText, command: command, now: now)
                return
            }
        }

        // The stored kind and observed-context latch can outlive Codex. Only
        // its current foreground process may lend context to bannerless output.
        if liveAgentKind == .codex {
            guard AgentProcessRecognition.agentKind(forCommand: foregroundCommand) == .codex
            else { return }
        }

        guard
            terminalEventState.consumeVisibleTextForDetection(
                agentText, now: now, liveAgentKind: liveAgentKind, foregroundIncarnation: foregroundIncarnation)
        else { return }

        let detection = terminalEventState.agentOutputDetector.detectedOutput(
            in: agentText,
            assumingAgentContext: terminalEventState.hasObservedAgentActivity,
            liveAgentKind: liveAgentKind
        )
        if detection?.isLiveCodexQuestion != true {
            updateCodexQuestion(detection, foregroundIncarnation: foregroundIncarnation)
        }
        // Register the episode after applying it so later samples can suppress duplicate unread.
        defer {
            if detection?.isLiveCodexQuestion == true {
                updateCodexQuestion(detection, foregroundIncarnation: foregroundIncarnation)
            }
        }
        let cue =
            detection?.isLiveCodexQuestion != true
                && (detection?.state == .needsAttention || terminalEventState.lastAcceptedAttentionCue != nil)
            ? terminalEventState.agentOutputDetector.attentionCue(
                in: agentText, liveAgentKind: liveAgentKind, inferredAgentKind: detection?.agentKind) : nil
        applyVisibleTextAgentOutput(detection, attentionCue: cue, now: now)
    }

    func applyVisibleTextAgentOutput(_ detection: AgentOutputDetection?, attentionCue: String?, now: TimeInterval) {
        let attentionCue = detection?.isLiveCodexQuestion == true ? nil : attentionCue
        if attentionCue == nil {
            terminalEventState.lastAcceptedAttentionCue = nil
        }
        guard let detection else { return }
        terminalEventState.hasObservedAgentActivity = true
        if shouldSuppressVisibleTextState(detection.state, now: now) {
            return
        }
        applyDetectedAgentOutput(detection, attentionCue: detection.state == .needsAttention ? attentionCue : nil)
    }

    func liveAgentHooksDelivered(for liveAgentKind: AgentKind) -> Bool {
        guard liveAgentKind.requiresDeliveredHooksForAuthority else { return true }
        guard let delivered = terminalEventState.codexHooksDelivered,
            delivered.pane == PaneStoreWriteKey(sessionID: sessionID, paneID: paneID)
        else { return false }
        guard let current = documentNudgeForegroundGeneration() else {
            // An unavailable sample cannot prove the hooked process is still in front.
            return false
        }
        return delivered.incarnation == current
    }

    func shouldSuppressVisibleTextState(_ detectedState: AgentState, now: TimeInterval) -> Bool {
        terminalEventState.visibleTextAgentStateReducer.shouldSuppressVisibleTextState(
            detectedState: detectedState,
            now: now,
            lastRuntimeEventAppliedAt: terminalEventState.lastRuntimeEventAppliedAt,
            lastRuntimeAttentionEventAppliedAt: terminalEventState.lastRuntimeAttentionEventAppliedAt,
            liveDisplayState: Self.visibleTextSuppressionLiveState(
                in: sessionStore.session(id: sessionID),
                paneID: paneID
            )
        )
    }

    /// The live display state visible-text suppression compares against: THIS
    /// pane's own state, never the session's loudest-pane fold. A sibling pane
    /// already needing attention must not mask this pane detecting its own
    /// `.needsAttention`.
    static func visibleTextSuppressionLiveState(
        in session: TerminalSession?,
        paneID: TerminalPane.ID
    ) -> AgentState? {
        session?.layout.pane(id: paneID)?.agentState
    }

    func visibleTerminalText() -> String? {
        terminalText(relativeTo: GHOSTTY_POINT_VIEWPORT)
    }

    private func terminalText(relativeTo tag: ghostty_point_tag_e) -> String? {
        guard let surface else {
            return nil
        }

        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(
                tag: tag,
                coord: GHOSTTY_POINT_COORD_TOP_LEFT,
                x: 0,
                y: 0
            ),
            bottom_right: ghostty_point_s(
                tag: tag,
                coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT,
                x: 0,
                y: 0
            ),
            rectangle: false
        )
        return readTerminalText(surface: surface, selection: selection)
    }

    private func unmanagedSSHForeground(now: TimeInterval) -> String? {
        guard let observation = terminalEventState.sshForegroundObservation,
            observation.pane == PaneStoreWriteKey(sessionID: sessionID, paneID: paneID),
            (0..<1).contains(now - observation.sampledAt),
            let pane = sessionStore.session(id: sessionID)?.layout.pane(id: paneID),
            pane.executionPlan == .local,
            !pane.agentKindIsRuntimeEstablished,
            pane.freshRemoteForegroundComm() == nil
        else { return nil }
        return observation.command
    }

    private func applyUnmanagedSSHControls(
        _ controls: (kind: AgentKind, state: AgentState?), text: String, command: String, now: TimeInterval
    ) {
        guard
            terminalEventState.consumeVisibleTextForDetection(
                text, now: now, liveAgentKind: controls.kind)
        else { return }
        terminalEventState.hasObservedAgentActivity = true
        _ = sessionStore.applyUnmanagedSSHAgentIdentity(
            id: sessionID, paneID: paneID, agentKind: controls.kind, foregroundCommand: command)
        // The local shell stays busy for the entire SSH connection. Only the
        // remote controls can show a turn boundary. Preserve attention and unread.
        guard let state = controls.state,
            let pane = sessionStore.session(id: sessionID)?.layout.pane(id: paneID),
            pane.agentKind == controls.kind, pane.agentExecutionState != state.executionState,
            pane.agentExecutionState != .error,
            !shouldSuppressVisibleTextState(state, now: now)
        else { return }
        if sessionStore.applyDetectedAgentState(
            id: sessionID, paneID: paneID, detectedState: state, clearsAttention: false),
            pane.attentionReason == nil
        {
            announce(
                terminalEventState.visibleTextAgentStateReducer.announcementIntent(
                    priorDisplayState: pane.agentState, newDisplayState: state))
        }
    }

    private func readTerminalText(surface: ghostty_surface_t, selection: ghostty_selection_s) -> String? {
        var text = ghostty_text_s()
        guard ghostty_surface_read_text(surface, selection, &text) else {
            return nil
        }
        // ghostty_surface_read_text hands back C-owned text; release it with
        // Ghostty's matching free API after a successful read.
        defer { ghostty_surface_free_text(surface, &text) }

        return String(cString: text.text)
    }
}
