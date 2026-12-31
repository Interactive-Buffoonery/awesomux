import AwesoMuxBridgeProtocol
import AwesoMuxLocalAPI
import Foundation
import Observation

extension SessionStore {
    func reconcileActionableAgentPaneIDs() {
        let current = AgentActivityRoster.actionablePaneIDs(sessions: mutableGroups.flatMap(\.sessions))
        let membership = Set(current)
        var next = actionableAgentPaneIDs.filter { membership.contains($0) }
        let retained = Set(next)
        next.append(contentsOf: current.filter { !retained.contains($0) })
        if next != actionableAgentPaneIDs { actionableAgentPaneIDs = next }
    }

    /// Notification-only acknowledgment. Explicit requests remain owned by their provider.
    public func markPaneSeen(sessionID: TerminalSession.ID, paneID: UUID) {
        guard let owningSessionID = sessionIDContainingPane(paneID) else { return }
        recordOutputNotificationSeen(sessionID: owningSessionID, paneIDs: [paneID])
        guard let position = position(for: owningSessionID),
            let pane = mutableGroups[position.groupIndex].sessions[position.sessionIndex].layout.pane(id: paneID),
            pane.canMarkSeen || unansweredTurns[paneID] != nil
        else { return }
        if selectedSessionID == owningSessionID,
            mutableGroups[position.groupIndex].sessions[position.sessionIndex].activePaneID == paneID
        {
            acknowledgementCoordinator.cancel()
        }
        if attentionStickySessionID == owningSessionID { attentionStickySessionID = nil }
        clearUnansweredTurn(paneIDs: [paneID])
        let change = WorkspaceAttentionReducer.markPaneSeen(
            &mutableGroups[position.groupIndex].sessions[position.sessionIndex], paneID: paneID
        )
        commit(WorkspaceMutationEffect(unreadChange: change))
    }

    /// Dismiss a nonblocking reminder, never an explicit request or a provider permission.
    public func dismissAgentAttentionReminder(paneID: UUID) {
        guard let sessionID = sessionIDContainingPane(paneID), let position = position(for: sessionID),
            let pane = mutableGroups[position.groupIndex].sessions[position.sessionIndex].layout.pane(id: paneID),
            pane.attentionReason?.awaitsExplicitAnswer != true
        else { return }
        if selectedSessionID == sessionID,
            mutableGroups[position.groupIndex].sessions[position.sessionIndex].activePaneID == paneID
        {
            acknowledgementCoordinator.cancel()
        }
        if attentionStickySessionID == sessionID { attentionStickySessionID = nil }
        let change = WorkspaceAttentionReducer.acknowledgePane(
            &mutableGroups[position.groupIndex].sessions[position.sessionIndex], paneID: paneID
        )
        clearUnansweredTurn(paneIDs: [paneID])
        commit(WorkspaceMutationEffect(unreadChange: change))
    }

    public func canMarkWorkspaceSeen(id: TerminalSession.ID) -> Bool {
        guard let session = session(id: id) else { return false }
        return session.panes.contains { $0.canMarkSeen || unansweredTurns[$0.id] != nil }
    }

    public func markWorkspaceSeen(id: TerminalSession.ID) {
        guard let position = position(for: id) else { return }
        let session = mutableGroups[position.groupIndex].sessions[position.sessionIndex]
        recordOutputNotificationSeen(sessionID: id, paneIDs: Set(session.panes.map(\.id)))
        let panes = session.panes.filter { $0.canMarkSeen || unansweredTurns[$0.id] != nil }
        guard !panes.isEmpty else { return }
        if selectedSessionID == id { acknowledgementCoordinator.cancel() }
        if attentionStickySessionID == id { attentionStickySessionID = nil }
        clearUnansweredTurn(paneIDs: panes.map(\.id))
        for pane in panes {
            _ = WorkspaceAttentionReducer.markPaneSeen(
                &mutableGroups[position.groupIndex].sessions[position.sessionIndex], paneID: pane.id
            )
        }
        commit(
            WorkspaceMutationEffect(
                unreadChange: WorkspaceAttentionReducer.UnreadChange(
                    oldCount: session.unreadNotificationCount,
                    newCount: mutableGroups[position.groupIndex].sessions[position.sessionIndex].unreadNotificationCount
                )))
    }

    /// Records or retracts a pane's unanswered-turn mark from a runtime event
    /// the reducer already accepted, and reconciles when membership moved.
    ///
    /// Claude retraction is deliberately narrow. `.promptSubmit` means a prompt
    /// was actually submitted into this pane — the one phase that proves the turn
    /// got answered, whether the user typed it or `amx send` injected it. Tool
    /// phases are excluded for Claude on purpose: subagent tool calls inherit the pane's
    /// event file, and `AgentRuntimeEventReducer` measured a background
    /// `.toolStart` landing after turn-end at 11 of 32 turn-ends in a real trace.
    /// Clearing on those would drop the row out of Needs Attention a third of the
    /// time while the agent is still genuinely waiting.
    func updateUnansweredTurn(paneID: TerminalPane.ID, event: AgentRuntimeEvent) {
        let before = unansweredTurns
        let lifecycleEnded = runtimeEventReducer.stateByPaneID[paneID]?.lifecycle.isEnded == true
        switch event.phase {
        case .notification where event.assertsWaitingExecutionState && !lifecycleEnded:
            // Claude Code's delayed idle prompt reports an unanswered turn.
            unansweredTurns[paneID] = event.providerSessionID
        case .stop where event.source == .codex && event.assertsWaitingExecutionState && !lifecycleEnded:
            // Codex has no delayed idle prompt, so its completed turn is the signal.
            unansweredTurns[paneID] = event.providerSessionID
        case .toolStart where event.source == .codex:
            // Codex can continue after Stop without a new prompt; follow its working state.
            guard retracts(event, markedFor: paneID) else { return }
            unansweredTurns.removeValue(forKey: paneID)
        case .promptSubmit, .sessionEnd:
            guard retracts(event, markedFor: paneID) else { return }
            unansweredTurns.removeValue(forKey: paneID)
        default:
            return
        }
        guard unansweredTurns.keys != before.keys else { return }
        reconcileLiftedSessionIDs()
    }

    /// Whether an end-of-conversation event belongs to the session that actually
    /// went unanswered.
    ///
    /// Conservative in the direction that matters. Only a PROVEN mismatch — both
    /// sides carrying an id, and disagreeing — refuses to retract, because that
    /// is the one shape a nested child produces. An absent id on either side
    /// retracts as before: providers that report no id at all would otherwise
    /// strand every row they ever lift, which is a worse failure than the
    /// narrow one this guards.
    private func retracts(_ event: AgentRuntimeEvent, markedFor paneID: TerminalPane.ID) -> Bool {
        guard let marked = unansweredTurns[paneID] ?? nil,
            let reported = event.providerSessionID
        else {
            return true
        }
        return marked.caseInsensitiveCompare(reported) == .orderedSame
    }

    /// Drops a pane's unanswered mark and reconciles. Used by the acknowledge
    /// paths, so ⌘⇧K silences a lifted row the same way it silences an attention
    /// reason — otherwise the one escape hatch the section documents would not
    /// reach rows lifted by this signal.
    func clearUnansweredTurn(paneIDs: some Sequence<TerminalPane.ID>) {
        let before = unansweredTurns.count
        for paneID in paneIDs {
            unansweredTurns.removeValue(forKey: paneID)
        }
        guard unansweredTurns.count != before else { return }
        reconcileLiftedSessionIDs()
    }

    /// Sole writer of `liftedSessionIDs`. Every input the lift predicate reads
    /// has a call site that covers it — `commit(_:now:)` for `mutableGroups`,
    /// `refreshAttentionSticky()` for the sticky, and `pinnedSessionIDs`'
    /// observer for pins — but that is coverage per kind of input, not an
    /// invocation count: a selection-changing `commit` reconciles twice (once
    /// from `commit`, once via the sticky refresh the selection cascade reaches).
    /// Keep it cheap and idempotent rather than trying to make it run exactly
    /// once; `commit`'s own call is load-bearing for commits that re-set the
    /// same selection, where the setter cascade never fires.
    ///
    /// Order is the whole point. IDs already listed keep their slots, so a
    /// workspace whose unread goes 1 → 2 does not jump the queue and a new
    /// arrival can never insert above a row the user is about to click.
    /// Newcomers append in group order, which keeps a batch deterministic.
    func reconcileLiftedSessionIDs() {
        guard needsInputSectionEnabled else {
            if !liftedSessionIDs.isEmpty {
                liftedSessionIDs = []
            }
            return
        }
        let pinned = Set(pinnedSessionIDs)
        let sticky = attentionStickySessionID
        // Hoisted: the property builds a fresh `Set` on every read, and this
        // loop runs once per session on a path that fires on every commit.
        let unanswered = unansweredTurnPaneIDs
        var arrivals: [TerminalSession.ID] = []
        var arrivalSet: Set<TerminalSession.ID> = []
        for group in mutableGroups {
            for session in group.sessions
            where !pinned.contains(session.id)
                && SidebarAttentionProjection.isLifted(
                    session,
                    stickySessionID: sticky,
                    unansweredTurnPaneIDs: unanswered
                )
            {
                arrivals.append(session.id)
                arrivalSet.insert(session.id)
            }
        }
        // Drops IDs that were acknowledged, closed, or pinned; the filter also
        // preserves the surviving IDs' relative order for free.
        var next = liftedSessionIDs.filter { arrivalSet.contains($0) }
        let held = Set(next)
        next.append(contentsOf: arrivals.lazy.filter { !held.contains($0) })
        // @Observable publishes on every set, and this runs on every commit.
        guard next != liftedSessionIDs else { return }
        liftedSessionIDs = next
    }

    /// Legacy active-pane acknowledgment used by selection dwell.
    /// Explicit notification-only controls use markPaneSeen/markWorkspaceSeen instead.
    /// Passive dwell preserves both the sticky location and unanswered-turn reminders.
    /// Clear All Notifications remains the deliberate all-workspace dismissal.
    public func acknowledgeSession(
        id: TerminalSession.ID,
        releasesAttentionSticky: Bool = true,
        answersUnansweredTurn: Bool = true
    ) {
        guard let position = position(for: id) else { return }
        if id == selectedSessionID {
            acknowledgementCoordinator.cancel()
        }
        if releasesAttentionSticky, attentionStickySessionID == id {
            attentionStickySessionID = nil
        }
        let activePaneID = mutableGroups[position.groupIndex]
            .sessions[position.sessionIndex].activePaneID
        let change = WorkspaceAttentionReducer.acknowledgePane(
            &mutableGroups[position.groupIndex].sessions[position.sessionIndex],
            paneID: activePaneID
        )
        // Reading a finished turn is not answering it. The dwell guard checks
        // `attentionReason`, but an idle prompt deliberately sets none, so this
        // independent signal needs its own guard. `idle_prompt` fires at most
        // once per turn: a passive clear would retire it permanently.
        // Pane navigation does not call this API; arrival is not an answer.
        if answersUnansweredTurn {
            clearUnansweredTurn(paneIDs: [activePaneID])
        }
        commit(WorkspaceMutationEffect(unreadChange: change))
    }

    /// Legacy deliberate attention dismissal for every pane in one workspace.
    /// The notification-only ⌘⇧K action uses `markWorkspaceSeen` instead.
    /// Distinct from `acknowledgeSession` (active pane only) and
    /// `acknowledgeAllSessions` (every workspace).
    public func acknowledgeAllPanes(in id: TerminalSession.ID) {
        guard let position = position(for: id) else { return }
        if id == selectedSessionID {
            acknowledgementCoordinator.cancel()
        }
        if attentionStickySessionID == id {
            attentionStickySessionID = nil
        }
        let change = WorkspaceAttentionReducer.acknowledgeAllPanes(
            in: &mutableGroups[position.groupIndex].sessions[position.sessionIndex]
        )
        clearUnansweredTurn(
            paneIDs: mutableGroups[position.groupIndex].sessions[position.sessionIndex].panes.map(\.id)
        )
        commit(WorkspaceMutationEffect(unreadChange: change))
    }

    public func acknowledgeAllSessions() {
        acknowledgementCoordinator.cancel()
        attentionStickySessionID = nil
        // The widest acknowledge sweep has to reach the widest silence. The
        // full rebuild below only prunes marks whose pane is GONE, so without
        // this every live marked pane stays lifted after "acknowledge
        // everything" — the one action that promises an empty section.
        unansweredTurns.removeAll()
        WorkspaceAttentionReducer.acknowledgeAllSessions(in: &mutableGroups)
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
    }
}
