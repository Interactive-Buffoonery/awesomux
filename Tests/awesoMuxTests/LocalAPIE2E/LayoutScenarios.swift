import AwesoMuxCore
import AwesoMuxLocalAPI
import AwesoMuxLocalAPIAccess
import Foundation

@MainActor private final class LayoutCallbacks {
    var splitPaneIDs: [UUID] = []
    var closedWorkspaceIDs: [UUID] = []
}

extension LocalAPIE2E {
    @MainActor static func runLayoutScenarios(helper: String) async throws -> [String] {
        var checks: [String] = []
        func check(_ condition: Bool, _ name: String) throws {
            guard condition else { throw E2EFailure(message: name) }
            checks.append(name)
            print("PASS: \(name)")
        }
        let profile = "development:" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        let shell = TerminalPane(title: "Live shell title", workingDirectory: "/tmp", executionPlan: .local)
        let firstAnchor = TerminalPane(
            title: "Shared", isTitleUserEdited: true, workingDirectory: "/tmp", agentKind: .codex, executionPlan: .local
        )
        let secondAnchor = TerminalPane(title: "Shared", isTitleUserEdited: true, workingDirectory: "/tmp", executionPlan: .local)
        let firstWorkspace = TerminalSession(
            title: "First", workingDirectory: "/tmp",
            layout: .split(TerminalSplit(orientation: .horizontal, first: .pane(shell), second: .pane(firstAnchor)))
        )
        let secondWorkspace = TerminalSession(title: "Second", workingDirectory: "/tmp", layout: .pane(secondAnchor))
        guard let target = RemoteTarget(user: "example", host: "example.com"),
            let sessionName = RemoteSessionName(rawValue: "work")
        else { throw E2EFailure(message: "remote fixture is invalid") }
        let remote = TerminalPane(
            title: "Remote", isTitleUserEdited: true, workingDirectory: "~",
            executionPlan: .ssh(SSHExecution(target: target, remoteSessionName: sessionName))
        )
        let remoteWorkspace = TerminalSession(title: "Remote", workingDirectory: "~", layout: .pane(remote))
        let store = SessionStore(groups: [
            SessionGroup(name: "Layout E2E", sessions: [firstWorkspace, secondWorkspace, remoteWorkspace])
        ])
        let callbacks = LayoutCallbacks()
        let supportDirectory = try fixtureSupportDirectory(profile)
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        let access = LocalAPIAccessStore(profile: profile, supportDirectoryURL: supportDirectory)
        defer { access.relinquishAuthority() }
        let observer = try access.registerAgent(name: "Layout observer", scope: .allWorkspaces)
        let scoped = try access.registerAgent(name: "Scoped controller", level: .control, scope: .workspace(firstWorkspace.id))
        let controller = try access.registerAgent(name: "Layout controller", level: .control, scope: .allWorkspaces)
        try access.setGloballyEnabled(true)
        let server = try startLayoutServer(profile: profile, access: access, store: store, callbacks: callbacks)
        defer { server.stop() }
        let scenario = LayoutJourney(
            helper: helper, profile: profile, shell: shell, firstAnchor: firstAnchor, secondAnchor: secondAnchor, remote: remote,
            firstWorkspace: firstWorkspace, secondWorkspace: secondWorkspace, remoteWorkspace: remoteWorkspace, store: store,
            callbacks: callbacks, controller: controller, observer: observer, scoped: scoped, check: check)
        try await scenario.checkAccess()
        let worker = try await scenario.createWorker()
        try await scenario.checkWorkerLifecycle(worker)
        return checks
    }

    @MainActor private static func startLayoutServer(
        profile: String, access: LocalAPIAccessStore, store: SessionStore, callbacks: LayoutCallbacks
    ) throws -> LocalAPIServer {
        let server = try LocalAPIServer(profile: profile, authorization: access.runtimeAuthority.provider) { request, instance, lease in
            store.localAPILayoutResponse(
                request, instance: instance, lease: lease,
                didSplit: { newID, _ in callbacks.splitPaneIDs.append(newID) },
                didClose: { _, workspace in
                    if let workspace { callbacks.closedWorkspaceIDs.append(workspace.id) }
                }
            )
        }
        server.start()
        return server
    }

    @MainActor private struct LayoutJourney {
        let helper: String
        let profile: String
        let shell: TerminalPane
        let firstAnchor: TerminalPane
        let secondAnchor: TerminalPane
        let remote: TerminalPane
        let firstWorkspace: TerminalSession
        let secondWorkspace: TerminalSession
        let remoteWorkspace: TerminalSession
        let store: SessionStore
        let callbacks: LayoutCallbacks
        let controller: LocalAPIConnectionGrant
        let observer: LocalAPIConnectionGrant
        let scoped: LocalAPIConnectionGrant
        let check: @MainActor (Bool, String) throws -> Void

        func call(
            _ operation: LocalAPIOperation, _ extra: [String] = [], as grant: LocalAPIConnectionGrant? = nil
        ) async throws -> LocalAPIResponse {
            try await LocalAPIE2E.callHelper(
                helper: helper, profile: profile, name: (grant ?? controller).label, operation: operation, extra: extra)
        }

        func checkAccess() async throws {
            let listed = try await call(.list, as: observer)
            try check(
                listed.panes?.map(\.paneID) == [shell.id, firstAnchor.id, secondAnchor.id, remote.id]
                    && listed.panes?.first?.workspaceID == firstWorkspace.id && listed.panes?.first?.name == nil,
                "Observe lists shell panes with their workspace and no live title")

            let deniedSplit = try await call(.split, ["--pane", shell.id.uuidString, "--direction", "down"], as: observer)
            try check(
                deniedSplit.error == .permissionDenied && store.session(id: firstWorkspace.id)?.panes.count == 2,
                "Observe cannot split a pane")

            let scopedList = try await call(.list, as: scoped)
            let deniedClose = try await call(.close, ["--pane", secondAnchor.id.uuidString], as: scoped)
            try check(
                scopedList.panes?.map(\.paneID) == [shell.id, firstAnchor.id] && deniedClose.error == .notFound
                    && store.sessionIDContainingPane(secondAnchor.id) == secondWorkspace.id,
                "a workspace grant cannot list or close a pane in another workspace")

            let missing = try await call(.focus, ["--name", shell.title])
            try check(missing.error == .notFound, "targeting a live title by name returns not_found")
            let ambiguous = try await call(.focus, ["--name", "Shared"])
            try check(ambiguous.error == .ambiguous, "targeting two pinned titles by name returns ambiguous")
            let scopedFocus = try await call(.focus, ["--name", "shared"], as: scoped)
            try check(
                scopedFocus.pane?.paneID == firstAnchor.id && store.selectedSessionID == firstWorkspace.id,
                "a workspace grant resolves a name only inside its workspace, ignoring case")

            let remoteSplit = try await call(.split, ["--pane", remote.id.uuidString, "--direction", "down"])
            try check(
                remoteSplit.error == .unsupportedTarget && store.session(id: remoteWorkspace.id)?.panes.count == 1,
                "splitting a remote-owned pane returns unsupported_target")

            let deniedCreate = try await call(.create, as: scoped)
            try check(
                deniedCreate.error == .permissionDenied && store.groups.flatMap(\.sessions).count == 3,
                "creating a workspace requires an all-workspaces grant")

        }

        func createWorker() async throws -> LocalAPIPane {
            let created = try await call(.create, ["--name", "Shared"])
            try check(
                created.pane.map {
                    $0.workspaceID != firstWorkspace.id && $0.workspaceID != secondWorkspace.id && $0.name == "Shared"
                        && store.sessionIDContainingPane($0.paneID) == $0.workspaceID
                } == true && store.selectedSessionID == firstWorkspace.id,
                "create pins the name in a new workspace without selecting it")

            let split = try await call(.split, ["--pane", secondAnchor.id.uuidString, "--direction", "left", "--name", "Worker"])
            try check(
                split.pane.map {
                    $0.name == "Worker" && $0.workspaceID == secondWorkspace.id
                        && store.session(id: secondWorkspace.id)?.layout.paneIDs == [$0.paneID, secondAnchor.id]
                        && store.session(id: secondWorkspace.id)?.activePaneID == secondAnchor.id
                } == true && store.selectedSessionID == firstWorkspace.id && callbacks.splitPaneIDs == [split.pane?.paneID ?? UUID()],
                "split pins a name beside the addressed pane while preserving focus")
            guard let worker = split.pane else { throw E2EFailure(message: "split response omitted the new pane") }
            return worker
        }

        func checkWorkerLifecycle(_ worker: LocalAPIPane) async throws {
            let rejected = try await call(.split, ["--name", "Worker", "--direction", "up", "--new-name", " Worker "])
            try check(
                rejected.error == .duplicateName && store.session(id: secondWorkspace.id)?.panes.count == 2,
                "a duplicate pinned name is refused before splitting")
            for collision in ["worker", "Wor\u{200E}ker"] {
                let refused = try await call(.split, ["--name", "Worker", "--direction", "up", "--new-name", collision])
                try check(
                    refused.error == .duplicateName && store.session(id: secondWorkspace.id)?.panes.count == 2,
                    "a name differing only by case or invisible characters is a duplicate (\(collision.unicodeScalars.count) scalars)")
            }
            store.renamePane(sessionID: firstWorkspace.id, paneID: shell.id, title: "A")
            let clippedName = "A" + String(repeating: "\u{200E}", count: 199) + "B"
            let clipped = try await call(.split, ["--name", "A", "--direction", "up", "--new-name", clippedName])
            try check(
                clipped.error == .duplicateName && store.session(id: firstWorkspace.id)?.panes.count == 2,
                "a name that clips to an existing routing key is refused before splitting")

            let stale = try await call(.close, ["--name", "Worker", "--target-version", UUID().uuidString])
            try check(
                stale.error == .staleTarget && store.sessionIDContainingPane(worker.paneID) == secondWorkspace.id,
                "a stale target version cannot close a pane")

            let focused = try await call(.focus, ["--name", "Worker"])
            try check(
                focused.pane == worker && store.selectedSessionID == secondWorkspace.id
                    && store.session(id: secondWorkspace.id)?.activePaneID == worker.paneID,
                "focus selects the named pane and its workspace")

            let closed = try await call(.close, ["--name", "Worker", "--target-version", worker.targetVersion.uuidString])
            try check(
                closed.pane == worker && store.sessionIDContainingPane(worker.paneID) == nil
                    && store.session(id: secondWorkspace.id)?.activePaneID == secondAnchor.id,
                "close returns the removed pane and selects its surviving sibling")

            let closedLast = try await call(.close, ["--pane", remote.id.uuidString])
            try check(
                closedLast.pane?.paneID == remote.id && store.session(id: remoteWorkspace.id) == nil
                    && store.recentlyClosed.contains { $0.sessionID == remoteWorkspace.id }
                    && callbacks.closedWorkspaceIDs == [remoteWorkspace.id],
                "closing a workspace's last pane soft-closes the workspace")
        }
    }
}
