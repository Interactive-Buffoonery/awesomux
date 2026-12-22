import AwesoMuxBridgeProtocol
import Foundation
import Testing
@testable import AwesoMuxCore

@Suite("PaneLayoutReducer")
struct PaneLayoutReducerTests {

    enum StructuralEdit: CaseIterable {
        case splitDonePane
        case closeLastSplitPane
        case moveLastSplitPaneWithinWorkspace
        case renameLastSplitPane
    }

    @Test(arguments: StructuralEdit.allCases)
    @MainActor
    func structuralEdit(_ edit: StructuralEdit) throws {
        switch edit {
        case .splitDonePane:
            try splitResetsStaleDonePane()
        case .closeLastSplitPane, .moveLastSplitPaneWithinWorkspace, .renameLastSplitPane:
            let shell = TerminalPane(title: "agent", workingDirectory: "~", executionPlan: .local)
            let hidden = TerminalPane(title: "tab", workingDirectory: "~", executionPlan: .local)
            let document = DocumentPane(fileURL: URL(fileURLWithPath: "/tmp/notes.md"), title: "notes")
            let group = DocumentGroup(entries: [.document(document), .terminal(hidden)], selectedTabID: document.id)
            let layout = TerminalPaneLayout.split(
                TerminalSplit(orientation: .vertical, first: .pane(shell), second: .documentGroup(group))
            )
            let session = TerminalSession(title: "workspace", workingDirectory: "~", layout: layout)
            if case .closeLastSplitPane = edit {
                let close = try #require(PaneLayoutReducer.closePane(id: shell.id, in: session))
                let survivor = try #require(close.session)
                #expect(survivor.layout.firstPane == hidden)
                #expect(survivor.activePaneID == hidden.id)
                #expect(survivor.layout.firstDocumentGroup?.entries == [.document(document)])
                #expect(survivor.layout.firstDocumentGroup?.selectedTabID == document.id)
            } else if case .renameLastSplitPane = edit {
                // Showing the hidden tab must not change who owns the workspace title.
                let renamed = try #require(PaneLayoutReducer.renamePane(in: session, paneID: shell.id, title: "Pinned"))
                #expect(renamed.title == "workspace")
            } else {
                let store = SessionStore(groups: [SessionGroup(name: "work", sessions: [session])])
                #expect(!store.movePane(id: shell.id, toWorkspaceEdge: .right, in: session.id))
                #expect(store.session(id: session.id)?.layout == layout)
            }
        }
    }

    @Test
    func namedRemoteSiblingsGetDistinctSessionNames() throws {
        for sourceName in ["pond-build", String(repeating: "pond", count: 16)] {
            let session = try namedRemoteSession(name: sourceName)
            let source = try #require(session.activePane)
            let now = Date()
            let tab = try #require(PaneLayoutReducer.openShellTab(in: session, now: now))
            let split = try #require(PaneLayoutReducer.splitPane(in: tab.session, anchor: source.id, on: .right, now: now))
            let chained = try #require(PaneLayoutReducer.openShellTab(in: split.session, now: now))
            var names = Set([sourceName])
            for result in [tab, split, chained] {
                let plan = try #require(result.session.layout.pane(id: result.newPaneID)?.executionPlan)
                let execution = try #require(plan.remoteOwnedExecution)
                let name = try #require(execution.sessionName).rawValue
                #expect(execution.target == source.executionPlan.remoteTarget)
                let prefix = sourceName.prefix(20) + "-"
                #expect(name.hasPrefix(prefix))
                #expect(name.dropFirst(prefix.count).wholeMatch(of: /[0-9a-f]{8}/) != nil)
                #expect(names.insert(name).inserted)
            }
            #expect(chained.session.layout.pane(id: source.id)?.executionPlan == source.executionPlan)
        }
    }

    @Test
    func localTabFromRemotePaneStartsAtHome() throws {
        let session = try namedRemoteSession(name: "pond-build")
        let result = try #require(PaneLayoutReducer.openShellTab(in: session, now: Date(), local: true))
        let pane = try #require(result.session.layout.pane(id: result.newPaneID))
        #expect(pane.executionPlan == .local)
        #expect(pane.workingDirectory == "~")
        #expect(pane.title == "~")
    }

    private func namedRemoteSession(name: String) throws -> TerminalSession {
        let target = try #require(RemoteTarget(parsing: "pond"))
        let name = try #require(RemoteSessionName(rawValue: name))
        let pane = TerminalPane(
            title: "remote build", workingDirectory: "/remote/build",
            executionPlan: .ssh(SSHExecution(target: target, remoteSessionName: name)))
        return TerminalSession(
            title: pane.title, workingDirectory: pane.workingDirectory, layout: .pane(pane), activePaneID: pane.id)
    }

    private func splitResetsStaleDonePane() throws {
        let now = Date(timeIntervalSince1970: 100)
        let active = TerminalPane(
            title: "agent",
            workingDirectory: "~",
            agentKind: .codex,
            agentExecutionState: .done,
            executionPlan: .local
        )
        let session = TerminalSession(
            title: "ws",
            workingDirectory: "~",
            layout: .pane(active),
            activePaneID: active.id
        )

        let result = try #require(
            PaneLayoutReducer.splitActivePane(
                in: session,
                orientation: .vertical,
                now: now
            ))

        // S1: the just-finished agent's `.done` outranks `.idle`, so without the
        // reset the workspace row stays "Done" after focus moves to the fresh
        // shell. Reset the split-off pane and the rollup follows the new shell.
        #expect(result.session.layout.pane(id: active.id)?.agentExecutionState == .idle)
        #expect(result.session.agentRollup().state == .idle)
    }

    @Test("a terminal tab splits and resizes with its whole tab group")
    func terminalTabSplitsAndResizesWithItsGroup() throws {
        let shell = TerminalPane(title: "shell", workingDirectory: "~", executionPlan: .local)
        let finished = TerminalPane(
            title: "agent", workingDirectory: "~", agentKind: .claudeCode, agentExecutionState: .done, executionPlan: .local)
        let group = DocumentGroup(entries: [.terminal(finished)], selectedTabID: finished.id)
        let session = TerminalSession(
            title: "ws", workingDirectory: "~",
            layout: .split(TerminalSplit(orientation: .vertical, first: .pane(shell), second: .documentGroup(group))),
            activePaneID: finished.id)

        let split = try #require(PaneLayoutReducer.splitActivePane(in: session, orientation: .horizontal, now: Date())).session
        #expect(split.layout.pane(id: finished.id)?.agentExecutionState == .idle)

        let resized = try #require(split.layout.resizingSplit(containing: finished.id, by: 0.1))
        guard case let .split(root) = resized, case let .split(inner) = root.second else {
            Issue.record("Expected the new shell beside the whole group")
            return
        }
        #expect(abs(inner.firstFraction - 0.6) < 0.001)
    }

    @Test("pwd updates clear sticky remote host while local-looking titles do not")
    func paneUpdatePreservesRemoteStickinessUntilPwd() throws {
        let pane = TerminalPane(title: "alice@remote", workingDirectory: "~", executionPlan: .local)
        var session = TerminalSession(
            title: "alice@remote",
            workingDirectory: "~",
            agentKind: .shell,
            layout: .pane(pane),
            activePaneID: pane.id
        )

        session = try #require(
            PaneLayoutReducer.updatePane(
                in: session,
                paneID: pane.id,
                title: "alice@remote",
                workingDirectory: nil,
                localHostnames: ["local"]
            ))
        #expect(session.activePane?.remoteHost == "remote")

        session = try #require(
            PaneLayoutReducer.updatePane(
                in: session,
                paneID: pane.id,
                title: "local title",
                workingDirectory: nil,
                localHostnames: ["local"]
            ))
        #expect(session.activePane?.remoteHost == "remote")

        session = try #require(
            PaneLayoutReducer.updatePane(
                in: session,
                paneID: pane.id,
                title: nil,
                workingDirectory: NSHomeDirectory(),
                localHostnames: ["local"]
            ))
        #expect(session.activePane?.remoteHost == nil)
    }

    @Test("a nested ssh command does not replace the retained target")
    func nestedSSHDoesNotReplaceRetainedTarget() throws {
        let pane = TerminalPane(
            title: "alice@host-a",
            workingDirectory: "~",
            remoteHost: "host-a",
            remoteSSHTarget: "host-a",
            executionPlan: .local
        )
        var session = TerminalSession(
            title: "alice@host-a",
            workingDirectory: "~",
            layout: .pane(pane),
            activePaneID: pane.id
        )

        #expect(
            PaneLayoutReducer.noteSubmittedCommand(
                in: session,
                paneID: pane.id,
                command: "ssh host-b"
            ) == nil
        )

        session = try #require(
            PaneLayoutReducer.updatePane(
                in: session,
                paneID: pane.id,
                title: "alice@host-a: ~",
                workingDirectory: nil,
                localHostnames: ["local"]
            ))
        #expect(session.activePane?.remoteSSHTarget == "host-a")
        #expect(session.activePane?.pendingRemoteSSHTarget == nil)
    }

}
