import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxLocalAPI
import AwesoMuxLocalAPIAccess
import Foundation

extension LocalAPIE2E {
    @MainActor static func runCommandAttentionScenarios(artifact: URL) async throws -> [String] {
        try FileManager.default.createDirectory(at: artifact, withIntermediateDirectories: true)
        var checks: [String] = []
        func check(_ condition: Bool, _ name: String) throws {
            guard condition else { throw E2EFailure(message: name) }
            checks.append(name)
            print("PASS: \(name)")
        }
        let shell = TerminalPane(title: "Shell", workingDirectory: "/tmp", executionPlan: .local)
        let agent = TerminalPane(title: "Agent", workingDirectory: "/tmp", agentKind: .codex, executionPlan: .local)
        let workspace = TerminalSession(
            title: "Commands", workingDirectory: "/tmp",
            layout: .pane(shell))
        let agentWorkspace = TerminalSession(title: "Agent", workingDirectory: "/tmp", layout: .pane(agent))
        let store = SessionStore(groups: [SessionGroup(name: "Commands", sessions: [workspace, agentWorkspace])])
        let profile = "development:" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        let supportDirectory = try fixtureSupportDirectory(profile)
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        let access = LocalAPIAccessStore(profile: profile, supportDirectoryURL: supportDirectory)
        defer { access.relinquishAuthority() }
        let client = try access.registerAgent(name: "Command fixture", scope: .workspace(workspace.id))
        let agentClient = try access.registerAgent(name: "Agent fixture", scope: .workspace(agentWorkspace.id))
        try access.setGloballyEnabled(true)
        let server = try LocalAPIServer(profile: profile, authorization: access.runtimeAuthority.provider) { request, instance, lease in
            store.bindLocalAPIInstance(instance)
            do {
                let page = try store.localAPIAttentionEvents(
                    cursor: request.cursor, limit: request.limit ?? 100, lease: lease,
                    includeCommandEvents: request.includeCommandEvents ?? false)
                return LocalAPIResponse(
                    requestID: request.requestID, profile: profile, appInstanceID: instance, capturedAt: Date(), attentionEvents: page)
            } catch {
                return LocalAPIResponse(requestID: request.requestID, error: error as? LocalAPIError ?? .transportFailure)
            }
        }
        store.bindLocalAPIInstance(server.instanceID)
        server.start()
        defer { server.stop() }
        let scenario = CommandAttentionJourney(
            profile: profile, supportDirectory: supportDirectory, shell: shell, agent: agent, workspace: workspace,
            agentWorkspace: agentWorkspace, store: store, client: client, agentClient: agentClient, check: check)
        try scenario.checkDecoding()
        let completed = try await scenario.checkCommandEvents()
        try await scenario.checkReconciliation(completed)
        try await scenario.checkRetention(completed)
        try JSONEncoder().encode(checks).write(to: artifact.appending(path: "command-attention.json"))
        return checks
    }

    @MainActor private struct CommandAttentionJourney {
        let profile: String
        let supportDirectory: URL
        let shell: TerminalPane
        let agent: TerminalPane
        let workspace: TerminalSession
        let agentWorkspace: TerminalSession
        let store: SessionStore
        let client: LocalAPIConnectionGrant
        let agentClient: LocalAPIConnectionGrant
        let check: @MainActor (Bool, String) throws -> Void

        func read(
            _ cursor: String? = nil, using registration: LocalAPIConnectionGrant? = nil,
            includeCommandEvents: Bool? = true, limit: Int = 100,
            operation: LocalAPIOperation = .attentionEvents
        ) async throws -> LocalAPIResponse {
            let selectedClient = registration ?? client
            let token = try LocalAPIAgentToken.load(name: selectedClient.label, supportDirectory: supportDirectory)
            return try await Task.detached { [profile] in
                try LocalAPIClient.call(
                    LocalAPIRequest(
                        profile: profile, operation: operation, connectionID: selectedClient.id,
                        credential: token.credential,
                        limit: operation == .attentionEvents ? limit : nil, cursor: cursor,
                        includeCommandEvents: includeCommandEvents))
            }.value
        }
        func page(_ response: LocalAPIResponse) throws -> LocalAPIAttentionPage {
            guard response.error == nil, let result = response.attentionEvents else {
                throw E2EFailure(message: "Command attention read failed: \(response.error?.rawValue ?? "missing page")")
            }
            return result
        }
        func finish(_ pane: TerminalPane, code: Int16, nanoseconds: UInt64) {
            guard let completion = ShellCommandCompletion(exitCode: code, durationNanoseconds: nanoseconds) else { return }
            store.recordCommandCompletion(
                sessionID: pane.id == shell.id ? workspace.id : agentWorkspace.id, paneID: pane.id,
                terminalSessionID: pane.terminalSessionID,
                executionPlan: pane.executionPlan, completion: completion)
        }
        func checkDecoding() throws {
            let decodeFixture = LocalAPIRequest(profile: profile, operation: .attentionEvents, limit: 1)
            guard
                var decodeObject = try JSONSerialization.jsonObject(
                    with: LocalAPIContract.encoder().encode(decodeFixture)) as? [String: Any]
            else { throw E2EFailure(message: "Command request fixture must be an object") }
            let invalidValues: [Any] = [1, "true", [String](), ["enabled": true]]
            for invalidValue in invalidValues {
                decodeObject["includeCommandEvents"] = invalidValue
                let bytes = try JSONSerialization.data(withJSONObject: decodeObject)
                try check(
                    (try? LocalAPIContract.decoder().decode(LocalAPIRequest.self, from: bytes)) == nil,
                    "command opt-in decoder rejects non-boolean \(String(describing: invalidValue))")
            }
            decodeObject["includeCommandEvents"] = NSNull()
            let nullRequest = try LocalAPIContract.decoder().decode(
                LocalAPIRequest.self, from: JSONSerialization.data(withJSONObject: decodeObject))
            try check(nullRequest.includeCommandEvents == nil, "null command opt-in follows optional request field conventions")
        }

        func checkEventFiltering() async throws {
            let omitted = try page(try await read(using: agentClient, includeCommandEvents: nil, limit: 1))
            let excluded = try page(try await read(using: agentClient, includeCommandEvents: false, limit: 1))
            try check(
                omitted.events.map(\.reason) == ["permissionPrompt"] && !omitted.hasMore
                    && excluded.events.map(\.id) == omitted.events.map(\.id) && !excluded.hasMore,
                "omitted and false opt-in preserve state alerts and filter command facts before pagination")
            let fromOmitted = try page(try await read(omitted.nextCursor, using: agentClient, includeCommandEvents: false))
            let fromFalse = try page(try await read(excluded.nextCursor, using: agentClient, includeCommandEvents: nil))
            try check(
                fromOmitted.events.isEmpty && fromFalse.events.isEmpty,
                "omission and false share the same cursor mode")
            for operation in [LocalAPIOperation.capabilities, .connectionStatus, .listAgents, .agentContext] {
                for flag in [false, true] {
                    try check(
                        try await read(includeCommandEvents: flag, operation: operation).error == .invalidRequest,
                        "command opt-in is rejected for \(operation.rawValue) even when \(flag)")
                }
            }
        }

        func checkCommandEvents() async throws -> LocalAPIAttentionPage {
            let baseline = try page(try await read())
            finish(shell, code: -1, nanoseconds: 40_000_000_000)
            finish(shell, code: 256, nanoseconds: 40_000_000_000)
            finish(shell, code: 0, nanoseconds: 0)
            finish(shell, code: 1, nanoseconds: 1_000_000_000)
            finish(shell, code: 0, nanoseconds: 30_000_000_000)
            try check(
                try page(try await read(baseline.nextCursor)).events.isEmpty,
                "unknown invalid initial and threshold-length completions emit nothing")
            let selected = store.selectedSessionID
            store.updatePermissionPromptAttention(sessionID: agentWorkspace.id, paneID: agent.id, countDelta: 1, hasPending: true)
            let unread = store.unreadNotificationTotal
            finish(shell, code: 0, nanoseconds: 30_000_000_001)
            finish(shell, code: 0, nanoseconds: 30_000_000_001)
            finish(shell, code: 7, nanoseconds: 42_500_000_000)
            finish(agent, code: 1, nanoseconds: 40_000_000_000)
            try await checkEventFiltering()
            let response = try await read(baseline.nextCursor)
            let completed = try page(response)
            try check(completed.events.count == 3, "each shell command emits one fact and scope excludes the other workspace")
            try check(
                completed.events.allSatisfy {
                    $0.change == .raised && $0.resolvedAt == nil && $0.paneID == shell.id
                        && $0.workspaceID == workspace.id && $0.provider == AgentKind.shell.rawValue
                        && $0.providerSessionID == nil && $0.targetVersion == completed.events[0].targetVersion
                },
                "command facts preserve shell identity without inventing a resolution")
            try check(
                Set(completed.events.map(\.attentionID)).count == 3
                    && completed.events.map(\.reason) == ["commandFinished", "commandFinished", "commandFailed"]
                    && completed.events.map(\.exitCode) == [0, 0, 7]
                    && completed.events.first?.durationSeconds == 30.000000001
                    && completed.events.last?.durationSeconds == 42.5,
                "repeated success and failure retain distinct IDs and exact metadata over the socket")
            try check(
                store.selectedSessionID == selected && store.unreadNotificationTotal == unread
                    && store.session(id: agentWorkspace.id)?.layout.pane(id: agent.id)?.attentionReason == .permissionPrompt,
                "command completion preserves selection and unrelated permission attention")
            return completed
        }

        func checkReconciliation(_ completed: LocalAPIAttentionPage) async throws {
            let beforeRejected = try page(try await read(completed.nextCursor))
            store.recordCommandCompletion(
                sessionID: workspace.id, paneID: shell.id, terminalSessionID: .generate(), executionPlan: .local,
                completion: ShellCommandCompletion(exitCode: 1, durationNanoseconds: 40_000_000_000)!)
            try check(
                try page(try await read(beforeRejected.nextCursor)).events.isEmpty,
                "a completion from a replaced terminal assignment is rejected")
            store.updatePermissionPromptAttention(sessionID: agentWorkspace.id, paneID: agent.id, countDelta: 0, hasPending: false)
            let agentPage = try page(try await read(using: agentClient))
            let agentEvents = agentPage.events
            let agentState = try page(try await read(using: agentClient, includeCommandEvents: nil, limit: 1))
            let agentStateEnd = try page(
                try await read(agentState.nextCursor, using: agentClient, includeCommandEvents: false, limit: 1))
            try check(
                agentState.events.map(\.change) == [.raised] && agentState.hasMore
                    && agentStateEnd.events.map(\.change) == [.resolved] && !agentStateEnd.hasMore
                    && agentStateEnd.events.first?.attentionID == agentState.events.first?.attentionID,
                "state-only pagination retains both state transitions around excluded command facts")
            try check(
                agentEvents.map(\.reason) == ["permissionPrompt", "commandFailed", "permissionPrompt"]
                    && agentEvents.map(\.change) == [.raised, .raised, .resolved]
                    && agentEvents[0].attentionID == agentEvents[2].attentionID
                    && agentEvents[1].attentionID != agentEvents[0].attentionID
                    && agentEvents[0].exitCode == nil && agentEvents[0].durationSeconds == nil,
                "permission resolution retains its own ID while same-pane command fact stays independent")
            try check(
                try page(try await read(beforeRejected.nextCursor)).events.isEmpty,
                "state reconciliation does not resolve or replay completed command facts")
        }

        func checkRetention(_ completed: LocalAPIAttentionPage) async throws {
            for _ in 0..<520 { finish(shell, code: 1, nanoseconds: 40_000_000_000) }
            let gap = try page(try await read(completed.nextCursor))
            try check(
                gap.cursorStatus == .historyGap && gap.currentStateRecoveryRequired && gap.events.isEmpty,
                "command traffic uses bounded journal and existing gap recovery")
            let stateOnly = try page(try await read(includeCommandEvents: nil, limit: 1))
            try check(stateOnly.events.isEmpty && !stateOnly.hasMore, "retained command-only history leaves the default feed empty")
            var retained = try page(try await read(limit: 1000))
            try check(retained.events.count == 100 && retained.hasMore, "command-inclusive pages respect the maximum page size")
            var count = retained.events.count
            while retained.hasMore {
                retained = try page(try await read(retained.nextCursor))
                count += retained.events.count
            }
            try check(count == 512, "command history retains at most 512 changes")
        }
    }
}
