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
    /// Sets a workspace badge without pinning its title; nil removes it and invalid input is ignored.
    @discardableResult
    public func setWorkspaceEmoji(id: TerminalSession.ID, emoji: String?) -> Bool {
        guard let position = position(for: id) else { return false }
        let validated = WorkspaceEmoji.validated(emoji)
        guard emoji == nil || validated != nil else { return false }
        guard _groups[position.groupIndex].sessions[position.sessionIndex].emoji != validated else { return true }
        _groups[position.groupIndex].sessions[position.sessionIndex].emoji = validated
        return true
    }

    public struct CommandBridgePaneHealResult: Equatable, Sendable {
        public let sessionID: TerminalSession.ID
        public let pane: TerminalPane

        public var paneID: TerminalPane.ID { pane.id }
        public var terminalSessionID: TerminalSessionID { pane.terminalSessionID }
    }

    /// Renames a session without exposing the generic internal session reducer.
    public func renameSession(id: TerminalSession.ID, title: String) {
        guard let position = position(for: id) else { return }
        let now = Date()
        var session = _groups[position.groupIndex].sessions[position.sessionIndex]
        let outcome = WorkspaceAttentionReducer.updatePane(
            &session,
            paneID: session.activePaneID,
            update: WorkspaceAttentionReducer.SessionUpdate(title: title),
            now: now
        )
        guard outcome.didMutate else { return }
        _groups[position.groupIndex].sessions[position.sessionIndex] = session
        commit(WorkspaceMutationEffect(unreadChange: outcome.unreadChange), now: now)
    }

    public func recordRecentTerminalLink(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        value: String
    ) {
        guard let position = position(for: sessionID),
            let session = PaneLayoutReducer.recordRecentTerminalLink(
                in: _groups[position.groupIndex].sessions[position.sessionIndex],
                paneID: paneID,
                value: value
            )
        else {
            return
        }
        _groups[position.groupIndex].sessions[position.sessionIndex] = session
    }

    /// Sets or clears a workspace's per-workspace notification mute.
    /// Muting gates only the interruptive channels (macOS banner + sound);
    /// sidebar indicators, unread badges, and the dock badge are unaffected.
    /// Idempotent: returns true when the session exists, false otherwise.
    @discardableResult
    public func setNotificationsMuted(
        id: TerminalSession.ID,
        muted: Bool
    ) -> Bool {
        guard let position = position(for: id) else { return false }
        guard
            _groups[position.groupIndex].sessions[position.sessionIndex]
                .notificationsMuted != muted
        else {
            return true
        }
        _groups[position.groupIndex].sessions[position.sessionIndex]
            .notificationsMuted = muted
        return true
    }

    /// All workspaces with per-workspace notification mute enabled, in sidebar
    /// order — feeds the Settings → Notifications muted-workspace list.
    public var mutedNotificationSessions: [TerminalSession] {
        _groups.flatMap(\.sessions).filter(\.notificationsMuted)
    }

    /// Pins a custom title on a specific pane (the four rename entry points all
    /// land here). Distinct from `updatePane(title:)`, which is the live OSC
    /// path and must never set the user-edited freeze.
    @discardableResult
    public func renamePane(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        title: String
    ) -> Bool {
        guard let position = position(for: sessionID),
            let session = PaneLayoutReducer.renamePane(
                in: _groups[position.groupIndex].sessions[position.sessionIndex],
                paneID: paneID,
                title: title
            )
        else {
            return false
        }
        _groups[position.groupIndex].sessions[position.sessionIndex] = session
        return true
    }

    /// Clears a pane's custom-title freeze and re-adopts the live terminal title.
    @discardableResult
    public func resetPaneTitle(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID
    ) -> Bool {
        guard let position = position(for: sessionID),
            let session = PaneLayoutReducer.resetPaneTitle(
                in: _groups[position.groupIndex].sessions[position.sessionIndex],
                paneID: paneID
            )
        else {
            return false
        }
        _groups[position.groupIndex].sessions[position.sessionIndex] = session
        return true
    }

    /// Sets or clears a pane's name-plate color. `nil` clears to default chrome.
    ///
    /// Returns true when the pane exists — whether or not the color changed
    /// (idempotent success), matching `setGroupColor`'s contract. Returns false
    /// only when the session or pane is absent.
    @discardableResult
    public func setPaneColor(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        color: PaneColor?
    ) -> Bool {
        guard let position = position(for: sessionID) else { return false }
        let currentSession = _groups[position.groupIndex].sessions[position.sessionIndex]
        guard currentSession.layout.pane(id: paneID) != nil else { return false }
        // Reducer returns nil when nothing changed — skip churn but still report success.
        if let updated = PaneLayoutReducer.setPaneColor(
            in: currentSession,
            paneID: paneID,
            color: color
        ) {
            _groups[position.groupIndex].sessions[position.sessionIndex] = updated
        }
        return true
    }

    /// Marks a pane as needing attention. Public unread deltas only add badges.
    /// `paneID` defaults to the session's active pane.
    public func markSessionNeedsAttention(
        id: TerminalSession.ID,
        paneID: TerminalPane.ID? = nil,
        unreadNotificationDelta: Int = 1
    ) {
        applyPaneUpdate(
            sessionID: id,
            paneID: paneID,
            update: WorkspaceAttentionReducer.SessionUpdate(
                agentState: .needsAttention,
                unreadNotificationDelta: normalizedPublicUnreadDelta(unreadNotificationDelta)
            )
        )
    }

    public func recordOutputNotification(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        reason: AttentionReason,
        observedAt: TimeInterval,
        canNotify: Bool
    ) {
        guard let position = position(for: sessionID) else { return }
        var session = _groups[position.groupIndex].sessions[position.sessionIndex]
        let outcome = WorkspaceAttentionReducer.recordOutputNotification(
            &session, paneID: paneID, reason: reason, observedAt: observedAt, canNotify: canNotify)
        if outcome.didMutate {
            _groups[position.groupIndex].sessions[position.sessionIndex] = session
            commit(WorkspaceMutationEffect(unreadChange: outcome.unreadChange, riskSessionIDs: [sessionID]))
        } else {
            // The burst clock must advance without publishing every bell in a stream.
            withSilentGroupMutation { $0[position.groupIndex].sessions[position.sessionIndex] = session }
        }
    }

    func recordOutputNotificationSeen(sessionID: TerminalSession.ID, paneIDs: Set<TerminalPane.ID>) {
        guard let position = position(for: sessionID) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        withSilentGroupMutation { groups in
            let session = groups[position.groupIndex].sessions[position.sessionIndex]
            groups[position.groupIndex].sessions[position.sessionIndex].layout = session.layout.mappingPanes { pane in
                guard paneIDs.contains(pane.id) else { return pane }
                var pane = pane
                pane.outputNotificationSeenAt = now
                return pane
            }
        }
    }

    public func updatePermissionPromptAttention(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        countDelta: Int,
        hasPending: Bool
    ) {
        guard let position = position(for: sessionID) else { return }
        var session = _groups[position.groupIndex].sessions[position.sessionIndex]
        let outcome = WorkspaceAttentionReducer.updatePermissionPromptAttention(
            &session,
            paneID: paneID,
            countDelta: countDelta,
            hasPending: hasPending
        )
        guard outcome.didMutate else { return }
        _groups[position.groupIndex].sessions[position.sessionIndex] = session
        commit(WorkspaceMutationEffect(unreadChange: outcome.unreadChange))
    }

    /// The provider-native session id of the agent running in a pane right now,
    /// latched from its hook stream. Nil until a lifecycle event has arrived —
    /// including after a relaunch that reattached the pane to a still-live
    /// agent, so transcript resolution reports that no exact identity is
    /// available yet rather than guessing (ADR 0033).
    public func agentProviderSessionID(for paneID: TerminalPane.ID) -> String? {
        runtimeEventReducer.providerSessionID(for: paneID)
    }

    /// The exact session that ended in this pane, if this process still knows.
    /// Cleared on the next SessionStart and rebuilt empty on relaunch.
    public func lastEndedAgentTranscriptIdentity(for paneID: TerminalPane.ID) -> AgentTranscriptIdentity? {
        runtimeEventReducer.lastEndedTranscriptIdentity(for: paneID)
    }

    /// The kind of the session that ended in this pane, if this process still
    /// knows. Used for copy when that kind has no transcript adapter.
    public func lastEndedAgentKind(for paneID: TerminalPane.ID) -> AgentKind? {
        runtimeEventReducer.lastEndedAgentKind(for: paneID)
    }

    /// Corrects only text-inferred identity while the caller observes SSH in
    /// the foreground. A prior local SessionEnd still suppresses heuristic state.
    @discardableResult
    public func applyUnmanagedSSHAgentIdentity(
        id: TerminalSession.ID,
        paneID: TerminalPane.ID,
        agentKind: AgentKind,
        foregroundCommand: String
    ) -> Bool {
        guard ShellRecognition.normalizedCommandName(foregroundCommand) == "ssh",
            agentKind == .claudeCode || agentKind == .codex,
            let pane = session(id: id)?.layout.pane(id: paneID),
            pane.executionPlan == .local,
            !pane.agentKindIsRuntimeEstablished,
            pane.agentKind != agentKind
        else { return false }
        return applyPaneUpdate(
            sessionID: id,
            paneID: paneID,
            update: WorkspaceAttentionReducer.SessionUpdate(
                agentKind: agentKind,
                agentKindIsRuntimeEstablished: false
            )
        )
    }

    /// Applies foreground process or visible-text detection to a pane. Public unread deltas only
    /// add badges. `paneID` defaults to the session's active pane.
    @discardableResult
    public func applyDetectedAgentState(
        id: TerminalSession.ID,
        paneID: TerminalPane.ID? = nil,
        detectedState: AgentState?,
        agentKind: AgentKind? = nil,
        agentKindIsAuthoritative: Bool = false,
        isLiveCodexQuestion: Bool = false,
        clearsAttention: Bool,
        clearsUnreadNotifications: Bool = false,
        unreadNotificationDelta: Int = 0
    ) -> Bool {
        guard let targetPaneID = resolvedPaneID(sessionID: id, paneID: paneID) else { return false }
        if runtimeEventReducer.suppressesHeuristicState(for: targetPaneID) {
            // The exiting process can still be foreground when its SessionEnd arrives.
            guard agentKindIsAuthoritative, let agentKind, agentKind != .shell,
                agentKind != runtimeEventReducer.lastEndedAgentKind(for: targetPaneID)
            else { return false }
            runtimeEventReducer.stateByPaneID[targetPaneID]?.suppressesHeuristicState = false
        }
        // Codex reports PreToolUse before PermissionRequest and has no matching
        // permission-resolved hook. Once its permission screen has disappeared,
        // a focused viewport showing live work is the first evidence that the
        // command resumed. The text detector checks attention cues before work
        // cues, so a still-visible prompt cannot take this path.
        let resolvesPendingPermissionPrompt =
            clearsAttention
            && detectedState?.refreshesAgentActivity == true
            && session(id: id)?.layout.pane(id: targetPaneID)?.attentionReason == .permissionPrompt
        return applyPaneUpdate(
            sessionID: id,
            paneID: targetPaneID,
            update: WorkspaceAttentionReducer.SessionUpdate(
                agentKind: agentKind,
                // Viewport text is a guess, never proof: a kind claimed here
                // must stay reclaimable by the pane's own runtime stream.
                agentKindIsRuntimeEstablished: agentKind != nil ? false : nil,
                agentState: detectedState,
                attentionReason: isLiveCodexQuestion && detectedState == .needsAttention
                    && session(id: id)?.layout.pane(id: targetPaneID)?.agentKind == .codex ? .userInputRequired : nil,
                clearsAttention: clearsAttention,
                attentionClearIsAuthoritative: resolvesPendingPermissionPrompt,
                clearsUnreadNotifications: clearsUnreadNotifications,
                unreadNotificationDelta: normalizedPublicUnreadDelta(unreadNotificationDelta)
            )
        )
    }

    /// Resolves a previously observed native question without fabricating an input/permission-answer attempt.
    @discardableResult
    public func resolveObservedCodexQuestion(id: TerminalSession.ID, paneID: TerminalPane.ID) -> Bool {
        guard let pane = session(id: id)?.layout.pane(id: paneID),
            pane.agentKind == .codex, pane.attentionReason == .userInputRequired,
            !runtimeEventReducer.suppressesHeuristicState(for: paneID)
        else { return false }
        return applyPaneUpdate(
            sessionID: id, paneID: paneID,
            update: WorkspaceAttentionReducer.SessionUpdate(clearsAttention: true, attentionClearIsAuthoritative: true))
    }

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

    private func normalizedPublicUnreadDelta(_ delta: Int) -> Int {
        max(0, delta)
    }

    /// Resolves a target pane, defaulting to the session's active pane.
    func resolvedPaneID(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID?
    ) -> TerminalPane.ID? {
        guard let position = position(for: sessionID) else { return nil }
        let session = _groups[position.groupIndex].sessions[position.sessionIndex]
        if let paneID, session.layout.pane(id: paneID) != nil {
            return paneID
        }
        return session.activePaneID
    }

    @discardableResult
    private func applyPaneUpdate(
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
        // Local copy first: mutating through `&_groups[…]` fires the whole-store
        // @Observable publish even when the reducer changes nothing.
        var session = _groups[position.groupIndex].sessions[position.sessionIndex]
        let outcome = WorkspaceAttentionReducer.updatePane(
            &session,
            paneID: targetPaneID,
            update: update,
            now: now
        )
        // Quiet same-state repeat: the event was still legitimately accepted
        // (the reducer just had nothing new to write), so `false` here would
        // misreport acceptance — return `true` but skip the `_groups` write
        // and commit. All four callers of this private helper discard the
        // returned Bool; the Bool-dependent suppression path lives on the
        // separate public `applyAgentRuntimeEvent` below, not here.
        guard outcome.didMutate else { return true }
        _groups[position.groupIndex].sessions[position.sessionIndex] = session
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
            &_groups[position.groupIndex].sessions[position.sessionIndex],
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
        // `_groups` write only, since the unconditional `commit` below still
        // needs to run for the separate `remoteReconnect` mutation via
        // `mutatePane` just below.
        var session = _groups[position.groupIndex].sessions[position.sessionIndex]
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
            _groups[position.groupIndex].sessions[position.sessionIndex] = session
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
    private func clearingRemoteReconnect(_ pane: inout TerminalPane) -> Bool {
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
    private func mutatePane(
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
            let layout = _groups[position.groupIndex].sessions[position.sessionIndex]
                .layout.replacingPane(id: paneID, with: .pane(pane))
        else {
            return false
        }
        _groups[position.groupIndex].sessions[position.sessionIndex].layout = layout
        return true
    }

    public func recordBrowserLaunchOrigin(_ url: URL, sessionID: TerminalSession.ID, paneID: TerminalPane.ID) {
        guard session(id: sessionID)?.layout.pane(id: paneID)?.isBrowser == true else { return }
        let origin = TerminalPane.loopbackBrowserOrigin(url.absoluteString)
        if mutatePane(sessionID: sessionID, paneID: paneID, { $0.browserOrigin = origin }) {
            commit(WorkspaceMutationEffect(needsFullRebuild: true))
        }
    }

    @discardableResult
    public func setRemoteFileContext(
        _ context: RemoteFileContext?, sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID, expectedTerminalSessionID: TerminalSessionID
    ) -> Bool {
        guard let pane = session(id: sessionID)?.layout.pane(id: paneID),
            pane.executionPlan == .local, pane.terminalSessionID == expectedTerminalSessionID
        else { return false }
        let changed = mutatePane(sessionID: sessionID, paneID: paneID) { $0.remoteFileContext = context }
        if changed { commit(WorkspaceMutationEffect(riskSessionIDs: [sessionID])) }
        return changed
    }

    @discardableResult
    public func setRemoteForegroundLivenessSnapshot(
        _ snapshot: RemoteForegroundLivenessSnapshot?,
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID
    ) -> Bool {
        let changed = mutatePane(sessionID: sessionID, paneID: paneID) { pane in
            pane.remoteForegroundLivenessSnapshot = snapshot
        }
        if changed {
            commit(WorkspaceMutationEffect(riskSessionIDs: [sessionID]))
        }
        return changed
    }

    @discardableResult
    public func setRemoteForegroundLivenessGeneration(
        _ connectionGeneration: String?,
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID
    ) -> Bool {
        let changed = mutatePane(sessionID: sessionID, paneID: paneID) { pane in
            pane.remoteConnectionGeneration = connectionGeneration
            pane.remoteForegroundLivenessSnapshot = nil
        }
        if changed {
            commit(WorkspaceMutationEffect(riskSessionIDs: [sessionID]))
        }
        return changed
    }

    /// Flips a latched `.disconnected` pane to `.reconnecting`, keeping the
    /// captured target unchanged, right before a manual respawn attempt
    /// (`CommandBridgeEnactor.beginManualReconnect`). No-ops when the
    /// pane isn't currently `.disconnected` — doubles as the idempotence guard
    /// against a racing second click.
    @discardableResult
    public func markPaneRemoteReconnecting(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID
    ) -> Bool {
        guard
            case let .disconnected(context)? = session(id: sessionID)?
                .layout.pane(id: paneID)?.remoteReconnect
        else {
            return false
        }

        // Refresh from the pane's durable execution plan at dial time so the
        // recovery announcement names the host this pane actually dials.
        var newContext = context
        if let liveTarget = session(id: sessionID)?.layout.pane(id: paneID)?
            .executionPlan.remoteTarget
        {
            newContext.target = liveTarget
            newContext.dialedLocalRestart = false
        } else {
            newContext.dialedLocalRestart = true
        }

        return mutatePane(sessionID: sessionID, paneID: paneID) { pane in
            pane.remoteReconnect = .reconnecting(newContext)
        }
    }

    /// Clears a pane's agent identity back to shell defaults (agentKind = .shell,
    /// execution state = shell initial state, attentionReason = nil) without
    /// touching title, cwd, terminalSessionID, or backend metadata. Called when
    /// the command-bridge detects a fresh daemon incarnation so a respawned shell
    /// doesn't inherit the dead incarnation's agent chrome.
    @discardableResult
    public func resetPaneAgentChromeToShell(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID
    ) -> Bool {
        guard let position = position(for: sessionID),
            let session = PaneLayoutReducer.resetPaneAgentChromeToShell(
                in: _groups[position.groupIndex].sessions[position.sessionIndex],
                paneID: paneID
            )
        else {
            return false
        }
        _groups[position.groupIndex].sessions[position.sessionIndex] = session
        // The agent whose turn went unanswered is gone, so nothing can answer it
        // and no `.promptSubmit`/`.sessionEnd` will ever retract the mark. The
        // prune below cannot reach it either: this reset KEEPS the pane's
        // identity, so the pane stays in `livePaneIDs` and the intersection is a
        // no-op. Without this the workspace sits in Needs Input as a plain shell
        // — the exact dead-agent chrome this reset exists to strip.
        clearUnansweredTurn(paneIDs: [paneID])
        commit(WorkspaceMutationEffect(needsFullRebuild: true))
        return true
    }

    /// Prepares an existing bridged pane for an in-place runtime reattach.
    ///
    /// This intentionally does not call `closePane`, recycle the pane, change
    /// focus, or rebuild the layout tree. The app-target surface lifecycle will
    /// consume the returned `terminalSessionID` by creating a fresh `amx attach`
    /// surface for the same pane identity.
    @discardableResult
    public func healCommandBridgePaneInPlace(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        metadata: TerminalBackendMetadata
    ) -> CommandBridgePaneHealResult? {
        guard let position = position(for: sessionID),
            var pane = session(id: sessionID)?.layout.pane(id: paneID)
        else {
            return nil
        }

        var changed = false
        if pane.terminalBackendMetadata != metadata {
            pane.terminalBackendMetadata = metadata
            changed = true
        }
        // Fold the reconnect-overlay clear in here so BOTH heal call sites (the
        // legacy exit-recovery branch and the status-driven respawn/reconnect)
        // un-stick a latched remote pane. The status `.attached` confirm covers
        // the manual reconnect path, but degraded mode — the status channel
        // failed to mint — recovers ONLY through heal, so without this the
        // overlay would sit "Reconnecting…" forever over a healthy pane.
        let clearedReconnect = clearingRemoteReconnect(&pane)
        changed = changed || clearedReconnect

        if changed {
            guard
                let layout = _groups[position.groupIndex].sessions[position.sessionIndex]
                    .layout
                    .replacingPane(id: paneID, with: .pane(pane))
            else {
                return nil
            }
            _groups[position.groupIndex].sessions[position.sessionIndex].layout = layout
            // A cleared `.error` changes quit-risk membership.
            if clearedReconnect {
                commit(WorkspaceMutationEffect(riskSessionIDs: [sessionID]))
            }
        }

        return CommandBridgePaneHealResult(sessionID: sessionID, pane: pane)
    }

    @discardableResult
    public func updateTerminalBackendMetadata(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        metadata: TerminalBackendMetadata
    ) -> Bool {
        guard let position = position(for: sessionID),
            var pane = session(id: sessionID)?.layout.pane(id: paneID)
        else {
            return false
        }

        guard pane.terminalBackendMetadata != metadata else {
            return true
        }

        pane.terminalBackendMetadata = metadata
        guard
            let layout = _groups[position.groupIndex].sessions[position.sessionIndex]
                .layout
                .replacingPane(id: paneID, with: .pane(pane))
        else {
            return false
        }

        _groups[position.groupIndex].sessions[position.sessionIndex].layout = layout
        reconcileLocalAPIAssignment(pane, workspaceID: sessionID)
        return true
    }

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
        let previousGroupIDs = Set(_groups.map(\.id))
        guard
            let sessionID = DaemonRecoveryReducer.recover(
                .init(id: id, metadata: metadata, cwd: cwd), into: &_groups
            ),
            let groupIndex = _groups.firstIndex(where: { group in
                group.sessions.contains { $0.id == sessionID }
            }),
            let paneID = _groups[groupIndex].sessions.first(where: { $0.id == sessionID })?
                .activePaneID
        else { return nil }
        commit(WorkspaceMutationEffect(needsFullRebuild: true, selection: .set(sessionID)))
        let token = UUID()
        daemonRecoveryTokens[sessionID] = token
        let groupID = _groups[groupIndex].id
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
        let previousGroupIDs = Set(_groups.map(\.id))
        var candidateGroups = _groups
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
        _groups = candidateGroups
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
        for groupIndex in _groups.indices {
            _groups[groupIndex].sessions.removeAll { $0.id == handle.sessionID }
        }
        if let createdGroupID = handle.createdGroupID {
            _groups.removeAll { $0.id == createdGroupID && $0.sessions.isEmpty }
        }
        let remainingSessionIDs = Set(_groups.flatMap { $0.sessions.map(\.id) })
        let selection =
            currentSelection.flatMap { current in
                current != handle.sessionID && remainingSessionIDs.contains(current) ? current : nil
            } ?? handle.previousSelection.flatMap { previous in
                remainingSessionIDs.contains(previous) ? previous : nil
            } ?? _groups.first?.sessions.first?.id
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
            // This is the highest-frequency call into the reducer — every agent
            // runtime event, including a same-state repeat Claude Code emits
            // continuously. Local copy + didMutate gate (see `applyPaneUpdate`)
            // so a same-state repeat skips both the `_groups` write and the
            // unread commit, instead of firing a whole-store @Observable publish for
            // nothing.
            var session = _groups[position.groupIndex].sessions[position.sessionIndex]
            let outcome = WorkspaceAttentionReducer.updatePane(
                &session,
                paneID: paneID,
                update: decision.update,
                now: now
            )
            if outcome.didMutate {
                _groups[position.groupIndex].sessions[position.sessionIndex] = session
                commit(WorkspaceMutationEffect(unreadChange: outcome.unreadChange), now: now)
            }
        }

        // Accepted runtime decisions can latch identity without changing pane
        // presentation. Maintain exact-target versions even without a journal.
        if let pane = session(id: sessionID)?.layout.pane(id: paneID) {
            reconcileLocalAPIAssignment(pane, workspaceID: sessionID)
        }

        // A `.rename` event resolves to a pane-title action that the reducer
        // already gated through dedupe + staleness; apply it to the same pane.
        switch decision.paneTitleAction {
        case .rename(let title):
            if let session = PaneLayoutReducer.renamePane(
                in: _groups[position.groupIndex].sessions[position.sessionIndex],
                paneID: paneID,
                title: title
            ) {
                _groups[position.groupIndex].sessions[position.sessionIndex] = session
            }
        case .reset:
            if let session = PaneLayoutReducer.resetPaneTitle(
                in: _groups[position.groupIndex].sessions[position.sessionIndex],
                paneID: paneID
            ) {
                _groups[position.groupIndex].sessions[position.sessionIndex] = session
            }
        case nil:
            break
        }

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
                in: _groups[position.groupIndex].sessions[position.sessionIndex],
                paneID: paneID,
                value: value
            ) {
                _groups[position.groupIndex].sessions[position.sessionIndex] = session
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

        let oldSession = _groups[position.groupIndex].sessions[position.sessionIndex]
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
            // The box refresh rides `_groups`' accessors — see
            // `refreshLiveTitleBoxes`. A publishing report moves a title too
            // (title + cwd in one report is an ordinary `cd` in a prompt hook),
            // and leaving the channel behind here would let it shadow the
            // struct forever.
            _groups[position.groupIndex].sessions[position.sessionIndex] = session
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

    /// Native OSC 7 is suggestion-only, never a local cwd or file-read grant.
    @discardableResult
    public func updateNativeRemoteWorkingDirectory(
        sessionID: TerminalSession.ID, originatingPane: TerminalPane, report: String?
    ) -> Bool {
        guard let pane = session(id: sessionID)?.layout.pane(id: originatingPane.id),
            pane.terminalSessionID == originatingPane.terminalSessionID,
            pane.executionPlan == originatingPane.executionPlan,
            pane.remoteHost == originatingPane.remoteHost,
            pane.remoteConnectivityEpoch == originatingPane.remoteConnectivityEpoch
        else { return false }
        let expectedHost = pane.remoteHost ?? pane.executionPlan.remoteTarget?.host
        let directory = expectedHost.flatMap { host in
            report.flatMap {
                RemoteWorkingDirectoryValidator.validatedNativeReport(
                    $0, expectedHost: host, localHostnames: localHostnames)?.directory
            }
        }
        guard pane.remoteWorkingDirectory != directory else { return true }
        return mutatePane(sessionID: sessionID, paneID: pane.id) {
            $0.remoteWorkingDirectory = directory
        }
    }

    /// Applies display-only OSC 7 metadata from a hand-opened SSH terminal.
    /// Returns whether the report was accepted, including an unchanged path.
    @discardableResult
    public func updateObservedRemoteWorkingDirectory(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        terminalSessionID: TerminalSessionID,
        expectedHost: String,
        reportedDirectory: String
    ) -> Bool {
        guard selectedSessionID == sessionID,
            let session = session(id: sessionID), session.activePaneID == paneID,
            let pane = session.layout.pane(id: paneID),
            pane.executionPlan == .local, pane.terminalSessionID == terminalSessionID,
            pane.remoteHost?.caseInsensitiveCompare(expectedHost) == .orderedSame,
            let directory = RemoteWorkingDirectoryValidator.validatedDaemonReportedDirectory(
                reportedDirectory, expectedHost: expectedHost, localHostnames: localHostnames)
        else { return false }
        guard pane.remoteWorkingDirectory != directory else { return true }
        return mutatePane(sessionID: sessionID, paneID: paneID) {
            $0.remoteWorkingDirectory = directory
        }
    }

    /// Applies qualified daemon metadata only while the captured managed pane
    /// still represents the selected connection. The daemon report itself has
    /// no timestamp or connection generation; this remains a cwd suggestion.
    @discardableResult
    public func updateManagedRemoteWorkingDirectory(
        sessionID: TerminalSession.ID,
        originatingPane: TerminalPane,
        reportedDirectory: String
    ) -> Bool {
        guard let target = originatingPane.executionPlan.remoteTarget,
            selectedSessionID == sessionID,
            let session = session(id: sessionID), session.activePaneID == originatingPane.id,
            let pane = session.layout.pane(id: originatingPane.id),
            pane.terminalSessionID == originatingPane.terminalSessionID,
            pane.executionPlan == originatingPane.executionPlan,
            pane.remoteConnectivityEpoch == originatingPane.remoteConnectivityEpoch,
            pane.terminalBackendMetadata == originatingPane.terminalBackendMetadata,
            pane.remoteHost == originatingPane.remoteHost,
            pane.remoteConnectionHealth == originatingPane.remoteConnectionHealth,
            let directory = RemoteWorkingDirectoryValidator.validatedDaemonReportedDirectory(
                reportedDirectory, expectedHost: originatingPane.remoteHost ?? target.host,
                localHostnames: localHostnames)
        else { return false }
        guard pane.remoteWorkingDirectory != directory else { return true }
        return mutatePane(sessionID: sessionID, paneID: pane.id) {
            $0.remoteWorkingDirectory = directory
        }
    }

    public func noteSubmittedCommand(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        command: String,
        submittedFromLocalShell: Bool = false
    ) {
        guard let position = position(for: sessionID) else { return }
        guard
            let session = PaneLayoutReducer.noteSubmittedCommand(
                in: _groups[position.groupIndex].sessions[position.sessionIndex],
                paneID: paneID,
                command: command,
                submittedFromLocalShell: submittedFromLocalShell
            )
        else {
            return
        }
        _groups[position.groupIndex].sessions[position.sessionIndex] = session
    }

    /// The offer this pane would consume, without consuming it. The caller has
    /// to know which arm it is about to take before it decides to defer: the
    /// sheet-stacking guard is about presenting a sheet, and consuming an
    /// ask-free conversion only to drop it loses the destination for good,
    /// because the pane's `.task(id:)` will not fire again for this identity.
    public func pendingManagedSSHWorkspaceOffer(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID
    ) -> RemoteTarget? {
        guard let pane = session(id: sessionID)?.layout.pane(id: paneID),
            !pane.hasConsumedManagedSSHWorkspaceOffer
        else {
            return nil
        }
        return managedSSHConversionTarget(sessionID: sessionID, paneID: paneID)
    }

    public func consumeManagedSSHWorkspaceOffer(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID
    ) -> RemoteTarget? {
        guard let pane = session(id: sessionID)?.layout.pane(id: paneID),
            !pane.hasConsumedManagedSSHWorkspaceOffer,
            let target = managedSSHConversionTarget(sessionID: sessionID, paneID: paneID),
            mutatePane(
                sessionID: sessionID, paneID: paneID,
                {
                    $0.hasConsumedManagedSSHWorkspaceOffer = true
                })
        else {
            return nil
        }
        return target
    }

    public func managedSSHConversionTarget(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID
    ) -> RemoteTarget? {
        guard let session = session(id: sessionID),
            session.activePaneID == paneID,
            let pane = session.layout.pane(id: paneID),
            pane.executionPlan == .local,
            pane.remoteConnectionHealth == .active
        else {
            return nil
        }
        if pane.remoteHost != nil, let rawTarget = pane.remoteSSHTarget {
            return RemoteTarget(parsing: rawTarget)
        }
        guard pane.hasObservedPendingRemoteSSHProcess,
            let rawTarget = pane.pendingRemoteSSHTarget
        else { return nil }
        return RemoteTarget(parsing: rawTarget)
    }

    /// Best destination to pre-fill for an explicit conversion. A title-confirmed
    /// target wins; an unobserved submitted alias is only a suggestion in the
    /// user-reviewed sheet and never authorizes an automatic conversion.
    public func managedSSHConversionSuggestion(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID
    ) -> RemoteTarget? {
        guard let session = session(id: sessionID),
            session.activePaneID == paneID,
            let pane = session.layout.pane(id: paneID),
            pane.executionPlan == .local
        else {
            return nil
        }
        if pane.remoteConnectionHealth == .active,
            pane.remoteHost != nil,
            let rawTarget = pane.remoteSSHTarget,
            let confirmedTarget = RemoteTarget(parsing: rawTarget)
        {
            return confirmedTarget
        }
        guard let rawTarget = pane.pendingRemoteSSHTarget else {
            return nil
        }
        return RemoteTarget(parsing: rawTarget)
    }

    /// Records that the observed SSH client for a pending target finished
    /// login. Only a titleless connection needs this evidence; a remote title
    /// already confirms the session through `remoteHost`.
    @discardableResult
    public func noteRemoteSSHLoginObserved(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID
    ) -> Bool {
        guard let pane = session(id: sessionID)?.layout.pane(id: paneID),
            pane.executionPlan == .local,
            pane.hasObservedPendingRemoteSSHProcess,
            pane.pendingRemoteSSHTarget != nil,
            !pane.hasObservedRemoteSSHLogin
        else {
            return false
        }
        return mutatePane(sessionID: sessionID, paneID: paneID) {
            $0.hasObservedRemoteSSHLogin = true
        }
    }

    /// Clears runtime remote observations after local process state proves an
    /// ordinary SSH command returned to its shell.
    ///
    /// Returns `true` when this sample newly observed the local `ssh` client
    /// for a pending target. That edge is the aggressive SSH-entry badge wipe:
    /// leftover agent chrome must not ride into the remote session.
    @discardableResult
    public func clearManagedSSHObservationIfExitedToLocalShell(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        liveness: ForegroundProcessLiveness,
        foregroundCommand: String? = nil,
        localShellOwnsTerminal: Bool = false
    ) -> Bool {
        guard let pane = session(id: sessionID)?.layout.pane(id: paneID),
            pane.executionPlan == .local
        else {
            return false
        }

        if pane.pendingRemoteSSHTarget != nil,
            !pane.hasObservedPendingRemoteSSHProcess,
            (liveness == .liveCommand || liveness == .bridgedBusy),
            ShellRecognition.normalizedCommandName(foregroundCommand ?? "") == "ssh"
        {
            let changed = mutatePane(sessionID: sessionID, paneID: paneID) {
                $0.hasObservedPendingRemoteSSHProcess = true
            }
            if changed {
                commit(WorkspaceMutationEffect(remotePaneMembership: [paneID: true]))
            }
            return changed
        }

        let pendingProcessReturned =
            pane.hasObservedPendingRemoteSSHProcess
            && (liveness == .idleShell || liveness == .bridged || localShellOwnsTerminal)
        // A bridged idle sample alone can describe wrapped SSH. Require the
        // independently sampled terminal foreground to be a recognized shell.
        let confirmedProcessReturned =
            (localShellOwnsTerminal || liveness == .idleShell
                || (liveness == .bridged
                    && ShellRecognition.isRecognizedShell(foregroundCommand ?? "")))
            && (pane.remoteHost != nil || pane.remoteSSHTarget != nil
                || pane.hasConsumedManagedSSHWorkspaceOffer)
        guard pendingProcessReturned || confirmedProcessReturned else {
            return false
        }

        let changed = mutatePane(sessionID: sessionID, paneID: paneID) { pane in
            pane.remoteFileContext = nil
            pane.remoteHost = nil
            pane.remoteSSHTarget = nil
            pane.pendingRemoteSSHTarget = nil
            pane.hasObservedPendingRemoteSSHProcess = false
            pane.hasObservedRemoteSSHLogin = false
            pane.hasConsumedManagedSSHWorkspaceOffer = false
            pane.remoteWorkingDirectory = nil
            pane.remoteConnectionHealth = .active
            pane.remoteForegroundLivenessSnapshot = nil
        }
        guard changed else { return false }
        commit(WorkspaceMutationEffect(remotePaneMembership: [paneID: false]))
        return false
    }

    /// Revokes cached and in-flight remote evidence without inferring an SSH
    /// failure from a machine-wide wake or network-path change.
    public func invalidateRemoteConnectivityEvidence() {
        var affectedSessionIDs: Set<TerminalSession.ID> = []
        for groupIndex in _groups.indices {
            for sessionIndex in _groups[groupIndex].sessions.indices {
                let result = _groups[groupIndex].sessions[sessionIndex].layout
                    .invalidatingRemoteConnectivityEvidence()
                guard result.didChange else { continue }
                _groups[groupIndex].sessions[sessionIndex].layout = result.layout
                affectedSessionIDs.insert(_groups[groupIndex].sessions[sessionIndex].id)
            }
        }
        if !affectedSessionIDs.isEmpty {
            commit(WorkspaceMutationEffect(riskSessionIDs: affectedSessionIDs))
        }
    }

    public func markRemotePanesPossiblyStale() {
        guard !index.remotePaneIDs.isEmpty else {
            return
        }

        for groupIndex in _groups.indices {
            for sessionIndex in _groups[groupIndex].sessions.indices {
                let result = _groups[groupIndex].sessions[sessionIndex].layout
                    .markingRemotePanesPossiblyStale()
                guard result.didChange else {
                    continue
                }
                _groups[groupIndex].sessions[sessionIndex].layout = result.layout
            }
        }
    }

    func position(for id: TerminalSession.ID) -> SessionStoreIndex.Position? {
        index.positionsBySessionID[id]
    }

    /// Sole derived-state repair path for store mutations.
    ///
    /// Composition rules:
    /// - Synchronous, non-batching, reentrant-safe.
    /// - Multiple commits per public entry are expected (e.g. closeGroup →
    ///   closeSession×N → removeGroup; applyAgentRuntimeEvent → openDocumentPane
    ///   then later risk reclassify).
    /// - Nested public mutators that each commit are allowed; do not introduce
    ///   deferred/batched commit.
    /// - `now` is shared with reducer timestamps and DEBUG risk asserts (avoid
    ///   60s-boundary flakes).
    /// - Selection `.set` is an unconditional write.
    func commit(_ effect: WorkspaceMutationEffect, now: Date = Date()) {
        #if DEBUG
            precondition(
                !effect.needsFullRebuild
                    || (effect.unreadChange == nil && effect.riskSessionIDs.isEmpty && effect.remotePaneMembership.isEmpty),
                "Full-rebuild effects must not include incremental cache repairs"
            )
        #endif

        if effect.needsFullRebuild {
            let closedCarriers = DaemonGCPlan.closedRemoteCarrierSessionIDs(
                previous: remoteCarrierSessionIDs, groups: _groups)
            remoteCarrierSessionIDs = DaemonGCPlan.remoteCarrierSessionIDs(in: _groups)
            if !closedCarriers.isEmpty {
                remoteCarrierCloseHandler?(Array(closedCarriers))
            }
            reconcileLocalAPIAssignments()
            rebuildDerivedState(now: now)
        } else {
            applyUnreadChange(effect.unreadChange)
            for (paneID, isRemote) in effect.remotePaneMembership {
                if isRemote {
                    index.remotePaneIDs.insert(paneID)
                } else {
                    index.remotePaneIDs.remove(paneID)
                }
            }
            for sessionID in effect.riskSessionIDs {
                reclassifyRiskMembership(sessionID: sessionID)
            }
            #if DEBUG
                if !effect.riskSessionIDs.isEmpty {
                    assertQuitRiskCacheMatches(now: now)
                }
            #endif
        }

        // Every mutation of what the lift predicate reads — a pane's
        // `attentionReason` and the session roster — routes through here, so
        // this is where a workspace that just started (or stopped) needing input
        // enters or leaves the ordered lifted list. NOT every `_groups` write:
        // selection, focus, shell activity, the freshness stamp, and the
        // per-pane rename/color/mute edits all mutate `_groups` without
        // committing. A future attention write modeled on `setActivePane` would
        // therefore drift the section silently — commit it, or reconcile it
        // itself. Runs before the selection write so an observer woken by that
        // write already sees a reconciled section.
        reconcileLiftedSessionIDs()
        reconcileActionableAgentPaneIDs()
        recordLocalAPIAttentionChanges(at: now)

        if case .set(let sessionID) = effect.selection {
            // Unconditional write: same-value re-assign must still publish.
            selectedSessionID = sessionID
        }
    }

    private func rebuildDerivedState(now: Date = Date()) {
        if _groups.contains(where: { $0.automaticColor == nil }) {
            // Initialization and structural mutations already schedule consumers;
            // seed before they render so legacy groups keep their current colors.
            withSilentGroupMutation { groups in
                for index in groups.indices {
                    groups[index].rememberAutomaticColor(at: index)
                }
            }
        }
        index = SessionStoreIndex.build(from: _groups)
        unreadNotificationTotal = index.unreadNotificationTotal
        shellActivityReducer.prune(livePaneIDs: index.livePaneIDs)
        runtimeEventReducer.prune(livePaneIDs: index.livePaneIDs)
        // Same lifetime rule as the two reducers above. Pruning here rather than
        // in `updateUnansweredTurn` keeps every "this pane is gone" path — close,
        // split collapse, bulk restore — covered by one sweep. No reconcile call:
        // this runs inside `commit`, whose own `reconcileLiftedSessionIDs` has
        // not happened yet, and a dead pane's session is already gone from the
        // walk it performs.
        unansweredTurns = unansweredTurns.filter { index.livePaneIDs.contains($0.key) }

        #if DEBUG
            let allIDs = _groups.flatMap { $0.sessions.map(\.id) }
            if Set(allIDs).count == allIDs.count {
                let computedTotal = _groups.reduce(0) { total, group in
                    total + group.sessions.reduce(0) { $0 + $1.unreadNotificationCount }
                }
                assert(
                    unreadNotificationTotal == computedTotal,
                    "unreadNotificationTotal cache drift detected"
                )
            }
            assertQuitRiskCacheMatches(now: now)
        #endif

        // Prune pins to live sessions here — every structural mutation (close,
        // remove group, restore) routes through this rebuild, so no per-callsite
        // cleanup can be missed. Guarded write: @Observable fires on every set.
        if pinnedSessionIDs.contains(where: { index.positionsBySessionID[$0] == nil }) {
            pinnedSessionIDs.removeAll { index.positionsBySessionID[$0] == nil }
        }
        reconcileLiveTitleBoxes()
    }

    func recordRecentlyClosed(_ entry: RecentlyClosedWorkspace, now: Date) {
        RecentlyClosedWorkspaceReducer.recordPersisted(
            entry,
            recentlyClosed: &recentlyClosed,
            lastClosedTransient: &lastClosedTransient,
            now: now
        )
    }

    private func applyUnreadChange(_ change: WorkspaceAttentionReducer.UnreadChange?) {
        guard let change else { return }
        unreadNotificationTotal += change.newCount - change.oldCount
    }

    /// Reclassifies one session after a mutation to the fields that
    /// `SessionStoreIndex.classifySessionRisk` reads. Keeping this private beside
    /// `commit` makes the transaction entry point the only cache writer.
    private func reclassifyRiskMembership(sessionID: TerminalSession.ID) {
        guard let position = position(for: sessionID) else {
            index.durableAtRiskSessionIDs.remove(sessionID)
            index.freshnessCandidateSessionIDs.remove(sessionID)
            return
        }
        switch SessionStoreIndex.classifySessionRisk(
            _groups[position.groupIndex].sessions[position.sessionIndex]
        ) {
        case .durable:
            index.durableAtRiskSessionIDs.insert(sessionID)
            index.freshnessCandidateSessionIDs.remove(sessionID)
        case .freshnessCandidate:
            index.durableAtRiskSessionIDs.remove(sessionID)
            index.freshnessCandidateSessionIDs.insert(sessionID)
        case .safe:
            index.durableAtRiskSessionIDs.remove(sessionID)
            index.freshnessCandidateSessionIDs.remove(sessionID)
        }
    }

    func scheduleAcknowledgementForSelectedSession() {
        // The dwell can be armed without a selection change — clicking into the
        // terminal of an already-selected workspace that just started needing
        // input routes here via `setActivePane`/`focusPane`. Refreshing at the
        // one choke point every arming path shares captures the sticky before
        // the dwell can acknowledge the row out from under the reader.
        refreshAttentionSticky()

        let baseline: SelectionAcknowledgementBaseline?
        if let selectedSessionID,
            let position = position(for: selectedSessionID)
        {
            let session = _groups[position.groupIndex].sessions[position.sessionIndex]
            let activePane = session.layout.pane(id: session.activePaneID)
            baseline = SelectionAcknowledgementBaseline(
                activePaneID: session.activePaneID,
                paneUnreadCount: activePane?.unreadNotificationCount ?? 0
            )
        } else {
            baseline = nil
        }

        acknowledgementCoordinator.schedule(
            selectedSessionID: selectedSessionID,
            baseline: baseline
        ) { [weak self] selectedSessionID, baseline in
            guard let self,
                self.selectedSessionID == selectedSessionID,
                let position = self.position(for: selectedSessionID)
            else {
                return
            }

            let current = self._groups[position.groupIndex].sessions[position.sessionIndex]
            // The dwell baselined on the active pane; if the active pane changed
            // mid-dwell the baseline no longer applies, so bail.
            guard current.activePaneID == baseline.activePaneID else {
                return
            }
            let currentPane = current.layout.pane(id: current.activePaneID)
            let currentPaneUnread = currentPane?.unreadNotificationCount ?? 0
            guard currentPaneUnread <= baseline.paneUnreadCount else {
                return
            }
            // Reading a blocking prompt is not answering it. The dwell is
            // ack-on-read (ADR-0003), which fits a bell or background output —
            // seeing it IS the whole response. A `.permissionPrompt` /
            // `.userInputRequired` still blocks the agent after it has been
            // read, so passively clearing it drops the row out of Needs Input
            // while the agent sits stalled, and nothing necessarily re-asserts
            // the reason (a pending bridge permission needs no further count
            // change). Mark as seen also preserves these; actual input or the
            // deliberate Clear All Notifications escape hatch can clear them.
            guard currentPane?.attentionReason?.awaitsExplicitAnswer != true else {
                return
            }

            // Selection dwell acks the ACTIVE pane only — a sibling pane still
            // needing input keeps the workspace row loud (ADR-0003 amendment).
            // Passive, so it keeps the sticky: the row stays in Needs Input
            // until the user navigates away or evicts it deliberately.
            self.acknowledgeSession(
                id: selectedSessionID,
                releasesAttentionSticky: false,
                answersUnansweredTurn: false
            )
        }
    }
}
