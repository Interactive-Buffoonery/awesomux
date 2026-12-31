import AwesoMuxBridgeProtocol
import Foundation

extension WorkspaceAttentionReducer {
    /// Refreshes `pane.lastAgentStateChangeAt` — the liveness heartbeat
    /// `isQuitRisk()` reads — and reports whether it mutated. `changed` covers
    /// the case where the caller just wrote a genuinely new state (always
    /// refresh); otherwise this is a same-state repeat ("still thinking"),
    /// which only refreshes once the stamp has gone stale past
    /// `agentActivityFreshnessCoarsening` — the same 10s grain
    /// `markAgentActivityObserved` uses, which the 60s staleness threshold
    /// already tolerates. Sub-window repeats mutate nothing, so they no
    /// longer publish the store. Shared by the execution-state and legacy
    /// agent-state branches below so this rule can't drift between them.
    private static func refreshHeartbeatIfDue(
        _ pane: inout TerminalPane,
        now: Date,
        changed: Bool
    ) -> Bool {
        guard
            changed
                || now.timeIntervalSince(pane.lastAgentStateChangeAt)
                    >= SessionStore.agentActivityFreshnessCoarsening
        else {
            return false
        }
        pane.lastAgentStateChangeAt = now
        return true
    }

    /// Applies a `SessionUpdate` to one pane (the agent fields) and the session
    /// (title / working directory). Agent state lives on the pane;
    /// the session derives its rollup. `paneID` is the pane the runtime event was
    /// keyed to, so split sessions no longer collapse to last-write-wins.
    ///
    /// Every assignment below is gated on the written value actually differing
    /// from the current one — NOT on `TerminalPane`'s `Equatable` conformance,
    /// which deliberately excludes runtime-only fields (`lastAgentStateChangeAt`
    /// included). Comparing whole panes would silently swallow a due heartbeat
    /// refresh (a `lastAgentStateChangeAt`-only change) and strand the freshness
    /// stamp forever.
    static func updatePane(
        _ session: inout TerminalSession,
        paneID: TerminalPane.ID,
        update: SessionUpdate,
        now: Date
    ) -> PaneUpdateOutcome {
        let oldUnreadCount = session.unreadNotificationCount
        var didMutate = false

        if let title = update.title {
            let title = SessionStoreText.sanitizedTitle(title)
            if !title.isEmpty, session.title != title || !session.isTitleUserEdited {
                session.title = title
                session.isTitleUserEdited = true
                didMutate = true
            }
        }

        if let workingDirectory = update.workingDirectory.flatMap({
            WorkingDirectoryValidator.validatedReportedDirectory($0)
        }), session.workingDirectory != workingDirectory {
            session.workingDirectory = workingDirectory
            didMutate = true
        }

        if var pane = session.layout.pane(id: paneID) {
            let kindChanged = applyAgentKind(update, to: &pane)
            let executionChanged = applyExecutionState(update, to: &pane, now: now)
            let attentionChanged = applyAttention(update, to: &pane)

            if kindChanged || executionChanged || attentionChanged {
                session.layout =
                    session.layout.replacingPane(id: paneID, with: .pane(pane))
                    ?? session.layout
                didMutate = true
            }
        }

        return PaneUpdateOutcome(
            unreadChange: unreadChange(from: oldUnreadCount, to: session.unreadNotificationCount),
            didMutate: didMutate
        )
    }

    private static func applyAgentKind(_ update: SessionUpdate, to pane: inout TerminalPane) -> Bool {
        var paneDidMutate = false
        if let agentKind = update.agentKind {
            let kindChanged = agentKind != pane.agentKind
            if kindChanged {
                pane.agentKind = agentKind
                paneDidMutate = true
            }
            // Kind provenance: a runtime event proves (or re-proves) the
            // kind no matter whether it changed it; a text-detected claim
            // downgrades provenance only when it actually overwrites the
            // kind — re-detecting the same kind from the viewport must not
            // clear proof established by live hooks.
            switch update.agentKindIsRuntimeEstablished {
            case .some(true):
                if !pane.agentKindIsRuntimeEstablished {
                    pane.agentKindIsRuntimeEstablished = true
                    paneDidMutate = true
                }
            case .some(false):
                if kindChanged, pane.agentKindIsRuntimeEstablished {
                    pane.agentKindIsRuntimeEstablished = false
                    paneDidMutate = true
                }
            case nil:
                break
            }
        }
        return paneDidMutate
    }

    private static func applyExecutionState(_ update: SessionUpdate, to pane: inout TerminalPane, now: Date) -> Bool {
        var paneDidMutate = false
        if let agentExecutionState = update.agentExecutionState {
            let changed = agentExecutionState != pane.agentExecutionState
            if changed {
                pane.agentExecutionState = agentExecutionState
            }
            if refreshHeartbeatIfDue(&pane, now: now, changed: changed) {
                paneDidMutate = true
            }
        }

        if let agentState = update.agentState {
            // `applyLegacyAgentState` touches EXACTLY these two fields — snapshot
            // and compare them rather than the whole pane (see the doc comment
            // above on why whole-pane equality is unsafe here).
            let beforeExecutionState = pane.agentExecutionState
            let beforeAttentionReason = pane.attentionReason
            pane.applyLegacyAgentState(
                agentState,
                clearsAttentionForExecutionState: update.clearsAttention,
                attentionClearIsAuthoritative: update.attentionClearIsAuthoritative
            )
            let stateChanged =
                pane.agentExecutionState != beforeExecutionState
                || pane.attentionReason != beforeAttentionReason
            if refreshHeartbeatIfDue(&pane, now: now, changed: stateChanged) {
                paneDidMutate = true
            }
        }
        return paneDidMutate
    }

    private static func applyAttention(_ update: SessionUpdate, to pane: inout TerminalPane) -> Bool {
        var paneDidMutate = false
        if let attentionReason = update.attentionReason {
            // No-downgrade rule lives on `TerminalPane` so the legacy
            // display-state path obeys it too. Retraction is
            // handled below and obeys the same priority principle: an
            // INFERRED clear cannot take back a reason that
            // `awaitsExplicitAnswer` — only an authoritative one can.
            if pane.applyAttentionReasonWithoutDowngrade(attentionReason) {
                paneDidMutate = true
            }
        } else if update.clearsAttention, let current = pane.attentionReason,
            update.attentionClearIsAuthoritative || !current.awaitsExplicitAnswer
        {
            // Most producers infer `clearsAttention` from the terminal going
            // quiet, which happens the instant a blocked agent stops
            // printing — so an unguarded retraction pulled a live prompt out
            // of the sidebar's Needs Input section about a second after it
            // lifted. The acknowledge sweeps (`acknowledgePane`,
            // `acknowledgeAllPanes`, `acknowledgeAllSessions`) and the
            // bridge's scoped `updatePermissionPromptAttention` assign `nil`
            // directly and never reach this branch.
            pane.attentionReason = nil
            paneDidMutate = true
        }

        if update.clearsUnreadNotifications {
            if pane.unreadNotificationCount != 0 {
                pane.unreadNotificationCount = 0
                paneDidMutate = true
            }
        } else if update.unreadNotificationDelta != 0 {
            let newCount = max(0, pane.unreadNotificationCount + update.unreadNotificationDelta)
            if newCount != pane.unreadNotificationCount {
                pane.unreadNotificationCount = newCount
                paneDidMutate = true
            }
        }
        return paneDidMutate
    }
}
