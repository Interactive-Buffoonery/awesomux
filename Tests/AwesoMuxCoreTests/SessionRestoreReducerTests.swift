import AwesoMuxBridgeProtocol
import Foundation
import Testing
@testable import AwesoMuxCore

@Suite("SessionRestoreReducer")
struct SessionRestoreReducerTests {
    @Test("a reminted document retains unknown generated ownership")
    func remintedDocumentRetainsUnknownGeneratedOwnership() throws {
        let tab = DocumentPane(
            fileURL: URL(fileURLWithPath: "/tmp/future-generated.md"),
            title: "Generated Document",
            generatedDocumentKind: .unknown
        )
        let layout = TerminalPaneLayout.documentGroup(
            DocumentGroup(tabs: [tab], selectedTabID: tab.id)
        )
        var seenSplitIDs: Set<TerminalSplit.ID> = []
        var seenPaneIDs: Set<TerminalPane.ID> = [tab.id]
        var seenTerminalSessionIDs: Set<TerminalSessionID> = []

        let result = SessionRestoreReducer.restoredLayout(
            from: layout,
            seenSplitIDs: &seenSplitIDs,
            seenPaneIDs: &seenPaneIDs,
            seenTerminalSessionIDs: &seenTerminalSessionIDs,
            transformPane: { $0 }
        )

        let reminted = try #require(result.layout.firstDocumentGroup?.tabs.first)
        #expect(reminted.id != tab.id)
        #expect(reminted.generatedDocumentKind == .unknown)
        #expect(!reminted.isEditable)
    }

    @Test("a reminted duplicate pane id also gets a fresh daemon and runtime state")
    func duplicatePaneIDResetsDaemonAndRuntimeState() throws {
        let duplicateID = UUID()
        let firstTerminalSessionID = TerminalSessionID(rawValue: "first-distinct-daemon")!
        let secondTerminalSessionID = TerminalSessionID(rawValue: "second-distinct-daemon")!
        let first = duplicatePane(id: duplicateID, daemon: firstTerminalSessionID, name: "first")
        let second = duplicatePane(id: duplicateID, daemon: secondTerminalSessionID, name: "second")
        let layout = TerminalPaneLayout.split(
            TerminalSplit(
                orientation: .horizontal,
                first: .pane(first),
                second: .pane(second)
            )
        )

        var seenSplits: Set<TerminalSplit.ID> = []
        var seenPanes: Set<TerminalPane.ID> = []
        var seenTerminalSessionIDs: Set<TerminalSessionID> = []
        let result = SessionRestoreReducer.restoredLayout(
            from: layout,
            seenSplitIDs: &seenSplits,
            seenPaneIDs: &seenPanes,
            seenTerminalSessionIDs: &seenTerminalSessionIDs,
            transformPane: { pane in
                var transformed = pane
                transformed.agentKind = .codex
                transformed.agentExecutionState = .waiting
                transformed.attentionReason = .userInputRequired
                transformed.unreadNotificationCount = 3
                return transformed
            }
        )

        var panes: [TerminalPane] = []
        result.layout.forEachPane { panes.append($0) }
        let restoredFirst = try #require(panes.first)
        let restoredSecond = try #require(panes.last)

        #expect(restoredFirst.id == duplicateID)
        #expect(restoredFirst.terminalSessionID == firstTerminalSessionID)
        #expect(restoredFirst.terminalBackendMetadata == first.terminalBackendMetadata)
        #expect(restoredFirst.agentExecutionState == .waiting)
        #expect(restoredFirst.attentionReason == .userInputRequired)
        #expect(restoredFirst.unreadNotificationCount == 3)

        // A reminted pane keeps its kind only as a reclaimable guess: its
        // proving daemon is gone, so retained proof would lock a genuine
        // different-provider restart out of the pane.
        #expect(!restoredSecond.agentKindIsRuntimeEstablished)

        #expect(restoredSecond.id != duplicateID)
        #expect(restoredSecond.terminalSessionID != secondTerminalSessionID)
        #expect(restoredSecond.terminalBackendMetadata == .empty)
        #expect(result.idReassignments == 2)
        #expect(restoredSecond.agentKind == .codex)
        #expect(restoredSecond.agentExecutionState == .idle)
        #expect(restoredSecond.attentionReason == nil)
        #expect(restoredSecond.unreadNotificationCount == 0)
    }

    private func duplicatePane(id: UUID, daemon: TerminalSessionID, name: String) -> TerminalPane {
        TerminalPane(
            id: id, terminalSessionID: daemon, terminalBackendMetadata: TerminalBackendMetadata(rawValue: "\(name)-backend"),
            title: name, workingDirectory: "/\(name)", agentKind: .claudeCode,
            agentKindIsRuntimeEstablished: true, executionPlan: .local
        )
    }

    @Test("discarded daemon ids remain reserved for later panes")
    func discardedDaemonIDRemainsReserved() {
        let duplicatePaneID = UUID()
        let finalPaneID = UUID()
        let firstDaemon = TerminalSessionID(rawValue: "ordering-d1")!
        let repeatedDaemon = TerminalSessionID(rawValue: "ordering-d2")!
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
                agentKind: .codex,
                agentKindIsRuntimeEstablished: true,
                executionPlan: .local
            ),
        ]
        var seenSplits: Set<TerminalSplit.ID> = []
        var seenPanes: Set<TerminalPane.ID> = []
        var seenDaemons: Set<TerminalSessionID> = []
        let result = SessionRestoreReducer.restoredLayout(
            from: Self.layout(for: panes),
            seenSplitIDs: &seenSplits,
            seenPaneIDs: &seenPanes,
            seenTerminalSessionIDs: &seenDaemons,
            transformPane: { $0 }
        )
        var restored: [TerminalPane] = []
        result.layout.forEachPane { restored.append($0) }

        #expect(restored[0].terminalSessionID == firstDaemon)
        #expect(restored[1].terminalSessionID != repeatedDaemon)
        #expect(restored[2].terminalSessionID != repeatedDaemon)
        #expect(Set(restored.map(\.terminalSessionID)).count == 3)
        // Daemon-ID repair is also an identity remint: provenance cannot
        // transfer to the fresh daemon.
        #expect(!restored[2].agentKindIsRuntimeEstablished)
    }

    @Test("a duplicate daemon resets waiting and attention state")
    func duplicateDaemonResetsRuntimeState() {
        let daemon = TerminalSessionID(rawValue: "shared-waiting-daemon")!
        let panes = [
            TerminalPane(
                terminalSessionID: daemon,
                title: "first",
                workingDirectory: "/first",
                executionPlan: .local
            ),
            TerminalPane(
                terminalSessionID: daemon,
                title: "second",
                workingDirectory: "/second",
                executionPlan: .local
            ),
        ]
        var seenSplits: Set<TerminalSplit.ID> = []
        var seenPanes: Set<TerminalPane.ID> = []
        var seenDaemons: Set<TerminalSessionID> = []
        let result = SessionRestoreReducer.restoredLayout(
            from: Self.layout(for: panes),
            seenSplitIDs: &seenSplits,
            seenPaneIDs: &seenPanes,
            seenTerminalSessionIDs: &seenDaemons
        ) { pane in
            var pane = pane
            pane.agentExecutionState = .waiting
            pane.attentionReason = .userInputRequired
            pane.unreadNotificationCount = 2
            return pane
        }
        var restored: [TerminalPane] = []
        result.layout.forEachPane { restored.append($0) }

        #expect(restored[0].agentExecutionState == .waiting)
        #expect(restored[0].attentionReason == .userInputRequired)
        #expect(restored[1].terminalSessionID != daemon)
        #expect(restored[1].agentExecutionState == .idle)
        #expect(restored[1].attentionReason == nil)
        #expect(restored[1].unreadNotificationCount == 0)
    }
}

extension SessionRestoreReducerTests {
    @Test("restore clears document and active references to a duplicated pane id")
    func restoreRejectsAmbiguousPaneReferences() throws {
        let duplicateID = UUID()
        let first = TerminalPane(id: duplicateID, title: "first", workingDirectory: "/first", executionPlan: .local)
        let second = TerminalPane(id: duplicateID, title: "second", workingDirectory: "/second", executionPlan: .local)
        let document = DocumentPane(
            fileURL: URL(fileURLWithPath: "/tmp/ambiguous.md"),
            title: "ambiguous.md",
            associatedTerminalPaneID: duplicateID
        )
        let layout = TerminalPaneLayout.split(
            TerminalSplit(
                orientation: .horizontal,
                first: .pane(first),
                second: .split(
                    TerminalSplit(
                        orientation: .horizontal,
                        first: .documentGroup(DocumentGroup(tabs: [document], selectedTabID: document.id)),
                        second: .pane(second)
                    ))
            ))
        let session = TerminalSession(
            title: "corrupt",
            workingDirectory: "/first",
            layout: layout,
            activePaneID: duplicateID
        )

        let restored = SessionRestoreReducer.restoredComponents(
            from: SessionSnapshot(
                groups: [SessionGroup(name: "main", sessions: [session])],
                selectedSessionID: session.id
            ))
        let restoredSession = try #require(restored.groups.first?.sessions.first)

        #expect(restoredSession.layout.firstDocumentGroup?.selectedTab?.associatedTerminalPaneID == nil)
        #expect(restoredSession.activePaneID == restoredSession.layout.firstPane?.id)
        #expect(restored.sanitizationSummary.activePaneFallbacks == 1)
    }

    @Test("restore remaps unique document and active references after a pane id collision")
    func restoreRemapsUniquePaneReferences() throws {
        let collidingID = UUID()
        let occupied = TerminalSession(
            title: "occupied",
            workingDirectory: "/occupied",
            layout: .pane(
                TerminalPane(
                    id: collidingID,
                    title: "occupied",
                    workingDirectory: "/occupied",
                    executionPlan: .local
                )),
            activePaneID: collidingID
        )
        let pane = TerminalPane(id: collidingID, title: "closed", workingDirectory: "/closed", executionPlan: .local)
        let document = DocumentPane(
            fileURL: URL(fileURLWithPath: "/tmp/unique.md"),
            title: "unique.md",
            associatedTerminalPaneID: collidingID
        )
        let reminted = TerminalSession(
            title: "reminted",
            workingDirectory: "/closed",
            layout: .split(
                TerminalSplit(
                    orientation: .horizontal,
                    first: .pane(pane),
                    second: .documentGroup(DocumentGroup(tabs: [document], selectedTabID: document.id))
                )),
            activePaneID: collidingID
        )

        let restored = SessionRestoreReducer.restoredComponents(
            from: SessionSnapshot(
                groups: [SessionGroup(name: "main", sessions: [occupied, reminted])],
                selectedSessionID: reminted.id
            ))
        let restoredSession = try #require(restored.groups.first?.sessions.last)
        let restoredPane = try #require(restoredSession.layout.firstPane)

        #expect(restoredPane.id != collidingID)
        #expect(restoredSession.activePaneID == restoredPane.id)
        #expect(restoredSession.layout.firstDocumentGroup?.selectedTab?.associatedTerminalPaneID == restoredPane.id)
    }

    private static func layout(for panes: [TerminalPane]) -> TerminalPaneLayout {
        panes.dropFirst().reduce(.pane(panes[0])) { layout, pane in
            .split(TerminalSplit(orientation: .horizontal, first: layout, second: .pane(pane)))
        }
    }
}
