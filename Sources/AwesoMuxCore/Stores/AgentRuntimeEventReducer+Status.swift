import AwesoMuxBridgeProtocol
import Foundation

extension AgentRuntimeEventReducer {
    struct StatusContext {
        let currentPane: TerminalPane
        let terminalIsFocused: Bool
        let now: Date
        let dedupeKey: String?
    }

    func statusDecision(
        _ event: AgentRuntimeEvent, context: StatusContext, state: inout RuntimeEventState
    ) -> Decision {
        let currentPane = context.currentPane
        let now = context.now
        // Background tools and subagents can finish after Stop. A late
        // `toolEnd` (including `SubagentStop`) must not hide a receptive
        // pane's needs-input row and document send button.
        //
        // A background toolStart still asserts thinking (11 of 32 turn-ends
        // in a 4,588-event trace). The wire can't distinguish it from a real
        // continuation, where reporting waiting could allow input mid-render.
        let ignoresTrailingToolEnd = state.isBetweenTurns && event.phase == .toolEnd

        let eventExecutionState =
            state.lifecycle.isEnded || ignoresTrailingToolEnd
            ? nil
            : event.executionState ?? event.state?.executionState
        let (eventAttentionReason, effectiveAttentionReason) = attentionReasons(event, now: now, state: &state)
        // Legacy `state` was a full display-state replacement, so an execution
        // update clears prior attention. Modern `executionState` is independent
        // and must not erase an explicit attention reason.
        // An ignored event must not CLEAR attention either — its execution claim
        // is what a legacy full-`state` event would clear on, and that claim is
        // precisely what the suppression rejects.
        let clearsAttention =
            !ignoresTrailingToolEnd
            && event.attentionReason == nil
            && event.state?.executionState != nil
        let unreadDelta = unreadDelta(
            event, context: context, effectiveAttentionReason: effectiveAttentionReason, eventExecutionState: eventExecutionState
        )
        // A prompt submission is the agent's own confirmation that a reply
        // reached this pane — typed by the user or delivered out-of-band via
        // `amx send` — so it retires what the pane accumulated while the user
        // was away: the unread badge and any pending attention reason,
        // including one that `awaitsExplicitAnswer` (redirecting the agent
        // moots the raised question). OpenCode/Codex/Pi turn-ends rest on
        // quiet `.waiting` with no attention reason, so keystroke routing
        // cannot clear their badges through `.needsAttention`. This is the
        // event-path equivalent of
        // `markNeedsAttentionPromptAnswered`'s authoritative clear.
        let answersPendingNotifications =
            event.phase == .promptSubmit
            && (normalizedProviderSessionID(event.providerSessionID).map {
                $0 == state.providerSessionID
            } ?? true)
        let resolvesPendingPermissionPrompt = resolvePermissionPrompt(
            event, currentPane: currentPane, ignoresTrailingToolEnd: ignoresTrailingToolEnd,
            eventAttentionReason: eventAttentionReason, state: &state
        )
        let resolvedKind = resolvedAgentKind(event, currentPane: currentPane, state: state)
        recordStatus(
            event, context: context, state: &state, ignoresTrailingToolEnd: ignoresTrailingToolEnd,
            resolvesPendingPermissionPrompt: resolvesPendingPermissionPrompt
        )
        return Decision(
            update: WorkspaceAttentionReducer.SessionUpdate(
                agentKind: resolvedKind,
                // Any kind this stream emits is runtime-proven by definition,
                // whether it just claimed a shell pane or reclaimed one a
                // viewport scrape had mislabeled.
                agentKindIsRuntimeEstablished: resolvedKind != nil ? true : nil,
                agentExecutionState: eventExecutionState,
                attentionReason: effectiveAttentionReason,
                clearsAttention:
                    clearsAttention
                    || answersPendingNotifications
                    || resolvesPendingPermissionPrompt,
                attentionClearIsAuthoritative:
                    answersPendingNotifications
                    || resolvesPendingPermissionPrompt,
                clearsUnreadNotifications:
                    answersPendingNotifications
                    || resolvesPendingPermissionPrompt,
                unreadNotificationDelta: unreadDelta
            ),
            recentLinkAction: recentLinkAction(event, state: state))
    }

    private func recordStatus(
        _ event: AgentRuntimeEvent, context: StatusContext, state: inout RuntimeEventState,
        ignoresTrailingToolEnd: Bool, resolvesPendingPermissionPrompt: Bool
    ) {
        // An event that contributed NOTHING must not raise the staleness
        // watermark: hook events are appended by independent short-lived
        // processes that sample their own timestamps, so append order and
        // timestamp order can invert by microseconds. If an inert event advanced
        // the bar, the `.toolStart` that would have disarmed `isBetweenTurns`
        // could be dropped as stale — stranding the pane at `.waiting` for a
        // whole working turn, the one direction this must never fail in.
        //
        // This holds for EVERY suppressed `.toolEnd`, including one that still
        // delivered an attention reason or a touched path. The tradeoff is:
        //
        // - Holding it always (this) lets a suppressed event replay once the
        //   capacity-64 dedupe ring evicts its key, re-raising a prompt the user
        //   already resolved. Noisy, self-correcting, needs 64 intervening events.
        // - Advancing it for those events lets a `touchedPath` toolEnd — every
        //   background file write — stale-drop a `.toolStart` sampled microseconds
        //   earlier. `isBetweenTurns` then never clears, every later `.toolEnd`
        //   stays suppressed, and the pane reads `.waiting` for a whole working
        //   turn with the send bar armed into a live composer. Timestamp
        //   inversions were measured at 0.6% of real events.
        //
        // The second is the direction this gate exists to prevent, so it loses.
        let contributedNothing =
            ignoresTrailingToolEnd
            || (event.phase == .permissionReplied && !resolvesPendingPermissionPrompt)
        recordApplied(
            dedupeKey: context.dedupeKey,
            timestamp: contributedNothing ? nil : event.timestamp,
            now: context.now,
            into: &state
        )
        if !contributedNothing { state.statusObservedAt = context.now }
    }

    private func recentLinkAction(_ event: AgentRuntimeEvent, state: RuntimeEventState) -> RecentLinkAction? {
        // A Claude Code tool just wrote/edited a Markdown file.
        // Surfacing it here — on the post-guard main return, so it inherits the
        // dedupe/staleness/lifecycle drops above — records the untruncated path
        // into the pane's recent links even though the agent's own console
        // output hard-wrapped it beyond any link matcher's reach. Suppressed
        // once the lifecycle has ended so a straggling tool event from a quit
        // agent cannot seed the palette.
        !state.lifecycle.isEnded
            ? event.touchedPath.map { .record($0) }
            : nil
    }

    private func resolvedAgentKind(
        _ event: AgentRuntimeEvent, currentPane: TerminalPane, state: RuntimeEventState
    ) -> AgentKind? {
        let resolvedKind: AgentKind?
        if state.lifecycle.isEnded {
            // The agent has exited; don't let a late event re-infer its kind and
            // bring the glyph back. The kind stays whatever the reset left it.
            resolvedKind = nil
        } else if event.kind != nil {
            resolvedKind = event.kind
        } else if currentPane.agentKind == .shell {
            resolvedKind = event.source.inferredAgentKind
        } else {
            resolvedKind = nil
        }
        return resolvedKind
    }

    private func attentionReasons(
        _ event: AgentRuntimeEvent, now: Date, state: inout RuntimeEventState
    ) -> (reported: AttentionReason?, effective: AttentionReason?) {
        // Once the pane has seen a session-exit reset, suppress any straggling
        // execution/attention from a buffered turn-end Stop until the next
        // session starts.
        // `.processError` is reserved for the internal sibling-pane-exit path
        // (WorkspaceAttentionReducer.recordPaneExitError), which co-fires a
        // specific VoiceOver announcement that the workspace attention tracker
        // then dedups against. An event-file writer claiming it would
        // get its only announcement silently suppressed, so normalize it to
        // `.unknown` — behaviorally identical everywhere else (badge, restore).
        // An explicit attention reason survives the trailing-`.toolEnd`
        // suppression: no bundled provider puts one on a `.toolEnd` today, but the
        // event file is a documented protocol and the bridge forwards the pairing
        // unchanged, so dropping it would silently swallow a real blocking prompt.
        // Only the event's claim about *execution* is unreliable here.
        let rawAttentionReason =
            state.lifecycle.isEnded
            ? nil
            : event.attentionReason ?? event.state?.attentionReason
        let eventAttentionReason =
            rawAttentionReason == .processError
            ? .unknown
            : rawAttentionReason
        let effectiveAttentionReason: AttentionReason?
        if eventAttentionReason == .permissionPrompt,
            let attemptAt = state.lastPermissionAnswerAttemptAt,
            now >= attemptAt,
            now.timeIntervalSince(attemptAt) <= Self.permissionAnswerAttemptFreshnessWindow
        {
            // The user already answered in the TUI before this hook landed.
            effectiveAttentionReason = nil
        } else {
            effectiveAttentionReason = eventAttentionReason
        }
        if eventAttentionReason == .permissionPrompt {
            state.lastPermissionAnswerAttemptAt = nil
            state.pendingPermissionToolEventID = normalizedEventID(event.eventID).flatMap {
                state.activeToolEventIDs.contains($0) ? $0 : nil
            }
        }
        return (eventAttentionReason, effectiveAttentionReason)
    }

    private func unreadDelta(
        _ event: AgentRuntimeEvent, context: StatusContext,
        effectiveAttentionReason: AttentionReason?, eventExecutionState: AgentExecutionState?
    ) -> Int {
        // A fresh attention episode is either entering attention from none, or
        // a priority UPGRADE of a pending reason (.bell → .permissionPrompt):
        // the more urgent block deserves its own unread bump + banner even
        // though the pane was already loud. Same/lower-priority
        // repeats stay silent.
        let enteringNeedsAttention: Bool
        if let effectiveAttentionReason {
            if let currentReason = context.currentPane.attentionReason {
                enteringNeedsAttention = effectiveAttentionReason.priority > currentReason.priority
            } else {
                enteringNeedsAttention = true
            }
        } else {
            enteringNeedsAttention = false
        }
        // A normal turn-end Stop is not an attention overlay:
        // it rests directly on .waiting so the sidebar shows the blue pause.
        // It is still an unread-worthy event when it happens outside the focused
        // terminal, so background completions keep producing badges/banners
        // without borrowing the peach `!` reserved for blocking decisions.
        let enteringUnseenTurnCompletion =
            event.phase == .stop
            && eventExecutionState == .waiting
            && effectiveAttentionReason == nil
        let unreadDelta =
            !context.terminalIsFocused
                && (enteringNeedsAttention || enteringUnseenTurnCompletion) ? 1 : 0
        return unreadDelta
    }

    private func resolvePermissionPrompt(
        _ event: AgentRuntimeEvent, currentPane: TerminalPane, ignoresTrailingToolEnd: Bool,
        eventAttentionReason: AttentionReason?, state: inout RuntimeEventState
    ) -> Bool {
        // A permission reply directly proves that the gate resolved. For
        // providers without that event, a later plain tool start is equivalent
        // proof. Codex reports its start before PermissionRequest, so its end is
        // authoritative only when all three hooks share the same tool id and
        // the turn has not ended. An event that carries its own attention reason
        // is a new blocking claim, not a retraction. Tool phases resolve only
        // `.permissionPrompt`: `.userInputRequired` can still be live while
        // background tools run. OpenCode also uses its explicit reply event
        // for resolved forms, so that event may retract either prompt kind.
        //
        // Provider session IDs reject identifiable child sessions. Tool ids
        // distinguish concurrent work inside the same provider session.
        let eventMatchesProviderSession =
            !idsProveAnotherSession(event.providerSessionID, latched: state.providerSessionID)
        let eventToolID = normalizedEventID(event.eventID)
        let endsPromptedTool =
            event.phase == .toolEnd
            && !ignoresTrailingToolEnd
            && (eventToolID.map {
                $0 == state.pendingPermissionToolEventID
                    && state.activeToolEventIDs.contains($0)
            } ?? false)
        let resolvesPendingPermissionPrompt =
            (currentPane.attentionReason == .permissionPrompt
                || (currentPane.attentionReason == .userInputRequired
                    && event.source == .openCode && event.phase == .permissionReplied))
            && eventMatchesProviderSession
            && (event.phase == .permissionReplied
                || (event.phase == .toolStart && eventAttentionReason == nil)
                || (endsPromptedTool && eventAttentionReason == nil))
        if resolvesPendingPermissionPrompt {
            state.lastPermissionAnswerAttemptAt = nil
            state.pendingPermissionToolEventID = nil
        }
        if event.phase == .toolEnd, let eventToolID {
            state.activeToolEventIDs.remove(eventToolID)
        }
        return resolvesPendingPermissionPrompt
    }
}
