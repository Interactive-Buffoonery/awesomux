import AwesoMuxBridgeProtocol
import Foundation

public struct WorkspaceNotificationTracker: Sendable {
    // Baselines are tracked PER PANE: a session-level baseline is
    // lossy when one pane is acknowledged (−1) while a sibling goes unread (+1)
    // — the session total is unchanged and the sibling's attention is missed.
    // The session sum is for badge DISPLAY only, never the fire/no-fire decision.
    private var unreadCountsByPaneID: [TerminalPane.ID: Int]
    private let policy: WorkspaceNotificationPolicy
    private var permissionDeadlines: [TerminalPane.ID: Date] = [:]
    public var nextNotificationDeadline: Date? { permissionDeadlines.values.min() }

    public init(
        groups: [SessionGroup] = [],
        policy: WorkspaceNotificationPolicy = WorkspaceNotificationPolicy()
    ) {
        unreadCountsByPaneID = Self.unreadCountsByPaneID(in: groups)
        self.policy = policy
    }

    public mutating func reset(groups: [SessionGroup]) {
        unreadCountsByPaneID = Self.unreadCountsByPaneID(in: groups)
        permissionDeadlines.removeAll()
    }

    private struct PendingEmission {
        let session: TerminalSession
        let groupName: String
        var kind: WorkspaceNotificationEvent.Kind
    }

    private struct DeliveryOptions {
        let outputMarksNeedsAttention: Bool
        let notifyOnNeedsAttention: Bool
        let notifyOnTurnDone: Bool
        let turnDoneAlertsWhenFocused: Bool
        let now: Date
    }

    public mutating func notificationEvents(
        afterUpdating groups: [SessionGroup],
        selectedSessionID: TerminalSession.ID?,
        isAppActive: Bool = true,
        outputMarksNeedsAttention: Bool = true,
        notifyOnNeedsAttention: Bool = true,
        notifyOnTurnDone: Bool = false,
        turnDoneAlertsWhenFocused: Bool = false,
        now: Date = Date()
    ) -> [WorkspaceNotificationEvent] {
        // One banner per workspace. We collect the first pane in each
        // session that crosses its own baseline, then emit one event per session.
        var firingSessionIDs = Set<TerminalSession.ID>()
        var pendingEmissions: [PendingEmission] = []
        var seenPaneIDs = Set<TerminalPane.ID>()
        var deferredPaneIDs = Set<TerminalPane.ID>()

        let options = DeliveryOptions(
            outputMarksNeedsAttention: outputMarksNeedsAttention, notifyOnNeedsAttention: notifyOnNeedsAttention,
            notifyOnTurnDone: notifyOnTurnDone, turnDoneAlertsWhenFocused: turnDoneAlertsWhenFocused, now: now)
        for group in groups {
            for session in group.sessions {
                let focusContext = policy.focusContext(
                    isSelectedWorkspace: session.id == selectedSessionID,
                    isAppActive: isAppActive
                )

                for pane in session.panes {
                    seenPaneIDs.insert(pane.id)

                    guard
                        let kind = notificationKind(
                            for: pane, muted: session.notificationsMuted,
                            focusContext: focusContext, options: options, deferredPaneIDs: &deferredPaneIDs)
                    else { continue }
                    if firingSessionIDs.insert(session.id).inserted {
                        pendingEmissions.append(PendingEmission(session: session, groupName: group.name, kind: kind))
                    } else if kind == .needsAttention,
                        let index = pendingEmissions.firstIndex(where: {
                            $0.session.id == session.id
                        })
                    {
                        // A louder sibling crossed after the first pane already
                        // seeded a quieter turn-done kind for this workspace.
                        // Upgrade so "needs-attention wins" holds regardless of
                        // pane tree order — not just when the attention pane is
                        // reached first.
                        pendingEmissions[index].kind = .needsAttention
                    }
                }
            }
        }

        for paneID in Array(unreadCountsByPaneID.keys) where !seenPaneIDs.contains(paneID) {
            unreadCountsByPaneID.removeValue(forKey: paneID)
        }

        // A sibling's attention banner already covers this workspace. A turn-done
        // banner does not: the pending permission still needs its own alert.
        for emission in pendingEmissions where emission.kind == .needsAttention {
            for pane in emission.session.panes where deferredPaneIDs.remove(pane.id) != nil {
                unreadCountsByPaneID[pane.id] = pane.unreadNotificationCount
            }
        }
        permissionDeadlines = permissionDeadlines.filter { deferredPaneIDs.contains($0.key) }

        return events(for: pendingEmissions, in: groups)
    }

    private mutating func notificationKind(
        for pane: TerminalPane, muted: Bool, focusContext: WorkspaceNotificationPolicy.FocusContext,
        options: DeliveryOptions, deferredPaneIDs: inout Set<TerminalPane.ID>
    ) -> WorkspaceNotificationEvent.Kind? {
        let previousCount = unreadCountsByPaneID[pane.id] ?? 0
        let currentCount = pane.unreadNotificationCount

        // Muted workspaces swallow banners rather than defer them:
        // advance the baseline so unmuting later doesn't burst-fire
        // banners for attention that arrived while muted.
        // The sidebar rollup still shows the unread state, so
        // nothing is silently lost — it's just not interruptive.
        if muted {
            unreadCountsByPaneID[pane.id] = currentCount
            return nil
        }

        let attentionEligible = policy.isAttentionEligible(
            attentionReason: pane.attentionReason,
            outputMarksNeedsAttention: options.outputMarksNeedsAttention
        )

        // Turn-end (.waiting, no blocking prompt) is opt-in and,
        // unless the focused sub-option is on, fires only for a
        // workspace you are not currently looking at — the in-app
        // chrome already carries a focused turn-end.
        let turnDoneFocusOK =
            focusContext != .selectedWorkspaceActive
            || options.turnDoneAlertsWhenFocused
        let waitingTurnCompletionCanNotify =
            options.notifyOnTurnDone
            && pane.agentExecutionState == .waiting
            && pane.attentionReason == nil
            && options.outputMarksNeedsAttention
            && turnDoneFocusOK

        // Agent `done`/`error` deliberately never reach Notification
        // Center: completion is not an interruption, and errors
        // already have loud in-app chrome.
        if !attentionEligible && !waitingTurnCompletionCanNotify {
            // Pane is no longer notification-eligible (e.g. acked into
            // .running). Reset its baseline so a later attention
            // episode starts from zero.
            unreadCountsByPaneID[pane.id] = currentCount
            return nil
        }

        // Gate the needs-attention channel on its own toggle so the
        // tracker's fire/kind decision matches what the bridge will
        // actually deliver. A needs-attention pane the user has
        // toggled off must not (a) claim the workspace banner as
        // `.needsAttention` only for `shouldDeliver` to drop it, nor
        // (b) advance its baseline and starve a deliverable turn-done
        // sibling. Attention eligibility alone knows
        // `attentionReason != nil`, not the toggle.
        let needsAttentionCanNotify =
            attentionEligible
            && focusContext != .selectedWorkspaceActive
            && options.notifyOnNeedsAttention
        if needsAttentionCanNotify || waitingTurnCompletionCanNotify,
            currentCount > previousCount
        {
            // Codex fires PermissionRequest before automatic review as
            // well as human approval. Give short-lived requests time to
            // resolve, without guessing which reviewer will handle them.
            if needsAttentionCanNotify, pane.agentKind == .codex,
                pane.attentionReason == .permissionPrompt
            {
                let deadline = permissionDeadlines[pane.id] ?? options.now.addingTimeInterval(10)
                if options.now < deadline {
                    permissionDeadlines[pane.id] = deadline
                    deferredPaneIDs.insert(pane.id)
                    return nil
                }
            }
            // A single banner covers every pane that crossed its
            // baseline. Advance them all to avoid a repeat banner.
            // The sidebar still shows unread siblings.
            unreadCountsByPaneID[pane.id] = currentCount
            return needsAttentionCanNotify ? .needsAttention : .turnDone
        } else {
            // Hold the baseline so a deferred banner re-surfaces on a
            // later focus-loss re-evaluation.
            unreadCountsByPaneID[pane.id] = previousCount
        }
        return nil
    }

    private func events(for pendingEmissions: [PendingEmission], in groups: [SessionGroup]) -> [WorkspaceNotificationEvent] {
        guard !pendingEmissions.isEmpty else {
            return []
        }

        // Disambiguation needs the full session set to detect collisions, so the
        // map is built across all groups — but only now that a banner is firing.
        let displayContextBySessionID = WorkspaceNotificationEvent.displayContextsBySessionID(in: groups)

        return pendingEmissions.map { emission in
            WorkspaceNotificationEvent(
                sessionID: emission.session.id,
                title: emission.session.title,
                groupName: emission.groupName,
                workingDirectory: emission.session.workingDirectory,
                displayContext: displayContextBySessionID[emission.session.id],
                // The loudest pane's kind, so the one-per-workspace banner icon
                // matches the sidebar rollup badge rather than whichever pane
                // happened to cross its baseline first in tree order.
                agentKind: emission.session.agentRollup().winningAgentKind,
                unreadNotificationCount: emission.session.unreadNotificationCount,
                kind: emission.kind
            )
        }
    }

    private static func unreadCountsByPaneID(in groups: [SessionGroup]) -> [TerminalPane.ID: Int] {
        var unreadCountsByPaneID: [TerminalPane.ID: Int] = [:]
        for group in groups {
            for session in group.sessions {
                session.forEachPane { pane in
                    unreadCountsByPaneID[pane.id] = pane.unreadNotificationCount
                }
            }
        }
        return unreadCountsByPaneID
    }
}
