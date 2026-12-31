import AwesoMuxBridgeProtocol
import Foundation
import Testing
@testable import AwesoMuxCore

@Suite("RecentlyClosedWorkspaceReducer")
struct RecentlyClosedWorkspaceReducerTests {

    @Test("reopen remaps unique document and active references after a live collision")
    func reopenRemapsUniquePaneReferences() throws {
        let groupID = UUID()
        let collidingID = UUID()
        let livePane = TerminalPane(id: collidingID, title: "live", workingDirectory: "/live", executionPlan: .local)
        let liveSession = TerminalSession(
            title: "live",
            workingDirectory: "/live",
            layout: .pane(livePane),
            activePaneID: livePane.id
        )
        let closedPane = TerminalPane(id: collidingID, title: "closed", workingDirectory: "/closed", executionPlan: .local)
        let document = DocumentPane(
            fileURL: URL(fileURLWithPath: "/tmp/reopen-unique.md"),
            title: "reopen-unique.md",
            associatedTerminalPaneID: collidingID
        )
        let entry = RecentlyClosedWorkspace(
            sessionID: UUID(),
            title: "closed",
            isTitleUserEdited: false,
            agentKind: .shell,
            layout: .split(
                TerminalSplit(
                    orientation: .horizontal,
                    first: .documentGroup(DocumentGroup(tabs: [document], selectedTabID: document.id)),
                    second: .pane(closedPane)
                )),
            activePaneID: collidingID,
            groupID: groupID,
            groupName: "main",
            groupRemote: nil,
            indexInGroup: 1,
            closedAt: Date(timeIntervalSince1970: 10)
        )
        var groups = [SessionGroup(id: groupID, name: "main", sessions: [liveSession])]
        var recentlyClosed = [entry]
        var transient: RecentlyClosedWorkspace?

        let reopenedID = try #require(
            RecentlyClosedWorkspaceReducer.reopenMostRecentlyClosed(
                in: &groups,
                recentlyClosed: &recentlyClosed,
                lastClosedTransient: &transient,
                now: Date(timeIntervalSince1970: 11)
            ))
        let reopened = try #require(groups[0].sessions.first { $0.id == reopenedID })
        let reopenedPane = try #require(reopened.layout.firstPane)

        #expect(reopenedPane.id != collidingID)
        #expect(reopened.activePaneID == reopenedPane.id)
        #expect(reopened.layout.firstDocumentGroup?.selectedTab?.associatedTerminalPaneID == reopenedPane.id)
    }

    @Test("reopen preserves each pane daemon and metadata for reattach", arguments: [false, true])
    func reopenPreservesTerminalSessionIDForDaemonReattach(split: Bool) throws {
        let groupID = UUID()
        let sessionID = TerminalSessionID(rawValue: "int-578-daemon")!
        let metadata = TerminalBackendMetadata(rawValue: "backend-state")
        let pane = TerminalPane(
            terminalSessionID: sessionID,
            terminalBackendMetadata: metadata,
            title: "pane",
            workingDirectory: "/work",
            executionPlan: .local
        )
        let sibling = TerminalPane(
            terminalSessionID: TerminalSessionID(rawValue: "int-578-split-b")!,
            terminalBackendMetadata: TerminalBackendMetadata(rawValue: "meta-b"), title: "b", workingDirectory: "/b", executionPlan: .local)
        let entry = RecentlyClosedWorkspace(
            sessionID: UUID(),
            title: "workspace",
            isTitleUserEdited: true,
            agentKind: .codex,
            layout: split ? .split(TerminalSplit(orientation: .vertical, first: .pane(pane), second: .pane(sibling))) : .pane(pane),
            activePaneID: pane.id,
            groupID: groupID,
            groupName: "main",
            groupRemote: nil,
            indexInGroup: 0,
            closedAt: Date(timeIntervalSince1970: 10)
        )
        var groups = [SessionGroup(id: groupID, name: "main", sessions: [])]
        var recentlyClosed = [entry]
        var transient: RecentlyClosedWorkspace? = entry

        _ = try #require(
            RecentlyClosedWorkspaceReducer.reopenMostRecentlyClosed(
                in: &groups,
                recentlyClosed: &recentlyClosed,
                lastClosedTransient: &transient,
                now: Date(timeIntervalSince1970: 11)
            ))
        #expect(recentlyClosed.isEmpty)
        #expect(transient == nil)
        #expect(groups[0].sessions.first?.id == entry.sessionID)
        #expect(groups[0].sessions.first?.workingDirectory == "/work")
        let reopenedPane = try #require(groups[0].sessions.first?.activePane)

        // Both the pane id and the daemon identity must survive: the pane id
        // keys the agent runtime event file and the terminalSessionID keys the
        // daemon socket, so reopen reattaches to the still-running daemon AND
        // keeps receiving its agent events rather than orphaning both (INT-578).
        #expect(reopenedPane.id == pane.id)
        #expect(reopenedPane.terminalSessionID == sessionID)
        #expect(reopenedPane.terminalBackendMetadata == metadata)
        if split {
            let reopenedSibling = try #require(groups[0].sessions.first?.layout.pane(id: sibling.id))
            #expect(reopenedSibling.terminalSessionID == sibling.terminalSessionID)
            #expect(reopenedSibling.terminalBackendMetadata == sibling.terminalBackendMetadata)
        }
    }

    @Test("reopen reassigns the second pane when a split's panes self-collide on one id (INT-578)")
    func reopenReassignsSelfCollidingSplitPane() throws {
        // A corrupted snapshot whose two panes carry the SAME stored daemon id,
        // with no live pane involved. The fix's central promise is that such a
        // twin can't drive two panes onto one daemon — exactly one keeps the id,
        // the other is reassigned with its (now-wrong) metadata dropped.
        let groupID = UUID()
        let dup = TerminalSessionID(rawValue: "int-578-self-dup")!
        let first = TerminalPane(
            terminalSessionID: dup,
            terminalBackendMetadata: TerminalBackendMetadata(rawValue: "a"),
            title: "a",
            workingDirectory: "/a",
            executionPlan: .local
        )
        let second = TerminalPane(
            terminalSessionID: dup,
            terminalBackendMetadata: TerminalBackendMetadata(rawValue: "b"),
            title: "b",
            workingDirectory: "/b",
            executionPlan: .local
        )
        let entry = RecentlyClosedWorkspace(
            sessionID: UUID(),
            title: "twin",
            isTitleUserEdited: false,
            agentKind: .shell,
            layout: .split(TerminalSplit(orientation: .vertical, first: .pane(first), second: .pane(second))),
            activePaneID: first.id,
            groupID: groupID,
            groupName: "main",
            groupRemote: nil,
            indexInGroup: 0,
            closedAt: Date(timeIntervalSince1970: 10)
        )
        var groups = [SessionGroup(id: groupID, name: "main", sessions: [])]
        var recentlyClosed = [entry]
        var transient: RecentlyClosedWorkspace? = entry

        _ = try #require(
            RecentlyClosedWorkspaceReducer.reopenMostRecentlyClosed(
                in: &groups,
                recentlyClosed: &recentlyClosed,
                lastClosedTransient: &transient,
                now: Date(timeIntervalSince1970: 11)
            ))
        let restoredLayout = try #require(groups[0].sessions.first?.layout)
        var restoredPanes: [TerminalPane] = []
        restoredLayout.forEachPane { restoredPanes.append($0) }
        #expect(restoredPanes.count == 2)
        // Exactly one pane keeps the original id; the other gets a fresh unique id.
        #expect(Set(restoredPanes.map(\.terminalSessionID)).count == 2)
        #expect(restoredPanes.contains { $0.terminalSessionID == dup })
        // The reassigned pane can't keep metadata pointing at the other's daemon.
        let reassigned = try #require(restoredPanes.first { $0.terminalSessionID != dup })
        #expect(reassigned.terminalBackendMetadata == .empty)
    }
}

extension RecentlyClosedWorkspaceReducerTests {
    @Test("reopen reassigns a terminalSessionID that collides with a live pane (INT-578)")
    func reopenReassignsTerminalSessionIDCollidingWithLivePane() throws {
        let groupID = UUID()
        let sharedID = TerminalSessionID(rawValue: "int-578-collision")!
        // A live pane already drives this daemon. The reopened twin must not
        // alias it — reattaching two panes to one daemon is the aliasing the
        // restore path already guards against.
        let livePane = TerminalPane(
            terminalSessionID: sharedID,
            title: "live",
            workingDirectory: "/live",
            executionPlan: .local
        )
        let liveSession = TerminalSession(
            title: "live",
            workingDirectory: "/live",
            layout: .pane(livePane),
            activePaneID: livePane.id
        )
        let closedPane = TerminalPane(
            terminalSessionID: sharedID,
            terminalBackendMetadata: TerminalBackendMetadata(rawValue: "stale"),
            title: "closed",
            workingDirectory: "/closed",
            executionPlan: .local
        )
        let entry = RecentlyClosedWorkspace(
            sessionID: UUID(),
            title: "closed",
            isTitleUserEdited: false,
            agentKind: .shell,
            layout: .pane(closedPane),
            activePaneID: closedPane.id,
            groupID: groupID,
            groupName: "main",
            groupRemote: nil,
            indexInGroup: 1,
            closedAt: Date(timeIntervalSince1970: 10)
        )
        var groups = [SessionGroup(id: groupID, name: "main", sessions: [liveSession])]
        var recentlyClosed = [entry]
        var transient: RecentlyClosedWorkspace? = entry

        _ = try #require(
            RecentlyClosedWorkspaceReducer.reopenMostRecentlyClosed(
                in: &groups,
                recentlyClosed: &recentlyClosed,
                lastClosedTransient: &transient,
                now: Date(timeIntervalSince1970: 11)
            ))
        let reopenedSession = try #require(groups[0].sessions.last)
        let reopenedPane = try #require(reopenedSession.activePane)
        #expect(reopenedPane.terminalSessionID != sharedID)
        // A reassigned identity can't keep metadata pointing at the live daemon.
        #expect(reopenedPane.terminalBackendMetadata == .empty)
    }

    @Test("reopen drops the daemon when it must remint a pane id colliding with a live pane (INT-578)")
    func reopenReassignsPaneIDCollidingWithLivePane() throws {
        let groupID = UUID()
        // A live pane already owns this UUID — and thus its agent runtime event
        // file. The reopened twin must NOT keep it, or two panes would watch one
        // event file (mirrors restore's pane-id dedup).
        let sharedPaneID = UUID()
        let livePane = TerminalPane(id: sharedPaneID, title: "live", workingDirectory: "/live", executionPlan: .local)
        let liveSession = TerminalSession(
            title: "live",
            workingDirectory: "/live",
            layout: .pane(livePane),
            activePaneID: livePane.id
        )
        // The closed pane's daemon id is unique, but its pane id collides. The
        // daemon's inner agent is still bound to `sharedPaneID`'s event file, so
        // reattaching it would route events to the LIVE pane — the daemon must be
        // dropped (fresh id + empty metadata), not preserved (pane-id/daemon
        // coupling).
        let uniqueDaemon = TerminalSessionID(rawValue: "int-578-pane-collide")!
        let closedPane = TerminalPane(
            id: sharedPaneID,
            terminalSessionID: uniqueDaemon,
            terminalBackendMetadata: TerminalBackendMetadata(rawValue: "stale"),
            title: "closed",
            workingDirectory: "/closed",
            executionPlan: .local
        )
        let entry = RecentlyClosedWorkspace(
            sessionID: UUID(),
            title: "closed",
            isTitleUserEdited: false,
            agentKind: .shell,
            layout: .pane(closedPane),
            activePaneID: closedPane.id,
            groupID: groupID,
            groupName: "main",
            groupRemote: nil,
            indexInGroup: 1,
            closedAt: Date(timeIntervalSince1970: 10)
        )
        var groups = [SessionGroup(id: groupID, name: "main", sessions: [liveSession])]
        var recentlyClosed = [entry]
        var transient: RecentlyClosedWorkspace? = entry

        _ = try #require(
            RecentlyClosedWorkspaceReducer.reopenMostRecentlyClosed(
                in: &groups,
                recentlyClosed: &recentlyClosed,
                lastClosedTransient: &transient,
                now: Date(timeIntervalSince1970: 11)
            ))
        let reopenedPane = try #require(groups[0].sessions.last?.activePane)
        #expect(reopenedPane.id != sharedPaneID)
        // The live pane keeps its id untouched.
        #expect(groups[0].sessions.first?.activePane?.id == sharedPaneID)
        // Daemon identity is COUPLED to the pane id: a reminted pane id can't
        // reattach the old daemon, so it gets a fresh id and dropped metadata.
        #expect(reopenedPane.terminalSessionID != uniqueDaemon)
        #expect(reopenedPane.terminalBackendMetadata == .empty)
    }
}
