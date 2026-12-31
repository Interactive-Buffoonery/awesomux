import AwesoMuxBridgeProtocol
import Foundation

extension AgentRuntimeEventReducer {
    func acceptsProvider(
        _ event: AgentRuntimeEvent, currentPane: TerminalPane, state: RuntimeEventState
    ) -> Bool {
        // Nested CLIs inherit AWESOMUX_AGENT_EVENT_FILE. Their SessionStart
        // can arrive while the foreground provider is still working. Only
        // accept a different provider over an established one on SessionStart
        // after a stop or end. A replacement may bring a new session ID.
        //
        // A kind inferred from scrollback can be wrong. Let a real session
        // start or prompt submission displace that guess unless an applied
        // event shows a live turn or mismatched IDs prove a foreign session.
        // Missing IDs prove nothing. A nested prompt must never steal the
        // pane and lock the real provider out of its own event stream.
        let incumbentShowsLiveTurn =
            state.hasAppliedEvent
            && !state.lifecycle.currentIsStopped
            && !state.lifecycle.isEnded
        // The ID check matters for `.promptSubmit`. For `.sessionStart`, a
        // stopped or ended session already permits a restart, and a latched
        // ID otherwise implies a live turn. Keep the check in case a latch
        // ever survives without an applied event.
        let boundaryProvesForeignSession =
            (event.phase == .sessionStart || event.phase == .promptSubmit)
            && idsProveAnotherSession(event.providerSessionID, latched: state.providerSessionID)
        if let eventKind = event.kind,
            currentPane.agentKind != .shell,
            currentPane.agentKind != eventKind,
            !(event.phase == .sessionStart && (state.lifecycle.isEnded || state.lifecycle.currentIsStopped)),
            currentPane.agentKindIsRuntimeEstablished
                || !(event.phase == .sessionStart || event.phase == .promptSubmit)
                || incumbentShowsLiveTurn
                || boundaryProvesForeignSession
        {
            return false
        }
        return !shouldDropGrokChildSessionEvent(event, state: state)
    }

    private func shouldDropGrokChildSessionEvent(
        _ event: AgentRuntimeEvent,
        state: RuntimeEventState
    ) -> Bool {
        guard event.source == .grok || event.source == .antigravity,
            let parentSessionID = state.providerSessionID,
            let eventSessionID = normalizedProviderSessionID(event.providerSessionID)
        else {
            return false
        }

        if event.phase == .sessionStart {
            if state.lifecycle.isEnded || state.lifecycle.currentIsStopped {
                return false
            }
        }

        return eventSessionID != parentSessionID
    }

    func endSession(
        _ event: AgentRuntimeEvent, currentPane: TerminalPane, now: Date, state: inout RuntimeEventState
    ) -> Decision? {
        // Identity, not lifecycle shape, decides whether an end belongs to
        // the session it would reset. Two rules, because they fail in
        // opposite directions:
        //
        // - Two ids that DISAGREE prove the end came from some other
        //   session — a buffered end from the pane's previous agent, or a
        //   nested same-kind child (`claude -p` inside a Bash tool call)
        //   exiting mid-turn. Drop it whatever the lifecycle says, including
        //   `.supersededStopped`: a stale end must not reset the live agent.
        // - An UNPROVEN end (either side missing an id) stays gated on
        //   superseded-but-not-stopped, i.e. a new session is latched AND
        //   working. Widening it to `.supersededStopped` too would break
        //   every provider that reports no id at all: for them the ordinary
        //   "second session in this pane quits" is unproven by
        //   construction, and refusing it strands the agent glyph forever.
        let latchedSessionID = normalizedProviderSessionID(state.providerSessionID)
        let eventSessionID = normalizedProviderSessionID(event.providerSessionID)
        let isProvablyThisSession =
            latchedSessionID != nil && latchedSessionID == eventSessionID
        let isProvablyAnotherSession =
            latchedSessionID != nil && eventSessionID != nil && !isProvablyThisSession
        let isUnprovenEndOverALiveSession =
            state.lifecycle.hasSupersededLifecycle
            && !state.lifecycle.currentIsStopped
            && !isProvablyThisSession
        if isProvablyAnotherSession || isUnprovenEndOverALiveSession {
            return nil
        }
        state.identityEpoch = UUID()
        state.statusObservedAt = now
        state.lifecycle = .ended
        state.suppressesHeuristicState =
            state.suppressesHeuristicState
            || event.source.hasTrustworthySessionRestartBoundary
        // The session this id identified is over. Holding it on the live
        // latch would let the next lifecycle — whose first event may carry
        // no id at all — report the previous session as its own. Keep the
        // exact identity separately so Open Agent Transcript can still
        // resolve that file after the pane becomes a shell. Keep the kind
        // even when no identity can be formed, so an OpenCode or Grok pane
        // still names itself after exit.
        let kind =
            currentPane.agentKind == .shell
            ? (event.source.inferredAgentKind ?? .shell)
            : currentPane.agentKind
        state.lastEndedAgentKind = kind == .shell ? nil : kind
        if let sessionID = state.providerSessionID {
            state.lastEndedTranscriptIdentity = AgentTranscriptIdentity(
                agentKind: kind,
                sessionID: sessionID
            )
        }
        state.providerSessionID = nil
        state.activeToolEventIDs.removeAll()
        state.pendingPermissionToolEventID = nil
        advanceTimestampWatermark(event.timestamp, now: now, into: &state)
        return Decision(
            update: WorkspaceAttentionReducer.SessionUpdate(
                agentKind: .shell,
                agentKindIsRuntimeEstablished: false,
                agentExecutionState: event.executionState ?? .idle,
                clearsAttention: true,
                // The agent that raised the prompt is gone, so nothing can
                // answer it anymore — this is a resolution, not an inference
                // from quiet output, and it clears a pending prompt the same
                // way it already clears the unread badge.
                attentionClearIsAuthoritative: true,
                clearsUnreadNotifications: true
            ))
    }

    func isTimely(_ event: AgentRuntimeEvent, state: RuntimeEventState) -> Bool {
        let restartsStoppedLifecycle =
            event.phase == .sessionStart && state.lifecycle.currentIsStopped
        let restartsEndedLifecycle =
            event.phase == .sessionStart && state.lifecycle.isEnded
        if let timestamp = event.timestamp,
            let lastTimestamp = state.lastAppliedTimestamp
        {
            // An ended lifecycle accepts a restart at the watermark (end and
            // restart can land in the same flush with equal timestamps), but a
            // strictly older replayed SessionStart must not revive the pane.
            if restartsEndedLifecycle {
                if timestamp < lastTimestamp {
                    return false
                }
            } else if !restartsStoppedLifecycle, timestamp <= lastTimestamp {
                return false
            }
        }
        return true
    }

    func documentOrTitleDecision(
        _ event: AgentRuntimeEvent, dedupeKey: String?, now: Date, state: inout RuntimeEventState
    ) -> Decision? {
        // A rename event is title-only: it carries a pane title, never agent
        // state. It has now cleared the same dedupe + staleness guards as a state
        // event. Record it (so a replay is deduped) and emit a pane-title action;
        // an absent title is malformed and dropped, an empty title resets.
        if event.phase == .rename {
            guard event.executionState == nil,
                event.attentionReason == nil,
                event.state == nil,
                let rawTitle = event.title
            else {
                return nil
            }
            recordApplied(
                dedupeKey: dedupeKey, timestamp: event.timestamp, now: now, into: &state
            )
            let action: PaneTitleAction =
                SessionStoreText.sanitizedTitle(rawTitle).isEmpty
                ? .reset
                : .rename(rawTitle)
            return Decision(
                update: WorkspaceAttentionReducer.SessionUpdate(),
                paneTitleAction: action
            )
        }

        if event.phase == .openDocument {
            guard !state.lifecycle.isEnded,
                event.executionState == nil,
                event.attentionReason == nil,
                event.state == nil,
                event.title == nil,
                let rawPath = event.documentPath,
                let documentPath = AgentRuntimeEvent.validatedDocumentPath(rawPath)
            else {
                return nil
            }
            recordApplied(
                dedupeKey: dedupeKey, timestamp: event.timestamp, now: now, into: &state
            )
            return Decision(
                update: WorkspaceAttentionReducer.SessionUpdate(),
                appliesPaneUpdate: false,
                documentPaneAction: .open(URL(fileURLWithPath: documentPath))
            )
        }
        return nil
    }

    func updateLifecycle(_ event: AgentRuntimeEvent, state: inout RuntimeEventState) {
        // A new session restarts the lifecycle, so drop the post-exit latch.
        if event.phase == .sessionStart {
            let wasSessionEnded = state.lifecycle.isEnded
            let wasLifecycleStopped = state.lifecycle.currentIsStopped
            state.lifecycle.start()
            state.suppressesHeuristicState = false
            if !state.hasAppliedEvent || wasSessionEnded || wasLifecycleStopped || state.isBetweenTurns {
                if !state.hasAppliedEvent || wasSessionEnded
                    || normalizedProviderSessionID(event.providerSessionID) != state.providerSessionID
                    || event.providerSessionID == nil
                {
                    state.identityEpoch = UUID()
                }
                state.activeToolEventIDs.removeAll()
                state.pendingPermissionToolEventID = nil
            }
            // Clear the previous ID before accepting a new one, even when
            // the replacement has no ID. This ID selects a transcript file
            // and a resume command.
            //
            // A same-kind start can come from a nested CLI mid-turn. Keep
            // the parent's ID then, but let a user restart (such as /clear)
            // replace it at a returned prompt even without a recorded exit.
            //
            // A superseded session killed mid-turn can still retain a stale
            // ID until the next clean lifecycle. The synthetic sessionEnd
            // from `AgentLivenessPolicy` has no ID to prove which agent died.
            if wasSessionEnded || wasLifecycleStopped || state.isBetweenTurns {
                state.providerSessionID = nil
                state.lastEndedTranscriptIdentity = nil
                state.lastEndedAgentKind = nil
            }
            if state.providerSessionID == nil,
                let providerSessionID = normalizedProviderSessionID(event.providerSessionID)
            {
                state.providerSessionID = providerSessionID
            }
        } else if event.phase == .stop {
            state.lifecycle.stop()
        } else if event.phase == .promptSubmit,
            state.providerSessionID == nil,
            let providerSessionID = normalizedProviderSessionID(event.providerSessionID)
        {
            state.lastEndedTranscriptIdentity = nil
            state.lastEndedAgentKind = nil
            state.providerSessionID = providerSessionID
        }
    }

    func updateTurn(_ event: AgentRuntimeEvent, state: inout RuntimeEventState) {
        if event.phase == .promptSubmit {
            // Starts left over from the previous turn can finish after this
            // prompt. They cannot resolve a permission request in the new turn.
            state.activeToolEventIDs.removeAll()
            state.pendingPermissionToolEventID = nil
        } else if event.phase == .toolStart,
            let eventID = normalizedEventID(event.eventID)
        {
            state.activeToolEventIDs.insert(eventID)
        }

        // Turn-boundary tracking for the trailing-`.toolEnd` suppression below.
        // Exhaustive on purpose: a phase added to `AgentRuntimePhase` later must
        // be a compile error here, not silently inherit "does not end a turn" —
        // that inheritance is the exact shape of the bug this flag fixes. The
        // `.stop`/`.sessionStart` arms duplicate a phase test from the lifecycle
        // chain above; keep the two in sync.
        switch event.phase {
        case .stop:
            state.isBetweenTurns = true
        case .notification:
            // Claude Code's idle-prompt Notification asserts `.waiting` and is
            // turn-end evidence of the same grade as a Stop; its other subtypes
            // (permission prompt, input required) are not.
            state.isBetweenTurns =
                state.isBetweenTurns || event.assertsWaitingExecutionState
        case .sessionStart, .promptSubmit, .toolStart:
            state.isBetweenTurns = false
        case .toolEnd, .sessionEnd, .rename, .openDocument, .permissionReplied, nil:
            break
        }
    }
}
