import AwesoMuxBridgeProtocol
import Foundation

struct WorkspaceAttentionReducer: Sendable {
    struct SessionUpdate: Sendable {
        var title: String?
        var workingDirectory: String?
        var agentKind: AgentKind?
        /// Provenance for a non-nil `agentKind`: did the runtime-event stream
        /// produce this kind (hooks — authoritative against other providers'
        /// streams), or was it claimed from scraped viewport text (a guess that
        /// must yield to the first genuine event)? `nil` leaves the pane's
        /// current provenance untouched.
        var agentKindIsRuntimeEstablished: Bool?
        var agentState: AgentState?
        var agentExecutionState: AgentExecutionState?
        var attentionReason: AttentionReason?
        var clearsAttention: Bool
        /// True only when the producer KNOWS the prompt is resolved or
        /// unanswerable — the user typed the answer into the pane
        /// (`markNeedsAttentionPromptAnswered`), or the agent that raised it
        /// announced `sessionEnd`. Everything else merely infers the clear from
        /// the terminal going quiet, and inference must not retract a reason
        /// that `awaitsExplicitAnswer` — see the guard in `updatePane`.
        var attentionClearIsAuthoritative: Bool
        var clearsUnreadNotifications: Bool
        var unreadNotificationDelta: Int

        init(
            title: String? = nil,
            workingDirectory: String? = nil,
            agentKind: AgentKind? = nil,
            agentKindIsRuntimeEstablished: Bool? = nil,
            agentState: AgentState? = nil,
            agentExecutionState: AgentExecutionState? = nil,
            attentionReason: AttentionReason? = nil,
            clearsAttention: Bool = false,
            attentionClearIsAuthoritative: Bool = false,
            clearsUnreadNotifications: Bool = false,
            unreadNotificationDelta: Int = 0
        ) {
            self.title = title
            self.workingDirectory = workingDirectory
            self.agentKind = agentKind
            self.agentKindIsRuntimeEstablished = agentKindIsRuntimeEstablished
            self.agentState = agentState
            self.agentExecutionState = agentExecutionState
            self.attentionReason = attentionReason
            self.clearsAttention = clearsAttention
            self.attentionClearIsAuthoritative = attentionClearIsAuthoritative
            self.clearsUnreadNotifications = clearsUnreadNotifications
            self.unreadNotificationDelta = unreadNotificationDelta
        }
    }

    struct UnreadChange: Equatable, Sendable {
        var oldCount: Int
        var newCount: Int
    }

    /// Result of `updatePane`: the unread delta (if any) plus whether ANY field
    /// actually changed value. `didMutate` is what lets the store skip writing
    /// the reducer's output back into `mutableGroups` (and skip the @Observable
    /// publish that write triggers) for a same-state repeat — see
    /// `SessionStore.applyPaneUpdate`.
    struct PaneUpdateOutcome: Equatable, Sendable {
        var unreadChange: UnreadChange?
        /// True when any field of the session or its panes was written —
        /// including a due heartbeat refresh. False means the caller must not
        /// touch `mutableGroups` (no @Observable publish) and may skip risk
        /// reclassification.
        var didMutate: Bool
    }

    /// Bells and desktop notifications have no request identity: one pending credit,
    /// with a ten-second quiet gap before a seen burst may notify again.
    static func recordOutputNotification(
        _ session: inout TerminalSession,
        paneID: TerminalPane.ID,
        reason: AttentionReason,
        observedAt: TimeInterval,
        canNotify: Bool
    ) -> PaneUpdateOutcome {
        let oldCount = session.unreadNotificationCount
        guard reason == .bell || reason == .desktopNotification,
            observedAt.isFinite,
            var pane = session.layout.pane(id: paneID),
            observedAt >= (pane.lastOutputNotificationAt ?? -.infinity)
        else { return PaneUpdateOutcome(unreadChange: nil, didMutate: false) }
        // Ghostty already spaces identical desktop callbacks five seconds apart.
        // No request IDs; ten seconds quiet separates bursts until the protocol supplies identity.
        let quiet = observedAt - (pane.lastOutputNotificationAt ?? -.infinity) >= 10
        pane.lastOutputNotificationAt = observedAt
        var changed = false
        if observedAt > (pane.outputNotificationSeenAt ?? -.infinity),
            canNotify, quiet, pane.unreadOutputNotificationReason == nil,
            pane.attentionReason?.awaitsExplicitAnswer != true
        {
            pane.unreadOutputNotificationReason = reason
            pane.unreadNotificationCount += 1
            _ = pane.applyAttentionReasonWithoutDowngrade(reason)
            changed = true
        }
        session.layout = session.layout.replacingPane(id: paneID, with: .pane(pane)) ?? session.layout
        return PaneUpdateOutcome(
            unreadChange: unreadChange(from: oldCount, to: session.unreadNotificationCount), didMutate: changed)
    }

    /// Acknowledges a single pane — drops its unread badge and attention. The
    /// selection-dwell ack and the per-row ⌘K clear the *active* pane only, so a
    /// sibling pane still needing input keeps the workspace row loud (ADR-0003
    /// amendment).
    static func acknowledgePane(
        _ session: inout TerminalSession,
        paneID: TerminalPane.ID
    ) -> UnreadChange? {
        let oldUnreadCount = session.unreadNotificationCount
        session.layout = session.layout.mappingPanes { pane in
            guard pane.id == paneID else { return pane }
            var pane = pane
            pane.outputNotificationSeenAt = ProcessInfo.processInfo.systemUptime
            pane.unreadNotificationCount = 0
            pane.attentionReason = nil
            return pane
        }
        return unreadChange(from: oldUnreadCount, to: session.unreadNotificationCount)
    }

    static func markPaneSeen(
        _ session: inout TerminalSession,
        paneID: TerminalPane.ID
    ) -> UnreadChange? {
        let oldUnreadCount = session.unreadNotificationCount
        session.layout = session.layout.mappingPanes { pane in
            guard pane.id == paneID else { return pane }
            var pane = pane
            pane.outputNotificationSeenAt = ProcessInfo.processInfo.systemUptime
            pane.unreadNotificationCount = 0
            if pane.attentionReason?.awaitsExplicitAnswer != true { pane.attentionReason = nil }
            return pane
        }
        return unreadChange(from: oldUnreadCount, to: session.unreadNotificationCount)
    }

    /// Mirrors the live bridge permission queue into persistent pane chrome
    /// without clearing unrelated notification counts. Permission prompts add
    /// one unread unit each; draining removes only those units, and clears the
    /// reason only when it is still the bridge-owned reason.
    static func updatePermissionPromptAttention(
        _ session: inout TerminalSession,
        paneID: TerminalPane.ID,
        countDelta: Int,
        hasPending: Bool
    ) -> PaneUpdateOutcome {
        let oldUnreadCount = session.unreadNotificationCount
        guard var pane = session.layout.pane(id: paneID) else {
            return PaneUpdateOutcome(unreadChange: nil, didMutate: false)
        }
        var didMutate = false

        let previousPending = pane.pendingPermissionPromptCount
        let nextPending = max(0, previousPending + countDelta)
        let seenPending = max(0, previousPending - pane.unreadPermissionPromptCount)
        // Count-only removals cannot identify an expired request; retire seen credits first.
        // Unread can conservatively persist until seen or drained; exact attribution needs request IDs.
        let unreadDelta =
            nextPending > previousPending
            ? nextPending - previousPending
            : -max(0, previousPending - nextPending - seenPending)
        let unreadPermissionCount = max(0, pane.unreadPermissionPromptCount + unreadDelta)
        if previousPending != nextPending || pane.unreadPermissionPromptCount != unreadPermissionCount {
            pane.pendingPermissionPromptCount = nextPending
            didMutate = true
        }
        let unreadNotificationCount = max(0, pane.unreadNotificationCount + unreadDelta)
        if pane.unreadNotificationCount != unreadNotificationCount {
            pane.unreadNotificationCount = unreadNotificationCount
            didMutate = true
        }
        pane.unreadPermissionPromptCount = unreadPermissionCount
        if hasPending {
            if pane.attentionReason != .permissionPrompt {
                pane.attentionReason = .permissionPrompt
                didMutate = true
            }
        } else if pane.attentionReason == .permissionPrompt {
            pane.attentionReason = pane.unreadOutputNotificationReason
            didMutate = true
        }

        if didMutate {
            session.layout =
                session.layout.replacingPane(id: paneID, with: .pane(pane))
                ?? session.layout
        }
        return PaneUpdateOutcome(
            unreadChange: unreadChange(from: oldUnreadCount, to: session.unreadNotificationCount),
            didMutate: didMutate
        )
    }

    /// Legacy explicit dismissal clears every reason and unread badge in one workspace.
    /// Mark-as-seen uses the narrower reducer and preserves explicit requests.
    static func acknowledgeAllPanes(in session: inout TerminalSession) -> UnreadChange? {
        let oldUnreadCount = session.unreadNotificationCount
        session.layout = session.layout.mappingPanes { pane in
            var pane = pane
            pane.outputNotificationSeenAt = ProcessInfo.processInfo.systemUptime
            pane.unreadNotificationCount = 0
            pane.attentionReason = nil
            return pane
        }
        return unreadChange(from: oldUnreadCount, to: session.unreadNotificationCount)
    }

    /// The all-workspaces escape hatch ("Clear All Notifications"): clears every
    /// pane in every session, including stale requests. It never decides provider permissions.
    static func acknowledgeAllSessions(in groups: inout [SessionGroup]) {
        for groupIndex in groups.indices {
            for sessionIndex in groups[groupIndex].sessions.indices {
                groups[groupIndex].sessions[sessionIndex].layout =
                    groups[groupIndex].sessions[sessionIndex].layout.mappingPanes { pane in
                        var pane = pane
                        pane.outputNotificationSeenAt = ProcessInfo.processInfo.systemUptime
                        pane.unreadNotificationCount = 0
                        pane.attentionReason = nil
                        return pane
                    }
            }
        }
    }

    /// Clears a leftover `.error` execution state on the given pane (or, when
    /// `paneID` is nil, every pane). Returns whether anything changed.
    static func clearStaleErrorIfPresent(
        _ session: inout TerminalSession,
        paneID: TerminalPane.ID?,
        now: Date
    ) -> Bool {
        var didChange = false
        session.layout = session.layout.mappingPanes { pane in
            guard paneID == nil || pane.id == paneID else { return pane }
            guard pane.agentExecutionState == .error else { return pane }
            var pane = pane
            pane.agentExecutionState = .idle
            pane.lastAgentStateChangeAt = now
            didChange = true
            return pane
        }
        return didChange
    }

    /// Records that a pane's process exited with an error. The attention lands on
    /// `paneID` — the held-dead pane when one exists, else the active
    /// pane. A non-focused terminal also gets an unread badge so the workspace
    /// row surfaces the failure.
    static func recordPaneExitError(
        _ session: inout TerminalSession,
        paneID: TerminalPane.ID,
        terminalIsFocused: Bool
    ) -> UnreadChange? {
        let oldUnreadCount = session.unreadNotificationCount
        session.layout = session.layout.mappingPanes { pane in
            guard pane.id == paneID else { return pane }
            var pane = pane
            let enteringNeedsAttention =
                pane.agentExecutionState != .error
                && pane.attentionReason == nil
            if enteringNeedsAttention && !terminalIsFocused {
                pane.unreadNotificationCount += 1
            }
            // Guard on `attentionReason == nil` so a live prompt (e.g. a
            // permission request the user still needs to answer) isn't silently
            // overwritten by `.processError`.
            if enteringNeedsAttention {
                pane.attentionReason = .processError
            }
            return pane
        }
        return unreadChange(from: oldUnreadCount, to: session.unreadNotificationCount)
    }

    static func unreadChange(from old: Int, to new: Int) -> UnreadChange? {
        guard old != new else { return nil }
        return UnreadChange(oldCount: old, newCount: new)
    }
}
