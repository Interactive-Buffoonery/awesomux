import AwesoMuxBridgeProtocol
import Foundation
import Testing
@testable import AwesoMuxCore

extension RecentlyClosedWorkspaceReducerTests {
    @Test("over-depth entries stay available without mutating groups")
    func overDepthEntryIsPreservedWithoutReopen() throws {
        let groupID = UUID()
        let entry = RecentlyClosedWorkspace(
            sessionID: UUID(),
            title: "deep",
            isTitleUserEdited: false,
            agentKind: .shell,
            layout: Self.deepLayout(depth: SessionRestoreReducer.maxRestoredLayoutDepth + 1),
            activePaneID: UUID(),
            groupID: groupID,
            groupName: "main",
            groupRemote: nil,
            indexInGroup: 0,
            closedAt: Date(timeIntervalSince1970: 10)
        )
        var groups = [SessionGroup(id: groupID, name: "main", sessions: [])]
        var recentlyClosed = [entry]
        var transient: RecentlyClosedWorkspace? = entry

        let reopenedID = RecentlyClosedWorkspaceReducer.reopenMostRecentlyClosed(
            in: &groups,
            recentlyClosed: &recentlyClosed,
            lastClosedTransient: &transient,
            now: Date(timeIntervalSince1970: 11)
        )

        #expect(reopenedID == nil)
        #expect(groups[0].sessions.isEmpty)
        // Reconstruction failed: keep the exact row and LIFO order so reopen
        // remains retryable instead of silently eating the recovery entry.
        #expect(recentlyClosed == [entry])
        #expect(transient == entry)
    }

    @Test("reopen recreates a deleted remote group with its SSH target (INT-773)")
    func reopenRecreatesDeletedRemoteGroupWithTarget() throws {
        let target = RemoteTarget(user: "ed", host: "pi")!
        let pane = TerminalPane(title: "pane", workingDirectory: "~", executionPlan: .local)
        let entry = RecentlyClosedWorkspace(
            sessionID: UUID(),
            title: "workspace",
            isTitleUserEdited: false,
            agentKind: .shell,
            layout: .pane(pane),
            activePaneID: pane.id,
            groupID: UUID(),
            groupName: "remote group",
            groupRemote: target,
            indexInGroup: 0,
            closedAt: Date(timeIntervalSince1970: 10)
        )
        // The owning group was REMOVED after the close — reopen must
        // recreate it, and the recreation must carry the SSH target
        // (previously it came back silently local, INT-773).
        var groups = [SessionGroup(name: "other", sessions: [])]
        var recentlyClosed = [entry]
        var transient: RecentlyClosedWorkspace?

        _ = try #require(
            RecentlyClosedWorkspaceReducer.reopenMostRecentlyClosed(
                in: &groups,
                recentlyClosed: &recentlyClosed,
                lastClosedTransient: &transient,
                now: Date(timeIntervalSince1970: 11)
            ))

        let recreated = try #require(groups.first { $0.id == entry.groupID })
        #expect(recreated.remote == target)
    }

    @Test("reopen into a LIVE group never overwrites that group's remote")
    func reopenIntoLiveGroupLeavesItsRemoteAlone() throws {
        // Entry captured while the group was remote; the live group has since
        // been de-tagged (or re-tagged) — the live group is authoritative, the
        // stale capture must not overwrite it.
        let groupID = UUID()
        let pane = TerminalPane(title: "pane", workingDirectory: "~", executionPlan: .local)
        let entry = RecentlyClosedWorkspace(
            sessionID: UUID(),
            title: "workspace",
            isTitleUserEdited: false,
            agentKind: .shell,
            layout: .pane(pane),
            activePaneID: pane.id,
            groupID: groupID,
            groupName: "group",
            groupRemote: RemoteTarget(user: "ed", host: "old-host")!,
            indexInGroup: 0,
            closedAt: Date(timeIntervalSince1970: 10)
        )
        var groups = [SessionGroup(id: groupID, name: "group", remote: nil, sessions: [])]
        var recentlyClosed = [entry]
        var transient: RecentlyClosedWorkspace?

        _ = try #require(
            RecentlyClosedWorkspaceReducer.reopenMostRecentlyClosed(
                in: &groups,
                recentlyClosed: &recentlyClosed,
                lastClosedTransient: &transient,
                now: Date(timeIntervalSince1970: 11)
            ))

        #expect(groups[0].remote == nil)
    }

    @Test("recreate disambiguates a name collision with a live group (staging -> staging 2)")
    func reopenRecreateDisambiguatesNameCollision() throws {
        // Delete remote "staging", hand-create a LOCAL "staging", then reopen
        // the stale entry: folding into the local group by name would silently
        // re-local-ize the session (the INT-773 bug through the side door),
        // and a duplicate name breaks name-keyed session routing — so the
        // recreated group must disambiguate, mirroring the restore path.
        let target = RemoteTarget(user: "ed", host: "pi")!
        let pane = TerminalPane(title: "pane", workingDirectory: "~", executionPlan: .local)
        let entry = RecentlyClosedWorkspace(
            sessionID: UUID(),
            title: "workspace",
            isTitleUserEdited: false,
            agentKind: .shell,
            layout: .pane(pane),
            activePaneID: pane.id,
            groupID: UUID(),
            groupName: "staging",
            groupRemote: target,
            indexInGroup: 0,
            closedAt: Date(timeIntervalSince1970: 10)
        )
        let localStaging = SessionGroup(name: "staging", sessions: [])
        var groups = [localStaging]
        var recentlyClosed = [entry]
        var transient: RecentlyClosedWorkspace?

        _ = try #require(
            RecentlyClosedWorkspaceReducer.reopenMostRecentlyClosed(
                in: &groups,
                recentlyClosed: &recentlyClosed,
                lastClosedTransient: &transient,
                now: Date(timeIntervalSince1970: 11)
            ))

        let recreated = try #require(groups.first { $0.id == entry.groupID })
        #expect(recreated.name == "staging 2")
        #expect(recreated.remote == target)
        // The pre-existing local group is untouched — no session folded in,
        // no remote applied.
        let untouched = try #require(groups.first { $0.id == localStaging.id })
        #expect(untouched.name == "staging")
        #expect(untouched.remote == nil)
        #expect(untouched.sessions.isEmpty)
    }

    @Test("second entry from the same deleted group ID-folds into the recreated group, no twin")
    func reopenSecondEntryFoldsIntoRecreatedGroup() throws {
        // Pins the ordering guarantee: ID-match runs before any name logic,
        // so after the first entry recreates "staging 2" (keeping the dead
        // group's ID), the sibling entry folds into it — never a "staging 3",
        // and its own captured target is deliberately discarded in favor of
        // the recreated group's.
        let target = RemoteTarget(user: "ed", host: "pi")!
        let deadGroupID = UUID()
        func entry(_ title: String, closedAt: TimeInterval) -> RecentlyClosedWorkspace {
            let pane = TerminalPane(title: title, workingDirectory: "~", executionPlan: .local)
            return RecentlyClosedWorkspace(
                sessionID: UUID(),
                title: title,
                isTitleUserEdited: false,
                agentKind: .shell,
                layout: .pane(pane),
                activePaneID: pane.id,
                groupID: deadGroupID,
                groupName: "staging",
                groupRemote: target,
                indexInGroup: 0,
                closedAt: Date(timeIntervalSince1970: closedAt)
            )
        }
        var groups = [SessionGroup(name: "staging", sessions: [])]
        var recentlyClosed = [entry("newer", closedAt: 20), entry("older", closedAt: 10)]
        var transient: RecentlyClosedWorkspace?

        for _ in 0..<2 {
            _ = try #require(
                RecentlyClosedWorkspaceReducer.reopenMostRecentlyClosed(
                    in: &groups,
                    recentlyClosed: &recentlyClosed,
                    lastClosedTransient: &transient,
                    now: Date(timeIntervalSince1970: 30)
                ))
        }

        #expect(groups.count == 2)
        let recreated = try #require(groups.first { $0.id == deadGroupID })
        #expect(recreated.name == "staging 2")
        #expect(recreated.remote == target)
        #expect(recreated.sessions.count == 2)
    }

    @Test("captureDecision records the owning group's SSH target")
    func captureRecordsGroupRemote() {
        let target = RemoteTarget(user: "ed", host: "pi")!
        let session = TerminalSession(title: "ws", workingDirectory: "~")
        let group = SessionGroup(name: "remote group", remote: target, sessions: [session])

        let decision = RecentlyClosedWorkspaceReducer.captureDecision(
            session: session,
            group: group,
            indexInGroup: 0,
            now: Date(timeIntervalSince1970: 10)
        )

        #expect(decision.entry.groupRemote == target)
    }

    private static func deepLayout(depth: Int) -> TerminalPaneLayout {
        guard depth > 1 else {
            return .pane(TerminalPane(title: "leaf", workingDirectory: "~", executionPlan: .local))
        }
        return .split(
            TerminalSplit(
                orientation: .vertical,
                first: deepLayout(depth: depth - 1),
                second: .pane(TerminalPane(title: "leaf", workingDirectory: "~", executionPlan: .local))
            ))
    }

    @Test("reopen retains unknown generated document ownership")
    func reopenRetainsUnknownGeneratedDocumentOwnership() throws {
        let tab = DocumentPane(
            fileURL: URL(fileURLWithPath: "/tmp/future-generated.md"),
            title: "Generated Document",
            generatedDocumentKind: .unknown
        )
        let layout = TerminalPaneLayout.documentGroup(
            DocumentGroup(tabs: [tab], selectedTabID: tab.id)
        )
        var seenTerminalSessionIDs: Set<TerminalSessionID> = []
        var seenPaneIDs: Set<TerminalPane.ID> = []

        let reidentified = RecentlyClosedWorkspaceReducer.reidentifiedLayout(
            layout,
            indexHint: 0,
            seenTerminalSessionIDs: &seenTerminalSessionIDs,
            seenPaneIDs: &seenPaneIDs
        )

        let reopened = try #require(reidentified.firstDocumentGroup?.tabs.first)
        #expect(reopened.id != tab.id)
        #expect(reopened.generatedDocumentKind == .unknown)
        #expect(!reopened.isEditable)
    }

    @Test("reopen reserves a discarded daemon id before a later pane")
    func reopenReservesDiscardedDaemonID() {
        let duplicatePaneID = UUID()
        let finalPaneID = UUID()
        let firstDaemon = TerminalSessionID(rawValue: "reopen-ordering-d1")!
        let repeatedDaemon = TerminalSessionID(rawValue: "reopen-ordering-d2")!
        let panes = [
            TerminalPane(
                id: duplicatePaneID,
                terminalSessionID: firstDaemon,
                title: "x1",
                workingDirectory: "/x1",
                executionPlan: .local
            ),
            TerminalPane(
                id: duplicatePaneID,
                terminalSessionID: repeatedDaemon,
                title: "x2",
                workingDirectory: "/x2",
                executionPlan: .local
            ),
            TerminalPane(
                id: finalPaneID,
                terminalSessionID: repeatedDaemon,
                title: "y",
                workingDirectory: "/y",
                executionPlan: .local
            ),
        ]
        var seenDaemons: Set<TerminalSessionID> = []
        var seenPanes: Set<TerminalPane.ID> = []
        let result = RecentlyClosedWorkspaceReducer.reidentifiedLayout(
            Self.layout(for: panes),
            indexHint: 1,
            seenTerminalSessionIDs: &seenDaemons,
            seenPaneIDs: &seenPanes
        )
        var restored: [TerminalPane] = []
        result.forEachPane { restored.append($0) }

        #expect(restored[0].terminalSessionID == firstDaemon)
        #expect(restored[1].terminalSessionID != repeatedDaemon)
        #expect(restored[2].terminalSessionID != repeatedDaemon)
        #expect(Set(restored.map(\.terminalSessionID)).count == 3)
    }

    private static func layout(for panes: [TerminalPane]) -> TerminalPaneLayout {
        panes.dropFirst().reduce(.pane(panes[0])) { layout, pane in
            .split(TerminalSplit(orientation: .horizontal, first: layout, second: .pane(pane)))
        }
    }
}
