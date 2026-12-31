import AwesoMuxBridgeProtocol
import Foundation

extension SessionStore {
    /// Marks an answered prompt as thinking again, on the given pane.
    ///
    /// Active agent panes record a short-lived permission-answer attempt so an
    /// input delivered just before its hook cannot leave a stale badge. Visible
    /// state changes only when the pane is currently `.needsAttention`: it moves
    /// to `.thinking` and clears attention. Any terminal input clears the pane's
    /// unread badge because the user is actively responding in that pane.
    /// `paneID` defaults to the session's active pane.
    public func markNeedsAttentionPromptAnswered(
        id: TerminalSession.ID,
        paneID: TerminalPane.ID? = nil
    ) {
        guard let targetPaneID = resolvedPaneID(sessionID: id, paneID: paneID),
            let pane = session(id: id)?.layout.pane(id: targetPaneID)
        else {
            return
        }
        recordOutputNotificationSeen(sessionID: id, paneIDs: [targetPaneID])
        if pane.agentKind != .shell,
            pane.agentState.refreshesAgentActivity || pane.agentState == .needsAttention
        {
            runtimeEventReducer.recordPermissionAnswerAttempt(
                paneID: targetPaneID,
                now: Date()
            )
        }
        let clearsPrompt = pane.agentState == .needsAttention
        guard clearsPrompt || pane.unreadNotificationCount > 0 else {
            return
        }
        applyPaneUpdate(
            sessionID: id,
            paneID: targetPaneID,
            update: WorkspaceAttentionReducer.SessionUpdate(
                agentState: clearsPrompt ? .thinking : nil,
                clearsAttention: clearsPrompt,
                // The user typed the answer into this pane, so this is the one
                // clear allowed to retract a still-pending prompt.
                attentionClearIsAuthoritative: clearsPrompt,
                clearsUnreadNotifications: true
            )
        )
    }

    #if DEBUG
        public func setDebugAgentState(
            id: TerminalSession.ID,
            paneID: TerminalPane.ID? = nil,
            agentState: AgentState,
            clearsAttention: Bool = false,
            unreadNotificationDelta: Int = 0
        ) {
            applyPaneUpdate(
                sessionID: id,
                paneID: paneID,
                update: WorkspaceAttentionReducer.SessionUpdate(
                    agentState: agentState,
                    clearsAttention: clearsAttention,
                    unreadNotificationDelta: normalizedPublicUnreadDelta(unreadNotificationDelta)
                )
            )
        }
    #endif

    func normalizedPublicUnreadDelta(_ delta: Int) -> Int {
        max(0, delta)
    }

    /// Resolves a target pane, defaulting to the session's active pane.
    func resolvedPaneID(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID?
    ) -> TerminalPane.ID? {
        guard let position = position(for: sessionID) else { return nil }
        let session = mutableGroups[position.groupIndex].sessions[position.sessionIndex]
        if let paneID, session.layout.pane(id: paneID) != nil {
            return paneID
        }
        return session.activePaneID
    }

    @discardableResult
    func applyPaneUpdate(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID?,
        update: WorkspaceAttentionReducer.SessionUpdate,
        now: Date = Date()
    ) -> Bool {
        guard let position = position(for: sessionID),
            let targetPaneID = resolvedPaneID(sessionID: sessionID, paneID: paneID)
        else {
            return false
        }
        // Local copy first: mutating through `&mutableGroups[…]` fires the whole-store
        // @Observable publish even when the reducer changes nothing.
        var session = mutableGroups[position.groupIndex].sessions[position.sessionIndex]
        let outcome = WorkspaceAttentionReducer.updatePane(
            &session,
            paneID: targetPaneID,
            update: update,
            now: now
        )
        // Quiet same-state repeat: the event was still legitimately accepted
        // (the reducer just had nothing new to write), so `false` here would
        // misreport acceptance — return `true` but skip the `mutableGroups` write
        // and commit. All four callers of this private helper discard the
        // returned Bool; the Bool-dependent suppression path lives on the
        // separate public `applyAgentRuntimeEvent` below, not here.
        guard outcome.didMutate else { return true }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
        if let pane = session.layout.pane(id: targetPaneID) {
            reconcileLocalAPIAssignment(pane, workspaceID: sessionID)
        }
        commit(
            WorkspaceMutationEffect(
                unreadChange: outcome.unreadChange,
                riskSessionIDs: [sessionID]
            ),
            now: now
        )
        return true
    }

    /// Records that the pane `exitingPaneID` exited with an error. Resolution is
    /// STRICT: the error lands on that exact pane, never a fallback. If the pane
    /// is already gone from the layout — the common case, since `closePane`
    /// removes the dead pane and promotes a sibling to active before this fires —
    /// there is no held-dead pane yet, so the error has nowhere to live
    /// and this no-ops rather than badging an innocent surviving sibling.
    /// Returns whether the error was recorded.
    @discardableResult
    public func recordSiblingPaneExitError(
        in sessionID: TerminalSession.ID,
        exitingPaneID: TerminalPane.ID,
        terminalIsFocused: Bool
    ) -> Bool {
        guard let position = position(for: sessionID),
            session(id: sessionID)?.layout.pane(id: exitingPaneID) != nil
        else {
            return false
        }
        let change = WorkspaceAttentionReducer.recordPaneExitError(
            &mutableGroups[position.groupIndex].sessions[position.sessionIndex],
            paneID: exitingPaneID,
            terminalIsFocused: terminalIsFocused
        )
        commit(WorkspaceMutationEffect(unreadChange: change))
        return true
    }

    /// Records a recoverable process/backend failure on an existing pane without
    /// closing or recycling it. Used when a persistent-session attach client can
    /// no longer prove that its daemon session exists.
    ///
    /// Remote-group panes additionally latch `remoteReconnect = .disconnected`,
    /// driving the reconnect overlay; local (nil-target) deaths
    /// leave it nil since there's no host to reconnect to. `SessionUpdate` has
    /// no field for this and shouldn't grow one for this single caller, so it's
    /// a direct pane mutation after the reducer call, same as
    /// `healCommandBridgePaneInPlace`/`updateTerminalBackendMetadata`.
    @discardableResult
    public func recordPaneProcessError(
        in sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        terminalIsFocused: Bool,
        diagnosticText: String? = nil
    ) -> Bool {
        guard let position = position(for: sessionID),
            let pane = session(id: sessionID)?.layout.pane(id: paneID)
        else {
            return false
        }
        // Snapshot BEFORE the reducer flips the pane to `.error`: this records
        // whether the latch actually displaced a non-error pane, so recovery
        // only resets `.error` when the bridge death (not agent output) set it.
        let displacedNonErrorState = pane.agentExecutionState != .error
        let now = Date()
        // Local copy + didMutate gate (see `applyPaneUpdate`): skips the
        // `mutableGroups` write only, since the unconditional `commit` below still
        // needs to run for the separate `remoteReconnect` mutation via
        // `mutatePane` just below.
        var session = mutableGroups[position.groupIndex].sessions[position.sessionIndex]
        let outcome = WorkspaceAttentionReducer.updatePane(
            &session,
            paneID: paneID,
            update: WorkspaceAttentionReducer.SessionUpdate(
                agentExecutionState: .error,
                clearsAttention: true,
                // The process that raised the prompt is dead, so the prompt is
                // unanswerable — the other half of the flag's contract, and the
                // reason this clear may retract a pending permission request. An
                // inferred clear would leave the pane resolving to
                // `.needsAttention` over a prompt nobody can answer, masking the
                // recovery hint the dead pane needs to show.
                attentionClearIsAuthoritative: true,
                unreadNotificationDelta: !terminalIsFocused
                    && displacedNonErrorState ? 1 : 0
            ),
            now: now
        )
        if outcome.didMutate {
            mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
        }
        // Same reasoning as `attentionClearIsAuthoritative` above, applied to the
        // other side-state a dead process leaves behind: the agent that finished
        // the unanswered turn cannot be answered now, and the pane keeps its
        // identity so the live-pane prune never clears the mark. Leaving it would
        // hold an errored pane's workspace in Needs Input over the recovery hint.
        clearUnansweredTurn(paneIDs: [paneID])

        if let target = pane.executionPlan.remoteTarget {
            mutatePane(sessionID: sessionID, paneID: paneID) { errorPane in
                var captured = diagnosticText
                var displaced = displacedNonErrorState
                // A duplicate exit has no surface left to read. Keep its original
                // tail, but never carry another host's output into a fresh attempt.
                if let previous = errorPane.remoteReconnect?.context, previous.target == target {
                    displaced = previous.displacedNonErrorState
                    if case .disconnected = errorPane.remoteReconnect {
                        captured = captured ?? previous.diagnosticText
                    }
                }
                errorPane.remoteReconnect = .disconnected(
                    .init(target: target, displacedNonErrorState: displaced, diagnosticText: captured)
                )
            }
        }

        commit(
            WorkspaceMutationEffect(
                unreadChange: outcome.unreadChange,
                riskSessionIDs: [sessionID]
            ),
            now: now
        )
        return true
    }

    /// Clears a pane's reconnect affordance on confirmed attach — the
    /// `attached` status event, the same signal the command-bridge heal path
    /// already trusts. A same-incarnation manual reconnect never
    /// routes through `resetPaneAgentChromeToShell` (that would wipe the agent
    /// identity a reconnect is meant to preserve), so this is the only place
    /// that un-sticks a bridge-death `.error` after a successful reconnect —
    /// reset to the pane's kind-appropriate idle state, not a hardcoded shell
    /// reset. No-ops (returns false) when nothing was latched, so an ordinary
    /// attach that never went through `.disconnected`/`.reconnecting` is
    /// unaffected.
    @discardableResult
    public func confirmPaneRemoteReconnected(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID
    ) -> Bool {
        guard session(id: sessionID)?.layout.pane(id: paneID)?.remoteReconnect != nil else {
            return false
        }

        let changed = mutatePane(sessionID: sessionID, paneID: paneID) { pane in
            _ = self.clearingRemoteReconnect(&pane)
        }
        guard changed else { return false }

        let now = Date()
        commit(
            WorkspaceMutationEffect(riskSessionIDs: [sessionID]),
            now: now
        )
        return true
    }

    /// Clears a pane's reconnect overlay state and, when the latch had displaced
    /// a *non-error* pane, resets `.error` to the kind-appropriate idle state
    /// (NOT a hardcoded shell reset — a same-incarnation reconnect preserves the
    /// agent identity). Shared by the status-driven confirm and the heal recovery
    /// paths. Returns whether anything changed.
    @discardableResult
    func clearingRemoteReconnect(_ pane: inout TerminalPane) -> Bool {
        guard let state = pane.remoteReconnect else { return false }
        pane.remoteReconnect = nil
        if pane.agentExecutionState == .error, state.context.displacedNonErrorState {
            pane.agentExecutionState = pane.agentKind.initialSessionState.executionState ?? .idle
        }
        return true
    }

    /// Fetch → mutate → reinsert a single pane by id, rebuilding the layout tree.
    /// Returns false when the session/pane is absent or the layout can't be
    /// rebuilt. The reconnect setters share this exact shape.
    @discardableResult
    func mutatePane(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        _ transform: (inout TerminalPane) -> Void
    ) -> Bool {
        guard let position = position(for: sessionID),
            var pane = session(id: sessionID)?.layout.pane(id: paneID)
        else {
            return false
        }
        transform(&pane)
        guard
            let layout = mutableGroups[position.groupIndex].sessions[position.sessionIndex]
                .layout.replacingPane(id: paneID, with: .pane(pane))
        else {
            return false
        }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex].layout = layout
        return true
    }
}
