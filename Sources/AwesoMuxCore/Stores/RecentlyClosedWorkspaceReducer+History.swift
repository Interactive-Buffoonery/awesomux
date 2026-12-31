import AwesoMuxBridgeProtocol
import Foundation

extension RecentlyClosedWorkspaceReducer {
    static let maxRecentlyClosed: Int = 20
    // 24h, not longer: closed-workspace paths are a disclosure surface
    // (Time Machine, Spotlight, sysdiagnose). See ADR 0015.
    static let recentlyClosedTTL: TimeInterval = 24 * 60 * 60

    struct CaptureDecision: Sendable {
        var entry: RecentlyClosedWorkspace
        var shouldPersist: Bool
    }

    static func captureDecision(
        session: TerminalSession,
        group: SessionGroup,
        indexInGroup: Int,
        now: Date
    ) -> CaptureDecision {
        var capturedSession = session
        if let layout = session.layout.removingBrowserOnlyGroups() {
            capturedSession.layout = layout
        }
        let activeWorkingDirectory =
            capturedSession.activePane?.workingDirectory
            ?? capturedSession.workingDirectory
        let title =
            capturedSession.syntheticTitle?.canonicalTitle
            ?? RecentlyClosedWorkspaceTitleResolver.resolvedTitle(
                title: capturedSession.title,
                isTitleUserEdited: capturedSession.isTitleUserEdited,
                agentKind: capturedSession.activeAgentKind,
                workingDirectory: activeWorkingDirectory
            )
        let entry = RecentlyClosedWorkspace(
            sessionID: capturedSession.id,
            title: title,
            syntheticTitle: capturedSession.syntheticTitle,
            isTitleUserEdited: capturedSession.isTitleUserEdited,
            emoji: capturedSession.emoji,
            agentKind: capturedSession.activeAgentKind,
            moveOrigin: capturedSession.moveOrigin,
            layout: capturedSession.layout,
            activePaneID: capturedSession.activePaneID,
            groupID: group.id,
            groupName: group.name,
            groupRemote: group.remote,
            indexInGroup: indexInGroup,
            closedAt: now
        )
        return CaptureDecision(entry: entry, shouldPersist: isWorthRecording(capturedSession))
    }

    static func recordPersisted(
        _ entry: RecentlyClosedWorkspace,
        recentlyClosed: inout [RecentlyClosedWorkspace],
        lastClosedTransient: inout RecentlyClosedWorkspace?,
        now: Date
    ) {
        prune(
            recentlyClosed: &recentlyClosed,
            lastClosedTransient: &lastClosedTransient,
            now: now
        )
        recentlyClosed.insert(entry, at: 0)
        if recentlyClosed.count > maxRecentlyClosed {
            recentlyClosed.removeLast(recentlyClosed.count - maxRecentlyClosed)
        }
    }

    static func prune(
        recentlyClosed: inout [RecentlyClosedWorkspace],
        lastClosedTransient: inout RecentlyClosedWorkspace?,
        now: Date
    ) {
        let cutoff = now.addingTimeInterval(-recentlyClosedTTL)
        recentlyClosed.removeAll { $0.closedAt < cutoff }
        if let transient = lastClosedTransient, transient.closedAt < cutoff {
            lastClosedTransient = nil
        }
    }

    @discardableResult
    static func reopenMostRecentlyClosed(
        in groups: inout [SessionGroup],
        recentlyClosed: inout [RecentlyClosedWorkspace],
        lastClosedTransient: inout RecentlyClosedWorkspace?,
        now: Date
    ) -> TerminalSession.ID? {
        prune(
            recentlyClosed: &recentlyClosed,
            lastClosedTransient: &lastClosedTransient,
            now: now
        )
        let entry: RecentlyClosedWorkspace
        switch (lastClosedTransient, recentlyClosed.first) {
        case (nil, nil):
            return nil
        case let (.some(transient), nil):
            entry = transient
        case let (nil, .some(persisted)):
            entry = persisted
        case let (.some(transient), .some(persisted)):
            entry = transient.closedAt >= persisted.closedAt ? transient : persisted
        }
        return commitReopen(
            entry: entry,
            into: &groups,
            recentlyClosed: &recentlyClosed,
            lastClosedTransient: &lastClosedTransient
        )
    }

    /// Reopen a specific recently-closed workspace chosen by the user (e.g. the
    /// Dock "Recent Workspaces" submenu). The passed `entry` carries the full
    /// snapshot used to rebuild the workspace; the row it drains is located by
    /// identity fields `(sessionID, closedAt)` (see `drain`). Returns nil when
    /// the entry is no longer present — already reopened, or TTL-pruned between
    /// menu build and selection — or when reconstruction fails (the row stays
    /// so the user can retry after fixing the tree).
    @discardableResult
    static func reopen(
        entry: RecentlyClosedWorkspace,
        in groups: inout [SessionGroup],
        recentlyClosed: inout [RecentlyClosedWorkspace],
        lastClosedTransient: inout RecentlyClosedWorkspace?,
        now: Date
    ) -> TerminalSession.ID? {
        prune(
            recentlyClosed: &recentlyClosed,
            lastClosedTransient: &lastClosedTransient,
            now: now
        )
        guard
            contains(
                entry: entry,
                recentlyClosed: recentlyClosed,
                lastClosedTransient: lastClosedTransient
            )
        else {
            return nil
        }
        return commitReopen(
            entry: entry,
            into: &groups,
            recentlyClosed: &recentlyClosed,
            lastClosedTransient: &lastClosedTransient
        )
    }

    static func provisionallyReopen(
        entry: RecentlyClosedWorkspace,
        in groups: inout [SessionGroup],
        recentlyClosed: inout [RecentlyClosedWorkspace],
        lastClosedTransient: inout RecentlyClosedWorkspace?,
        now: Date
    ) -> TerminalSession.ID? {
        prune(
            recentlyClosed: &recentlyClosed,
            lastClosedTransient: &lastClosedTransient,
            now: now
        )
        guard
            contains(
                entry: entry,
                recentlyClosed: recentlyClosed,
                lastClosedTransient: lastClosedTransient
            )
        else { return nil }
        return insertReopened(entry: entry, into: &groups)
    }

    /// Reconstruct into a candidate tree first; only drain the recovery row
    /// after a successful insert. A rejected deep/document-only entry must stay
    /// available rather than vanishing from both reopen tiers.
    private static func commitReopen(
        entry: RecentlyClosedWorkspace,
        into groups: inout [SessionGroup],
        recentlyClosed: inout [RecentlyClosedWorkspace],
        lastClosedTransient: inout RecentlyClosedWorkspace?
    ) -> TerminalSession.ID? {
        var candidateGroups = groups
        guard let reopenedID = insertReopened(entry: entry, into: &candidateGroups) else {
            return nil
        }
        guard
            drain(
                entry: entry,
                recentlyClosed: &recentlyClosed,
                lastClosedTransient: &lastClosedTransient
            )
        else {
            return nil
        }
        groups = candidateGroups
        return reopenedID
    }

    static func contains(
        entry: RecentlyClosedWorkspace,
        recentlyClosed: [RecentlyClosedWorkspace],
        lastClosedTransient: RecentlyClosedWorkspace?
    ) -> Bool {
        if let transient = lastClosedTransient, isSameEntry(transient, entry) {
            return true
        }
        return recentlyClosed.contains { isSameEntry($0, entry) }
    }

    /// Remove `entry` from both reopen tiers by exact equality. Returns whether
    /// anything was removed, so the targeted reopen can detect an entry that
    /// vanished between menu build and selection.
    @discardableResult
    private static func drain(
        entry: RecentlyClosedWorkspace,
        recentlyClosed: inout [RecentlyClosedWorkspace],
        lastClosedTransient: inout RecentlyClosedWorkspace?
    ) -> Bool {
        // Match on identity fields (sessionID + closedAt), not full-value `==`.
        // RecentlyClosedWorkspace equality walks TerminalPane ==, which excludes
        // per-pane backend daemon identity, so full-value matching can't tell two
        // rows apart by daemon and could drain the wrong one. At most one reopen
        // entry shares a sessionID at a time (reopen drains before restore; every
        // re-close recaptures with a new closedAt), so (sessionID, closedAt)
        // picks exactly the chosen row in all real data. Removing a single row also keeps a twin's daemon reachable
        // (DaemonGCPlan keys on terminalSessionID).
        //
        // A corrupted snapshot with two rows sharing BOTH sessionID and
        // closedAt but pointing at different daemons would still be ambiguous.
        // That needs a stable per-entry id + a Codable migration — add it if such
        // corruption ever shows up; unreachable from normal closes today.
        var removed = false
        if let transient = lastClosedTransient, Self.isSameEntry(transient, entry) {
            lastClosedTransient = nil
            removed = true
        }
        if let index = recentlyClosed.firstIndex(where: { Self.isSameEntry($0, entry) }) {
            recentlyClosed.remove(at: index)
            removed = true
        }
        return removed
    }

    private static func isSameEntry(
        _ lhs: RecentlyClosedWorkspace,
        _ rhs: RecentlyClosedWorkspace
    ) -> Bool {
        lhs.sessionID == rhs.sessionID && lhs.closedAt == rhs.closedAt
    }
}
