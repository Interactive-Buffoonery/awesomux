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
            let tab = try #require(PaneLayoutReducer.openTerminalTab(in: session, now: now))
            let split = try #require(PaneLayoutReducer.splitPane(in: tab.session, anchor: source.id, on: .right, now: now))
            let chained = try #require(PaneLayoutReducer.openTerminalTab(in: split.session, now: now))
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
        let result = try #require(PaneLayoutReducer.openTerminalTab(in: session, now: Date(), local: true))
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

    @MainActor
    @Test func browserRemainsInTabsWhenLastShellExits() throws {
        let shell = TerminalPane(title: "shell", workingDirectory: "~", executionPlan: .local)
        let session = TerminalSession(title: "workspace", workingDirectory: "~", layout: .pane(shell))
        let opened = try #require(PaneLayoutReducer.openTerminalTab(in: session, now: Date(), isBrowser: true))
        let closed = try #require(PaneLayoutReducer.closePane(id: shell.id, in: opened.session)?.session)
        #expect(closed.layout.splitTreePaneIDs.isEmpty)
        #expect(closed.layout.firstDocumentGroup?.selectedTerminal?.isBrowser == true)
        #expect(closed.activePaneID == opened.newPaneID)

        let saved = SessionSnapshot(groups: [SessionGroup(name: "work", sessions: [closed])], selectedSessionID: closed.id)
        let store = SessionStore(restoring: try SessionSnapshot.decode(from: JSONEncoder().encode(saved)))
        let restoredBrowser = try #require(store.session(id: closed.id)?.activePane)
        #expect(restoredBrowser.isBrowser)
        #expect(restoredBrowser.localTerminalSessionName == nil)

        let document = DocumentPane(fileURL: URL(fileURLWithPath: "/tmp/notes.md"), title: "notes.md")
        let group = DocumentGroup(entries: [.terminal(restoredBrowser), .document(document)], selectedTabID: document.id)
        let reading = TerminalSession(
            title: "workspace", workingDirectory: "~", layout: .documentGroup(group), activePaneID: closed.activePaneID)
        #expect(!reading.layout.canToggleCompanion)
        let readingSnapshot = SessionSnapshot(groups: [SessionGroup(name: "work", sessions: [reading])], selectedSessionID: reading.id)
        let restoredReading = SessionStore(restoring: try SessionSnapshot.decode(from: JSONEncoder().encode(readingSnapshot)))
        #expect(restoredReading.selectedSession?.layout.firstDocumentGroup?.selectedTabID == document.id)

        store.closeSession(id: closed.id)
        #expect(store.snapshot().schemaVersion == 8)
        let snapshot = try SessionSnapshot.decode(from: JSONEncoder().encode(store.snapshot()))
        let restored = SessionStore(restoring: snapshot)
        let reopenedID = try #require(restored.reopenMostRecentlyClosed())
        let reopened = try #require(restored.session(id: reopenedID))
        #expect(reopened.layout.splitTreePaneIDs.isEmpty)
        #expect(reopened.activePane?.isBrowser == true)
        #expect(reopened.activePane?.terminalBackendMetadata.isEmpty == true)
        #expect(reopened.activePane?.localTerminalSessionName == nil)
    }

    @MainActor
    @Test func browserOnlyWorkspaceCanOpenShells() throws {
        let browser = TerminalPane(
            title: TerminalPane.browserTitle, workingDirectory: "/tmp/project", executionPlan: .local, isBrowser: true)
        let group = DocumentGroup(entries: [.terminal(browser)], selectedTabID: browser.id)
        let session = TerminalSession(title: "workspace", workingDirectory: "/tmp/project", layout: .documentGroup(group))
        let tabbed = try #require(PaneLayoutReducer.openTerminalTab(in: session, now: Date()))
        let tab = try #require(tabbed.session.activePane)
        #expect(!tab.isBrowser)
        #expect(tab.title == "project")
        #expect(tab.workingDirectory == browser.workingDirectory)
        #expect(tab.executionPlan == .local)
        #expect(tabbed.session.layout.firstDocumentGroup?.selectedTerminal?.id == tab.id)

        let groups = [SessionGroup(name: "work", sessions: [tabbed.session])]
        let snapshot = SessionSnapshot(groups: groups, selectedSessionID: session.id)
        let restored = SessionStore(restoring: try SessionSnapshot.decode(from: JSONEncoder().encode(snapshot)))
        #expect(restored.selectedSession?.activePaneID == tab.id)
        #expect(DaemonGCPlan.reachableSessionIDs(groups: groups, recentlyClosed: [], lastClosedTransient: nil) == [tab.terminalSessionID])

        let closed = try #require(PaneLayoutReducer.closePane(id: browser.id, in: tabbed.session)?.session)
        #expect(closed.layout.firstPane?.id == tab.id)

        let split = try #require(PaneLayoutReducer.splitPane(in: session, anchor: browser.id, on: .right, now: Date()))
        let shell = try #require(split.session.layout.splitTreePane(id: split.newPaneID))
        #expect(shell.title == "project")
        #expect(shell.executionPlan == .local)
        #expect(split.session.layout.firstDocumentGroup?.selectedTerminal?.id == browser.id)
        #expect(
            PaneLayoutReducer.splitPane(in: session, anchor: browser.id, on: .right, now: Date(), browserTarget: "https://example.com")
                == nil)
    }

    @MainActor
    @Test func browserSplitSnapshotKeepsOnlyLoopbackOrigin() throws {
        let shell = TerminalSession(title: "shell", workingDirectory: "~")
        let shellOnly = SessionSnapshot(groups: [SessionGroup(name: "work", sessions: [shell])], selectedSessionID: shell.id)
        #expect(shellOnly.schemaVersion == 7)

        let browser = TerminalPane(
            terminalBackendMetadata: TerminalBackendMetadata(rawValue: "amx:v1:established"),
            title: "private?q=secret", workingDirectory: "~", executionPlan: .local, isBrowser: true,
            browserOrigin: "http://localhost:8080/private?q=secret"
        )
        let session = TerminalSession(title: "workspace", workingDirectory: "~", layout: .pane(browser))
        let snapshot = SessionSnapshot(groups: [SessionGroup(name: "work", sessions: [session])], selectedSessionID: session.id)
        let bytes = try JSONEncoder().encode(snapshot)
        #expect(snapshot.schemaVersion == 8)
        let saved = try #require(String(data: bytes, encoding: .utf8))
        #expect(!saved.contains("secret"))
        #expect(!saved.contains("amx:v1:established"))
        let restored = SessionStore(restoring: try SessionSnapshot.decode(from: bytes))
        #expect(restored.session(id: session.id)?.activePane?.browserOrigin == "http://localhost:8080")
        #expect(restored.session(id: session.id)?.activePane?.isBrowser == true)
        #expect(TerminalPane.loopbackBrowserOrigin("https://example.org/private?q=secret") == nil)
        #expect(TerminalPane.loopbackBrowserOrigin("http://localhost.example.org/private") == nil)
        #expect(TerminalPane.loopbackBrowserOrigin("http://[::1]:8080/private") == "http://[::1]:8080")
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
}

extension PaneLayoutReducerTests {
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
