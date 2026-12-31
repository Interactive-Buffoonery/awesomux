import AwesoMuxBridgeProtocol
import Foundation

extension SessionStore {
    /// Sets a workspace badge without pinning its title; nil removes it and invalid input is ignored.
    @discardableResult
    public func setWorkspaceEmoji(id: TerminalSession.ID, emoji: String?) -> Bool {
        guard let position = position(for: id) else { return false }
        let validated = WorkspaceEmoji.validated(emoji)
        guard emoji == nil || validated != nil else { return false }
        guard mutableGroups[position.groupIndex].sessions[position.sessionIndex].emoji != validated else { return true }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex].emoji = validated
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
        var session = mutableGroups[position.groupIndex].sessions[position.sessionIndex]
        let outcome = WorkspaceAttentionReducer.updatePane(
            &session,
            paneID: session.activePaneID,
            update: WorkspaceAttentionReducer.SessionUpdate(title: title),
            now: now
        )
        guard outcome.didMutate else { return }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
        commit(WorkspaceMutationEffect(unreadChange: outcome.unreadChange), now: now)
    }

    public func recordRecentTerminalLink(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        value: String
    ) {
        guard let position = position(for: sessionID),
            let session = PaneLayoutReducer.recordRecentTerminalLink(
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex],
                paneID: paneID,
                value: value
            )
        else {
            return
        }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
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
            mutableGroups[position.groupIndex].sessions[position.sessionIndex]
                .notificationsMuted != muted
        else {
            return true
        }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex]
            .notificationsMuted = muted
        return true
    }

    /// All workspaces with per-workspace notification mute enabled, in sidebar
    /// order — feeds the Settings → Notifications muted-workspace list.
    public var mutedNotificationSessions: [TerminalSession] {
        mutableGroups.flatMap(\.sessions).filter(\.notificationsMuted)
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
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex],
                paneID: paneID,
                title: title
            )
        else {
            return false
        }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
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
                in: mutableGroups[position.groupIndex].sessions[position.sessionIndex],
                paneID: paneID
            )
        else {
            return false
        }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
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
        let currentSession = mutableGroups[position.groupIndex].sessions[position.sessionIndex]
        guard currentSession.layout.pane(id: paneID) != nil else { return false }
        // Reducer returns nil when nothing changed — skip churn but still report success.
        if let updated = PaneLayoutReducer.setPaneColor(
            in: currentSession,
            paneID: paneID,
            color: color
        ) {
            mutableGroups[position.groupIndex].sessions[position.sessionIndex] = updated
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
        var session = mutableGroups[position.groupIndex].sessions[position.sessionIndex]
        let outcome = WorkspaceAttentionReducer.recordOutputNotification(
            &session, paneID: paneID, reason: reason, observedAt: observedAt, canNotify: canNotify)
        if outcome.didMutate {
            mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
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
        var session = mutableGroups[position.groupIndex].sessions[position.sessionIndex]
        let outcome = WorkspaceAttentionReducer.updatePermissionPromptAttention(
            &session,
            paneID: paneID,
            countDelta: countDelta,
            hasPending: hasPending
        )
        guard outcome.didMutate else { return }
        mutableGroups[position.groupIndex].sessions[position.sessionIndex] = session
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
}
