import AwesoMuxBridgeProtocol
import Foundation

public struct DaemonRecoveryHandle: Sendable {
    public let sessionID: TerminalSession.ID
    public let paneID: TerminalPane.ID
    fileprivate let previousSelection: TerminalSession.ID?
    fileprivate let createdGroupID: SessionGroup.ID?
    fileprivate let token: UUID
}

extension SessionStore {
    public func recentlyClosedWorkspace(
        containing terminalSessionID: TerminalSessionID
    ) -> RecentlyClosedWorkspace? {
        if let transient = lastClosedTransient,
            transient.layout.contains(where: { $0.terminalSessionID == terminalSessionID })
        {
            return transient
        }
        return recentlyClosed.first {
            $0.layout.contains { $0.terminalSessionID == terminalSessionID }
        }
    }

    @discardableResult
    public func recoverDaemon(
        id: TerminalSessionID,
        metadata: DaemonRecoveryMetadata,
        cwd: String?
    ) -> DaemonRecoveryHandle? {
        let previousSelection = selectedSessionID
        let previousGroupIDs = Set(mutableGroups.map(\.id))
        guard
            let sessionID = DaemonRecoveryReducer.recover(
                .init(id: id, metadata: metadata, cwd: cwd), into: &mutableGroups
            ),
            let groupIndex = mutableGroups.firstIndex(where: { group in
                group.sessions.contains { $0.id == sessionID }
            }),
            let paneID = mutableGroups[groupIndex].sessions.first(where: { $0.id == sessionID })?
                .activePaneID
        else { return nil }
        commit(WorkspaceMutationEffect(needsFullRebuild: true, selection: .set(sessionID)))
        let token = UUID()
        daemonRecoveryTokens[sessionID] = token
        let groupID = mutableGroups[groupIndex].id
        return DaemonRecoveryHandle(
            sessionID: sessionID, paneID: paneID, previousSelection: previousSelection,
            createdGroupID: previousGroupIDs.contains(groupID) ? nil : groupID, token: token
        )
    }

    public func drainRecentlyClosed(containing terminalSessionID: TerminalSessionID) {
        if lastClosedTransient?.layout.contains(where: {
            $0.terminalSessionID == terminalSessionID
        }) == true {
            lastClosedTransient = nil
        }
        recentlyClosed.removeAll {
            $0.layout.contains { $0.terminalSessionID == terminalSessionID }
        }
    }

    public func provisionallyRestore(
        _ entry: RecentlyClosedWorkspace,
        daemonID: TerminalSessionID
    ) -> DaemonRecoveryHandle? {
        guard entry.layout.contains(where: { $0.terminalSessionID == daemonID }) else { return nil }
        let previousSelection = selectedSessionID
        let previousGroupIDs = Set(mutableGroups.map(\.id))
        var candidateGroups = mutableGroups
        var candidateRecentlyClosed = recentlyClosed
        var candidateLastClosedTransient = lastClosedTransient
        guard
            let sessionID = RecentlyClosedWorkspaceReducer.provisionallyReopen(
                entry: entry,
                in: &candidateGroups,
                recentlyClosed: &candidateRecentlyClosed,
                lastClosedTransient: &candidateLastClosedTransient,
                now: Date()
            ),
            let groupIndex = candidateGroups.firstIndex(where: { group in
                group.sessions.contains { $0.id == sessionID }
            }),
            let sessionIndex = candidateGroups[groupIndex].sessions.firstIndex(where: {
                $0.id == sessionID
            }),
            let pane = candidateGroups[groupIndex].sessions[sessionIndex].panes.first(where: {
                $0.terminalSessionID == daemonID
            })
        else { return nil }
        candidateGroups[groupIndex].sessions[sessionIndex].layout = candidateGroups[groupIndex]
            .sessions[sessionIndex]
            .layout.mappingPanes { restoredPane in
                var restoredPane = restoredPane
                restoredPane.terminalBackendMetadata = TerminalBackendMetadata(
                    rawValue: "amx:v1:existing-only"
                )
                return restoredPane
            }
        mutableGroups = candidateGroups
        recentlyClosed = candidateRecentlyClosed
        lastClosedTransient = candidateLastClosedTransient
        commit(WorkspaceMutationEffect(needsFullRebuild: true, selection: .set(sessionID)))
        let token = UUID()
        daemonRecoveryTokens[sessionID] = token
        return DaemonRecoveryHandle(
            sessionID: sessionID, paneID: pane.id, previousSelection: previousSelection,
            createdGroupID: previousGroupIDs.contains(candidateGroups[groupIndex].id)
                ? nil : candidateGroups[groupIndex].id,
            token: token
        )
    }

    @discardableResult
    public func completeDaemonRecovery(_ handle: DaemonRecoveryHandle) -> Bool {
        guard daemonRecoveryTokens[handle.sessionID] == handle.token else { return false }
        daemonRecoveryTokens[handle.sessionID] = nil
        return true
    }

    public func rollbackDaemonRecovery(_ handle: DaemonRecoveryHandle) {
        guard daemonRecoveryTokens[handle.sessionID] == handle.token else { return }
        daemonRecoveryTokens[handle.sessionID] = nil
        let currentSelection = selectedSessionID
        for groupIndex in mutableGroups.indices {
            mutableGroups[groupIndex].sessions.removeAll { $0.id == handle.sessionID }
        }
        if let createdGroupID = handle.createdGroupID {
            mutableGroups.removeAll { $0.id == createdGroupID && $0.sessions.isEmpty }
        }
        let remainingSessionIDs = Set(mutableGroups.flatMap { $0.sessions.map(\.id) })
        let selection =
            currentSelection.flatMap { current in
                current != handle.sessionID && remainingSessionIDs.contains(current) ? current : nil
            } ?? handle.previousSelection.flatMap { previous in
                remainingSessionIDs.contains(previous) ? previous : nil
            } ?? mutableGroups.first?.sessions.first?.id
        commit(
            WorkspaceMutationEffect(
                needsFullRebuild: true, selection: .set(selection)
            )
        )
    }

    @discardableResult
    public func applyAgentRuntimeEvent(
        _ event: AgentRuntimeEvent,
        to sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        terminalIsFocused: Bool = false
    ) -> Bool {
        let now = Date()
        let previousIdentityEpoch = runtimeEventReducer.stateByPaneID[paneID]?.identityEpoch
        guard let position = position(for: sessionID),
            let decision = runtimeEventReducer.decision(
                for: event,
                currentSession: session(id: sessionID),
                paneID: paneID,
                terminalIsFocused: terminalIsFocused,
                now: now
            )
        else {
            return false
        }
        // A replacement conversation must not inherit the old unanswered turn.
        if previousIdentityEpoch != runtimeEventReducer.stateByPaneID[paneID]?.identityEpoch {
            clearUnansweredTurn(paneIDs: [paneID])
        }
        // Rides the reducer's accepted stream, so it inherits the dedupe,
        // staleness, and cross-provider guards. Called before the pane update
        // because an idle prompt usually changes NOTHING about the pane — it
        // re-asserts the `.waiting` a Stop already set — so `didMutate` is false
        // and the unread commit is skipped.
        updateUnansweredTurn(paneID: paneID, event: event)
        // Two commits are intentional: unread must land before a nested
        // openDocumentPane full rebuild (so rebuild sees the tree's new badges),
        // and risk reclassify must run after titles/document side effects even
        // when that rebuild was a no-op dedupe (composition rule: multi-commit OK).
        if decision.appliesPaneUpdate {
            applyRuntimeUpdate(decision, paneID: paneID, position: position, now: now)
        }

        // Accepted runtime decisions can latch identity without changing pane
        // presentation. Maintain exact-target versions even without a journal.
        if let pane = session(id: sessionID)?.layout.pane(id: paneID) {
            reconcileLocalAPIAssignment(pane, workspaceID: sessionID)
        }

        applyRuntimeTitle(decision, paneID: paneID, position: position)

        switch decision.documentPaneAction {
        case .open(let url):
            // The event's pane is the document's terminal association — an
            // agent-opened document sends/stages back to the pane whose hook
            // opened it.
            guard openDocumentPane(fileURL: url, in: sessionID, associatedWith: paneID) != nil else {
                // A rejected open skips the final commit. The reducer may
                // still have changed which conversation owns the alert.
                recordLocalAPIAttentionChanges(at: now)
                return false
            }
        case nil:
            break
        }

        // Agent-touched paths share the same 20-slot recent-links ring
        // as pointer-hover links, so a burst of edits can evict hovered links.
        // Reusing the ring also shares the palette surface and Markdown open routing.
        switch decision.recentLinkAction {
        case .record(let value):
            if let session = PaneLayoutReducer.recordRecentTerminalLink(
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex],
                paneID: paneID,
                value: value
            ) {
                mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
            }
        case nil:
            break
        }
        commit(
            WorkspaceMutationEffect(riskSessionIDs: [sessionID]),
            now: now
        )
        return true
    }

    private func applyRuntimeUpdate(
        _ decision: AgentRuntimeEventReducer.Decision, paneID: TerminalPane.ID, position: SessionStoreIndex.Position, now: Date
    ) {
        // This is the highest-frequency call into the reducer — every agent
        // runtime event, including a same-state repeat Claude Code emits
        // continuously. Local copy + didMutate gate (see `applyPaneUpdate`)
        // so a same-state repeat skips both the `mutableGroups` write and the
        // unread commit, instead of firing a whole-store @Observable publish for
        // nothing.
        var session = mutableGroups[position.groupIndex].sessions[position.sessionIndex]
        let outcome = WorkspaceAttentionReducer.updatePane(
            &session,
            paneID: paneID,
            update: decision.update,
            now: now
        )
        if outcome.didMutate {
            mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
            commit(WorkspaceMutationEffect(unreadChange: outcome.unreadChange), now: now)
        }
    }

    private func applyRuntimeTitle(
        _ decision: AgentRuntimeEventReducer.Decision, paneID: TerminalPane.ID, position: SessionStoreIndex.Position
    ) {
        // A `.rename` event resolves to a pane-title action that the reducer
        // already gated through dedupe + staleness; apply it to the same pane.
        switch decision.paneTitleAction {
        case .rename(let title):
            if let session = PaneLayoutReducer.renamePane(
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex],
                paneID: paneID,
                title: title
            ) {
                mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
            }
        case .reset:
            if let session = PaneLayoutReducer.resetPaneTitle(
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex],
                paneID: paneID
            ) {
                mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
            }
        case nil:
            break
        }
    }

    public func updatePane(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        title: String? = nil,
        workingDirectory: String? = nil,
        progressReport: TerminalProgressReport? = nil,
        localShellOwnsTerminal: @autoclosure () -> Bool = false,
        now: Date = Date()
    ) {
        guard let position = position(for: sessionID) else {
            return
        }

        let oldSession = mutableGroups[position.groupIndex].sessions[position.sessionIndex]
        let wasRemote = oldSession.layout.pane(id: paneID)?.remotePresentationHost != nil
        guard
            let session = PaneLayoutReducer.updatePane(
                in: oldSession,
                paneID: paneID,
                title: title,
                workingDirectory: workingDirectory,
                progressReport: progressReport,
                localHostnames: localHostnames,
                localShellOwnsTerminal: localShellOwnsTerminal()
            )
        else {
            return
        }

        let isRemote = session.layout.pane(id: paneID)?.remotePresentationHost != nil

        // An agent spinner reports ~10 titles/sec. Publishing `groups` for one
        // is what costs ~100 ms of app-wide invalidation, so a
        // report that moved nothing but chrome text lands silently and notifies
        // the session's own live-title channel instead. Storage stays current
        // either way, so every reader that takes `title` off the struct is
        // unaffected — it simply stops being *re-run* by a spinner frame.
        //
        // Classified by comparing the pane the reducer produced against the one
        // it started from, not by which arguments were non-nil: `title:` alone
        // can move remote identity through `RemoteSessionDetector`, and the
        // reducer's own sanitisation decides what actually changed. The reducer
        // gates its own early-out on the same function, so the two cannot
        // disagree about what a durable field is.
        if paneChangeKind(in: oldSession, and: session, paneID: paneID) == .durable {
            // The box refresh rides `mutableGroups`' accessors — see
            // `refreshLiveTitleBoxes`. A publishing report moves a title too
            // (title + cwd in one report is an ordinary `cd` in a prompt hook),
            // and leaving the channel behind here would let it shadow the
            // struct forever.
            mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
        } else {
            // A report against an inactive, user-edited pane moves nothing but
            // `liveTerminalTitle`, which is runtime-only and rendered nowhere —
            // `resetPaneTitle` is its only reader. Storage still takes it, so
            // reset keeps working; the notification and the save do not, because
            // there is nothing to repaint and nothing new to persist.
            let displayedTitleMoved =
                session.title != oldSession.title
                || session.layout.pane(id: paneID)?.title != oldSession.layout.pane(id: paneID)?.title
            withSilentGroupMutation { $0[position.groupIndex].sessions[position.sessionIndex] = session }
            if displayedTitleMoved {
                tickLiveTitle(paneID: paneID, in: session, now: now)
                // Last, so a handler that snapshots the store sees the new title
                // and a fully caught-up live-title channel.
                onDisplayOnlyTitleWrite?()
            }
        }

        // Only on an actual transition. Emitting membership on every remote
        // title report (as this did) would commit — and therefore publish
        // `groups` via the lifted-list reconcile — for every spinner frame on
        // an SSH workspace, leaving remote panes paying the full cost. Both
        // `remotePaneIDs` edits are set insert/remove, so re-emitting an
        // unchanged membership was a no-op for the index.
        if isRemote != wasRemote {
            commit(WorkspaceMutationEffect(remotePaneMembership: [paneID: isRemote]))
        }
    }

    /// Lifts `PaneLayoutReducer.paneChangeKind` to the two sessions the facade
    /// has in hand. A missing pane reports `.durable`: the reducer only returns
    /// a session when the pane exists, so a nil here means an assumption broke
    /// and the safe answer is the old always-publish behaviour.
    private func paneChangeKind(
        in oldSession: TerminalSession,
        and newSession: TerminalSession,
        paneID: TerminalPane.ID
    ) -> PaneLayoutReducer.PaneChangeKind {
        guard let old = oldSession.layout.pane(id: paneID),
            let new = newSession.layout.pane(id: paneID)
        else {
            return .durable
        }
        return PaneLayoutReducer.paneChangeKind(from: old, to: new)
    }
}
