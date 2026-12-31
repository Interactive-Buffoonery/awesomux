import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import GhosttyKit
import OSLog

extension GhosttySurfaceNSView {
    func applyDetectedAgentState(_ detectedState: AgentState) {
        applyDetectedAgentOutput(AgentOutputDetection(state: detectedState))
    }

    func applyDetectedAgentOutput(_ detection: AgentOutputDetection, attentionCue: String? = nil) {
        if let attentionCue, terminalEventState.lastAcceptedAttentionCue == attentionCue { return }
        // Drop late detector ticks that arrive after the session has been
        // closed/removed from the store. Without this guard, the announcement
        // posts even though the store mutation would no-op below — speaking a
        // transition that didn't actually happen.
        guard let liveSession = sessionStore.session(id: sessionID), liveSession.layout.pane(id: paneID) != nil else {
            return
        }
        // Grok's Settings opt-in gates both installed hooks and text identity;
        // when off, a detected `grok` session must not adopt the Grok kind.
        // Strip only the kind here so non-Grok state cues keep flowing.
        var detection = detection
        if detection.agentKind == .grok, !grokIconEnabled {
            detection.agentKind = nil
        }
        if detection.agentKind == .openCode,
            !enabledAgentRuntimeFileDropSources.contains(.openCode)
        {
            detection.agentKind = nil
        }
        let livePane = liveSession.layout.pane(id: paneID)
        let liveAgentKind = livePane?.agentKind ?? .shell
        let liveDisplayState = livePane?.agentState ?? .idle
        let liveExecutionState = livePane?.agentExecutionState ?? .idle
        let hooksDelivered = liveAgentHooksDelivered(for: liveAgentKind)
        let decision = terminalEventState.visibleTextAgentStateReducer.visibleTextDecision(
            detectedState: detection.state,
            detectedAgentKind: detection.agentKind,
            detectedKindIsAuthoritative: detection.agentKindIsAuthoritative,
            isLiveCodexQuestion: detection.isLiveCodexQuestion,
            liveAgentKind: liveAgentKind,
            liveAgentHooksDelivered: hooksDelivered,
            liveExecutionState: liveExecutionState,
            liveDisplayState: liveDisplayState,
            liveAttentionReason: livePane?.attentionReason,
            terminalIsActiveForAttention: sessionIsSelectedInKeyWindow || terminalIsFocused
        )
        if detection.state == .needsAttention, liveDisplayState == .needsAttention,
            let attentionCue,
            livePane?.terminalSessionID == pane.terminalSessionID,
            livePane?.executionPlan == pane.executionPlan,
            terminalEventState.visibleTextAgentStateReducer.canObserveAttentionCue(
                liveAgentKind: liveAgentKind, liveAgentHooksDelivered: hooksDelivered)
        {
            // A bell may already represent attention; seeing its prompt still establishes the cue episode.
            terminalEventState.lastAcceptedAttentionCue = attentionCue
        }
        guard decision.shouldApply else {
            return
        }

        applyVisibleDecision(decision, detection: detection, livePane: livePane, hooksDelivered: hooksDelivered, attentionCue: attentionCue)
    }
    private func applyVisibleDecision(
        _ decision: VisibleTextAgentStateReducer.Decision, detection: AgentOutputDetection, livePane: TerminalPane?, hooksDelivered: Bool,
        attentionCue: String?
    ) {
        let liveAgentKind = livePane?.agentKind ?? .shell
        let liveDisplayState = livePane?.agentState ?? .idle
        let liveExecutionState = livePane?.agentExecutionState ?? .idle

        // Identity-only waiting can clear sticky thinking only when the shell
        // is quiet. Mid-turn inference may drop live cues while tools are still
        // about to run; this includes Codex panes without delivered hooks.
        var applyState = decision.shouldApplyState ? detection.state : nil
        if applyState == .waiting,
            liveAgentKind.usesIdentityWaitingToClearThinking || !hooksDelivered,
            liveExecutionState == .thinking || liveDisplayState == .thinking,
            livePane?.shellActivity == .busy
        {
            applyState = nil
            if decision.agentKind == nil {
                return
            }
        }

        // Stale-error cleanup is independent of the agent-state mutation: an
        // ended pane that suppresses the heuristic update must still drop
        // lingering error paint when the visible text moves past the error.
        if decision.shouldClearStaleError {
            clearStaleErrorState()
        }

        let repeatsObservedQuestion =
            detection.isLiveCodexQuestion
            && terminalEventState.codexQuestion?.pane == PaneStoreWriteKey(sessionID: sessionID, paneID: paneID)
        let applied = sessionStore.applyDetectedAgentState(
            id: sessionID,
            paneID: paneID,
            detectedState: applyState,
            agentKind: decision.agentKind,
            agentKindIsAuthoritative: detection.agentKindIsAuthoritative,
            isLiveCodexQuestion: applyState == .needsAttention && detection.isLiveCodexQuestion,
            clearsAttention: applyState != nil ? decision.clearsAttention : false,
            clearsUnreadNotifications: applyState != nil ? decision.clearsUnreadNotifications : false,
            unreadNotificationDelta: applyState != nil && !repeatsObservedQuestion ? decision.unreadNotificationDelta : 0
        )
        guard applied else { return }
        if applyState == .needsAttention, let attentionCue {
            terminalEventState.lastAcceptedAttentionCue = attentionCue
        }

        if applyState != nil || decision.agentKind != nil {
            announce(decision.announcementIntent)
        }
    }

    func announce(_ intent: AgentStateAnnouncementIntent) {
        switch intent {
        case .errorEntered:
            TerminalAccessibilityAnnouncer.announceErrorEntered()
        case .errorCleared:
            TerminalAccessibilityAnnouncer.announceErrorCleared()
        case .errorClearedAndWaiting:
            TerminalAccessibilityAnnouncer.announceErrorClearedAndWaitingForInput(
                sessionTitle: liveSessionTitle(),
                paneDescriptor: livePaneDescriptorForAnnouncement()
            )
        case .waitingEntered:
            TerminalAccessibilityAnnouncer.announceWaitingForInput(
                sessionTitle: liveSessionTitle(),
                paneDescriptor: livePaneDescriptorForAnnouncement()
            )
        case .none:
            break
        }
    }

    private func liveSessionTitle() -> String {
        sessionStore.session(id: sessionID)?.title ?? ""
    }

    private func livePaneDescriptorForAnnouncement() -> String? {
        TerminalAccessibilityAnnouncer.paneDescriptor(for: paneID, in: sessionStore.session(id: sessionID))
    }

    func applyAgentRuntimeEvent(_ event: AgentRuntimeEvent) {
        guard !pane.isBrowser, AgentRuntimeConsent(enabledFileDropSources: enabledAgentRuntimeFileDropSources).allows(event) else {
            return
        }

        // `.rename` events flow through the same `sessionStore.applyAgentRuntimeEvent`
        // path as state events now — the reducer resolves them to a pane-title
        // action AFTER the (eventID, timestamp) dedupe + staleness guards, so a
        // replayed/out-of-order rename can't overwrite a newer title. The title-only
        // contract and nil-title-drop live in the reducer.

        // Capture the pre-apply state so we can fire VoiceOver announcements
        // that match the detector-driven path. Read THIS pane's state, not the
        // session-level loudest-pane fold: the event mutates one pane, so a
        // sibling pane holding a louder state would otherwise mask this pane's
        // error transition and the announcement (and `clearStaleErrorState`)
        // would never fire.
        let priorPane = sessionStore.session(id: sessionID)?.layout.pane(id: paneID)
        let priorState = priorPane?.agentState
        let applied = sessionStore.applyAgentRuntimeEvent(
            event,
            to: sessionID,
            paneID: paneID,
            terminalIsFocused: terminalIsFocused
        )
        guard applied else { return }
        let updatedPane = sessionStore.session(id: sessionID)?.layout.pane(id: paneID)
        invalidateObservedCodexQuestion(
            in: sessionStore, at: PaneStoreWriteKey(sessionID: sessionID, paneID: paneID),
            previousAttentionReason: priorPane?.attentionReason, sessionEnded: event.phase == .sessionEnd)

        recordRuntimeActivity(event)

        // Mirror the detector-path accessibility announcements for error
        // transitions so VoiceOver users hear the same signal regardless
        // of which channel produced the state change. The needsAttention
        // path owns its own announcement (see applyDetectedAgentState).
        let newState = updatedPane?.agentState
        // Trusted-generation stamp for the document-nudge prompt gate: this is the
        // ONLY path that may set
        // `terminalEventState.verifiedWaitingForegroundIncarnation`, and only for an event that
        // ITSELF asserts `.waiting` (`assertsWaitingExecutionState`) — not
        // merely because the pane's resulting display state happens to
        // already read `.waiting`. Without the assertion check, ANY accepted
        // event on an already-`.waiting` pane (a title-only `.rename`, a
        // tool-lifecycle event, a same-state repeat) would re-sample and
        // re-stamp trust for whatever process is CURRENTLY foreground — even
        // though that event proved nothing about it, reopening exactly the
        // relaunch spoof window this gate exists to close.
        //
        // A hook moving the pane away from `.waiting` clears the stamp, so a
        // later detector-only re-affirmation of `.waiting` can't inherit
        // stale trust. Anything else (an accepted, non-asserting event while
        // the pane is still legitimately `.waiting`) leaves the existing
        // trusted generation untouched — `verdict` re-checks it against the
        // CURRENT foreground process at click time regardless.
        if event.assertsWaitingExecutionState, newState == .waiting {
            terminalEventState.verifiedWaitingForegroundIncarnation = documentNudgeForegroundGeneration()
        } else if newState != .waiting {
            terminalEventState.verifiedWaitingForegroundIncarnation = nil
        }
        let announcementIntent = terminalEventState.visibleTextAgentStateReducer.announcementIntent(
            priorDisplayState: priorState,
            newDisplayState: newState
        )
        if announcementIntent.clearsStaleError {
            clearStaleErrorState()
        }
        announce(announcementIntent)
    }

    private func recordRuntimeActivity(_ event: AgentRuntimeEvent) {

        // Session end returns the pane to plain shell, so drop the agent-
        // context latch too: with it armed, an ordinary shell command's
        // nonzero exit would flow through stateForCommandFinished(agentWasActive:
        // true) and paint agent done/error chrome on a pane that no longer
        // hosts an agent. Leftover on-screen agent markers can
        // legitimately re-arm the latch via observesAgentContext; that is the
        // visible-text heuristic's own scope, not suppressed here.
        if event.phase == .sessionEnd {
            terminalEventState.hasObservedAgentActivity = false
            terminalEventState.codexHooksDelivered = nil
            terminalEventState.codexQuestion = nil
        } else if event.source == .codex, event.phase != .rename,
            let incarnation = documentNudgeForegroundGeneration()
        {
            terminalEventState.codexHooksDelivered = (
                PaneStoreWriteKey(sessionID: sessionID, paneID: paneID), incarnation
            )
        }

        // Only state-bearing events suppress the visible-text detector,
        // and only after the store actually accepted the event — a
        // rejected dedupe/stale event shouldn't mute the fallback.
        let suppressionDecision =
            terminalEventState.visibleTextAgentStateReducer
            .runtimeEventSuppressionDecision(
                state: event.state,
                executionState: event.executionState,
                attentionReason: event.attentionReason
            )
        if suppressionDecision.shouldRecordStateEvent {
            let appliedAt = CACurrentMediaTime()
            terminalEventState.lastRuntimeEventAppliedAt = appliedAt
            if suppressionDecision.shouldRecordAttentionEvent {
                terminalEventState.lastRuntimeAttentionEventAppliedAt = appliedAt
            }
        }
    }

    func invalidateObservedCodexQuestion(
        in store: SessionStore, at key: PaneStoreWriteKey, previousAttentionReason: AttentionReason?, sessionEnded: Bool = false
    ) {
        guard sessionStore === store,
            key == PaneStoreWriteKey(sessionID: sessionID, paneID: paneID),
            terminalEventState.codexQuestion?.pane == key,
            let livePane = store.session(id: key.sessionID)?.layout.pane(id: key.paneID),
            sessionEnded || previousAttentionReason != livePane.attentionReason
        else { return }
        if sessionEnded { terminalEventState.codexQuestion = nil }
        terminalEventState.lastDetectedAgentKind = nil
    }

    func codexQuestionForegroundIncarnation() -> AgentForegroundIncarnation? {
        guard let pane = sessionStore.session(id: sessionID)?.layout.pane(id: paneID),
            pane.agentKind == .codex, pane.executionPlan == .local, pane.freshRemoteForegroundComm() == nil,
            AgentProcessRecognition.agentKind(forCommand: documentNudgeForegroundComm()) == .codex
        else { return nil }
        return documentNudgeForegroundGeneration()
    }

    func updateCodexQuestion(_ detection: AgentOutputDetection?, foregroundIncarnation: AgentForegroundIncarnation?) {
        let key = PaneStoreWriteKey(sessionID: sessionID, paneID: paneID)
        guard sessionStore.session(id: sessionID)?.layout.pane(id: paneID)?.agentKind == .codex else {
            terminalEventState.codexQuestion = nil
            return
        }
        if let question = terminalEventState.codexQuestion,
            question.pane != key
                || (foregroundIncarnation != nil && question.incarnation != nil
                    && question.incarnation != foregroundIncarnation)
        {
            terminalEventState.codexQuestion = nil
        }
        if detection?.isLiveCodexQuestion == true {
            if terminalEventState.codexQuestion == nil || foregroundIncarnation != nil {
                terminalEventState.codexQuestion = (key, foregroundIncarnation)
            }
        } else if detection?.codexUI == .composer, let foregroundIncarnation,
            terminalEventState.codexQuestion?.incarnation == foregroundIncarnation
        {
            _ = sessionStore.resolveObservedCodexQuestion(id: sessionID, paneID: paneID)
            terminalEventState.codexQuestion = nil
        }
    }

    func markNeedsAttentionPromptAnswered() {
        if sessionStore.selectedSessionID == sessionID {
            PullRequestTerminalActivity.noteInput(in: sessionID)
        }
        runtime.cancelCommandRetry(toPane: paneID)
        if runtime.restartedSessionNotices[paneID]?.kind == .freshShell {
            runtime.clearSessionRestartNotice(for: paneID, afterLayout: true)
        }
        guard let pane = sessionStore.session(id: sessionID)?.layout.pane(id: paneID) else {
            terminalEventState.codexQuestion = nil
            return
        }
        if pane.agentKind == .codex,
            let question = terminalEventState.codexQuestion,
            question.pane == PaneStoreWriteKey(sessionID: sessionID, paneID: paneID)
        {
            // Editing/navigation is not an answer; only the same process's positive normal UI resolves this question.
            if let previous = question.incarnation, let current = codexQuestionForegroundIncarnation(), current != previous {
                terminalEventState.codexQuestion = nil
            } else {
                return
            }
        }
        terminalEventState.codexQuestion = nil
        sessionStore.markNeedsAttentionPromptAnswered(id: sessionID, paneID: paneID)
    }

}
