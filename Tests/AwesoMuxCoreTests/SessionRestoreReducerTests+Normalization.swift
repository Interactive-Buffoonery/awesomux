import AwesoMuxBridgeProtocol
import Foundation
import Testing
@testable import AwesoMuxCore

extension SessionRestoreReducerTests {
    @Test("restore folds current-schema document groups before remapping associations")
    func restoreNormalizesCurrentSchemaDocumentGroups() throws {
        let firstPane = TerminalPane(
            title: "first", workingDirectory: "/first", executionPlan: .local)
        let secondPane = TerminalPane(
            title: "second", workingDirectory: "/second", executionPlan: .local)
        let firstDocument = DocumentPane(
            fileURL: URL(fileURLWithPath: "/tmp/first.md"),
            title: "first.md",
            associatedTerminalPaneID: firstPane.id
        )
        let secondDocument = DocumentPane(
            fileURL: URL(fileURLWithPath: "/tmp/second.md"),
            title: "second.md",
            associatedTerminalPaneID: secondPane.id
        )
        let layout = TerminalPaneLayout.split(
            TerminalSplit(
                orientation: .horizontal,
                first: documentSplit(pane: firstPane, document: firstDocument),
                second: documentSplit(pane: secondPane, document: secondDocument)
            ))
        let session = TerminalSession(
            title: "corrupt",
            workingDirectory: "/first",
            layout: layout,
            activePaneID: firstPane.id
        )

        let restored = SessionRestoreReducer.restoredComponents(
            from: SessionSnapshot(
                groups: [SessionGroup(name: "main", sessions: [session])],
                selectedSessionID: session.id
            ))
        let restoredSession = try #require(restored.groups.first?.sessions.first)
        let group = try #require(restoredSession.layout.firstDocumentGroup)

        #expect(group.tabs.map(\.id) == [firstDocument.id, secondDocument.id])
        #expect(group.selectedTabID == firstDocument.id)
        #expect(group.tabs.map(\.associatedTerminalPaneID) == [firstPane.id, secondPane.id])
        #expect(restoredSession.layout.paneIDs == [firstPane.id, secondPane.id])
    }

    private func documentSplit(pane: TerminalPane, document: DocumentPane) -> TerminalPaneLayout {
        .split(
            TerminalSplit(
                orientation: .vertical, first: .pane(pane),
                second: .documentGroup(DocumentGroup(tabs: [document], selectedTabID: document.id))
            ))
    }

    @Test("restore sanitizes visible fields, merges duplicate groups, and preserves waiting")
    func restoreSanitizesAndPreservesWaiting() throws {
        let sharedSessionID = UUID()
        let pane = TerminalPane(id: UUID(), title: "\u{202E}", workingDirectory: "\u{0000}", executionPlan: .local)
        let dirty = TerminalSession(
            id: sharedSessionID,
            title: "\u{202E}",
            workingDirectory: "\u{0000}",
            agentKind: .codex,
            agentExecutionState: .waiting,
            layout: .pane(pane),
            activePaneID: pane.id
        )
        let duplicate = TerminalSession(
            id: sharedSessionID,
            title: "duplicate",
            workingDirectory: "~",
            agentKind: .shell
        )
        let snapshot = SessionSnapshot(
            groups: [
                SessionGroup(name: "scratch", sessions: [dirty]),
                SessionGroup(name: "scratch\u{200B}", sessions: [duplicate]),
            ],
            selectedSessionID: sharedSessionID
        )

        let restored = SessionRestoreReducer.restoredComponents(
            from: snapshot,
            now: Date(timeIntervalSince1970: 0)
        )

        #expect(restored.groups.count == 1)
        #expect(restored.groups[0].sessions.count == 2)
        #expect(restored.groups[0].sessions[0].title == "Codex 1")
        #expect(restored.groups[0].sessions[0].workingDirectory == "~")
        #expect(restored.groups[0].sessions[0].activeAgentKind == .codex)
        #expect(restored.groups[0].sessions[0].agentExecutionState == .waiting)
        #expect(restored.groups[0].sessions[1].id != sharedSessionID)
        #expect(restored.sanitizationSummary.mergedGroups == 1)
        #expect(restored.sanitizationSummary.idReassignments == 1)
    }

    @Test("restore clears stale agent identity but keeps waiting and live prompts")
    func restoreClearsStaleAgentIdentityKeepsLiveAgentChrome() throws {
        let staleRunning = TerminalPane(
            title: "",
            workingDirectory: "~",
            agentKind: .codex,
            agentExecutionState: .thinking,
            executionPlan: .local
        )
        let staleAttention = TerminalPane(
            title: "stale-attention",
            workingDirectory: "~",
            agentKind: .codex,
            agentExecutionState: .error,
            attentionReason: .processError,
            executionPlan: .local
        )
        let waiting = TerminalPane(
            title: "waiting",
            workingDirectory: "~",
            agentKind: .claudeCode,
            agentExecutionState: .waiting,
            executionPlan: .local
        )
        let livePrompt = TerminalPane(
            title: "prompt",
            workingDirectory: "~",
            agentKind: .codex,
            agentExecutionState: .thinking,
            attentionReason: .permissionPrompt,
            executionPlan: .local
        )
        let snapshot = agentSnapshot(staleRunning: staleRunning, staleAttention: staleAttention, waiting: waiting, livePrompt: livePrompt)
        let restored = SessionRestoreReducer.restoredComponents(from: snapshot)
            .groups[0].sessions[0]

        #expect(restored.title == "shell 1")
        #expect(restored.activeAgentKind == .shell)
        #expect(restored.layout.pane(id: staleRunning.id)?.agentKind == .shell)
        #expect(restored.layout.pane(id: staleRunning.id)?.title == "shell 1")
        #expect(restored.layout.pane(id: staleRunning.id)?.agentExecutionState == .idle)
        #expect(restored.layout.pane(id: staleRunning.id)?.attentionReason == nil)
        #expect(restored.layout.pane(id: staleAttention.id)?.agentKind == .shell)
        #expect(restored.layout.pane(id: staleAttention.id)?.agentExecutionState == .idle)
        #expect(restored.layout.pane(id: staleAttention.id)?.attentionReason == nil)
        #expect(restored.layout.pane(id: waiting.id)?.agentKind == .claudeCode)
        #expect(restored.layout.pane(id: waiting.id)?.agentExecutionState == .waiting)
        #expect(restored.layout.pane(id: livePrompt.id)?.agentKind == .codex)
        #expect(restored.layout.pane(id: livePrompt.id)?.agentExecutionState == .idle)
        #expect(restored.layout.pane(id: livePrompt.id)?.attentionReason == .permissionPrompt)
    }

    private func agentSnapshot(staleRunning: TerminalPane, staleAttention: TerminalPane, waiting: TerminalPane, livePrompt: TerminalPane)
        -> SessionSnapshot
    {
        let session = TerminalSession(
            title: "",
            workingDirectory: "~",
            layout: .split(
                TerminalSplit(
                    orientation: .vertical,
                    first: .split(
                        TerminalSplit(
                            orientation: .horizontal,
                            first: .pane(staleRunning),
                            second: .pane(staleAttention)
                        )),
                    second: .split(
                        TerminalSplit(
                            orientation: .horizontal,
                            first: .pane(waiting),
                            second: .pane(livePrompt)
                        ))
                )),
            activePaneID: staleRunning.id
        )
        return SessionSnapshot(
            groups: [SessionGroup(name: "main", sessions: [session])],
            selectedSessionID: session.id
        )
    }

    @Test("restore preserves a remote workgroup's target")
    func restorePreservesRemoteTarget() {
        let target = RemoteTarget(user: "ed", host: "box")!
        let session = TerminalSession(title: "shell 1", workingDirectory: "~", agentKind: .shell)
        let snapshot = SessionSnapshot(
            groups: [SessionGroup(name: "box", remote: target, sessions: [session])],
            selectedSessionID: session.id
        )

        let restored = SessionRestoreReducer.restoredComponents(
            from: snapshot,
            now: Date(timeIntervalSince1970: 0)
        )

        // Regression: the group rebuild re-inited SessionGroup without
        // `remote:`, silently de-tagging every remote workgroup on relaunch —
        // "+ new workspace" then attached a LOCAL shell (INT-767).
        #expect(restored.groups.first?.remote == target)
    }

    @Test("duplicate group id reassignment preserves persisted group fields")
    func duplicateGroupIDReassignmentPreservesRemoteTarget() {
        let sharedGroupID = UUID()
        let target = RemoteTarget(user: "ed", host: "box")!
        let first = TerminalSession(title: "first", workingDirectory: "~", agentKind: .shell)
        let second = TerminalSession(title: "second", workingDirectory: "~", agentKind: .shell)
        let snapshot = SessionSnapshot(
            groups: [
                SessionGroup(id: sharedGroupID, name: "alpha", sessions: [first]),
                SessionGroup(
                    id: sharedGroupID,
                    name: "box",
                    color: .teal,
                    remote: target,
                    sessions: [second]
                ),
            ],
            selectedSessionID: nil
        )

        let restored = SessionRestoreReducer.restoredComponents(
            from: snapshot,
            now: Date(timeIntervalSince1970: 0)
        )

        #expect(restored.groups.map(\.name) == ["alpha", "box"])
        #expect(restored.groups[0].id == sharedGroupID)
        #expect(restored.groups[1].id != sharedGroupID)
        #expect(Set(restored.groups.map(\.id)).count == restored.groups.count)
        #expect(restored.sanitizationSummary.mergedGroups == 0)
        #expect(restored.sanitizationSummary.idReassignments == 1)
        #expect(restored.groups[1].color == .teal)
        #expect(restored.groups[1].remote == target)
    }

    @Test(
        "same-name merge never folds sessions across a transport boundary",
        arguments: [true, false]
    )
    func sameNameMergeRefusesTransportMismatch(remoteFirst: Bool) {
        let target = RemoteTarget(user: "ed", host: "box")!
        let localSession = TerminalSession(title: "local", workingDirectory: "~", agentKind: .shell)
        let remoteSession = TerminalSession(title: "remote", workingDirectory: "~", agentKind: .shell)
        let localGroup = SessionGroup(name: "box", sessions: [localSession])
        let remoteGroup = SessionGroup(name: "Box", remote: target, sessions: [remoteSession])
        let snapshot = SessionSnapshot(
            groups: remoteFirst ? [remoteGroup, localGroup] : [localGroup, remoteGroup],
            selectedSessionID: nil
        )

        let restored = SessionRestoreReducer.restoredComponents(
            from: snapshot,
            now: Date(timeIntervalSince1970: 0)
        )

        // Both groups survive, renamed apart — no session may inherit the
        // other group's transport (ADR-0022), in either encounter order.
        #expect(restored.groups.count == 2)
        #expect(restored.sanitizationSummary.mergedGroups == 0)
        let restoredRemote = restored.groups.first { $0.remote != nil }
        let restoredLocal = restored.groups.first { $0.remote == nil }
        #expect(restoredRemote?.remote == target)
        #expect(restoredRemote?.sessions.map(\.title) == ["remote"])
        #expect(restoredLocal?.sessions.map(\.title) == ["local"])
        #expect(restored.groups[1].name.hasSuffix(" 2"))
        #expect(
            restored.groups[0].name.caseInsensitiveCompare(restored.groups[1].name)
                != .orderedSame
        )
        #expect(restored.sanitizationSummary.groupNameAdjustments == 1)
    }

    @Test("a synthetic disambiguated name never swallows a legitimate later group")
    func syntheticNameDodgesLegitimateLaterGroup() {
        let target = RemoteTarget(user: "ed", host: "box")!
        let localSession = TerminalSession(title: "local", workingDirectory: "~", agentKind: .shell)
        let remoteSession = TerminalSession(title: "remote", workingDirectory: "~", agentKind: .shell)
        let preexisting = TerminalSession(title: "always-two", workingDirectory: "~", agentKind: .shell)
        let snapshot = SessionSnapshot(
            groups: [
                SessionGroup(name: "name", sessions: [localSession]),
                SessionGroup(name: "name", remote: target, sessions: [remoteSession]),
                SessionGroup(name: "name 2", remote: target, sessions: [preexisting]),
            ],
            selectedSessionID: nil
        )

        let restored = SessionRestoreReducer.restoredComponents(
            from: snapshot,
            now: Date(timeIntervalSince1970: 0)
        )

        // The renamed remote group must skip "name 2" — that name already
        // belongs to a real group later in the snapshot.
        #expect(restored.groups.map(\.name) == ["name", "name 3", "name 2"])
        #expect(
            restored.groups.map { $0.sessions.map(\.title) } == [
                ["local"], ["remote"], ["always-two"],
            ])
        #expect(restored.sanitizationSummary.mergedGroups == 0)
    }

    @Test("same-name merge with an equal remote target still folds")
    func sameNameMergeWithEqualRemoteStillMerges() {
        let target = RemoteTarget(user: "ed", host: "box")!
        let first = TerminalSession(title: "first", workingDirectory: "~", agentKind: .shell)
        let second = TerminalSession(title: "second", workingDirectory: "~", agentKind: .shell)
        let snapshot = SessionSnapshot(
            groups: [
                SessionGroup(name: "box", remote: target, sessions: [first]),
                SessionGroup(name: "Box", remote: target, sessions: [second]),
            ],
            selectedSessionID: nil
        )

        let restored = SessionRestoreReducer.restoredComponents(
            from: snapshot,
            now: Date(timeIntervalSince1970: 0)
        )

        #expect(restored.groups.count == 1)
        #expect(restored.sanitizationSummary.mergedGroups == 1)
        #expect(restored.groups[0].remote == target)
        #expect(restored.groups[0].sessions.map(\.title) == ["first", "second"])
    }
}
