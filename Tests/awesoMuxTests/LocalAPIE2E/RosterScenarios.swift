import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPI
import AwesoMuxLocalAPIAccess
import AwesoMuxTestSupport
import Darwin
import Foundation

extension LocalAPIE2E {
    @MainActor final class RosterState {
        var store: SessionStore
        init(_ store: SessionStore) { self.store = store }
    }

    @MainActor struct RosterJourney {
        let helper: String
        let profile: String
        let artifact: URL
        let first: TerminalPane
        let second: TerminalPane
        let workspace: TerminalSession
        let state: RosterState
        let fixture: LocalAPIConnectionGrant
        let check: @MainActor (Bool, String) throws -> Void

        var store: SessionStore { state.store }

        private func event(
            _ source: AgentRuntimeSource, pane: UUID, phase: AgentRuntimePhase, session: String, state: AgentExecutionState,
            attention: AttentionReason? = nil
        ) {
            store.applyAgentRuntimeEvent(
                AgentRuntimeEvent(
                    source: source, executionState: state, attentionReason: attention,
                    phase: phase, eventID: UUID().uuidString, providerSessionID: session, timestamp: Date()
                ), to: store.sessionIDContainingPane(pane)!, paneID: pane)
        }

        func call(_ operation: LocalAPIOperation = .listAgents) async throws -> LocalAPIResponse {
            try await LocalAPIE2E.callHelper(helper: helper, profile: profile, name: fixture.label, operation: operation)
        }

        func startServer() throws -> LocalAPIServer {
            event(.codex, pane: first.id, phase: .sessionStart, session: "codex-e2e", state: .waiting)
            event(.claudeCode, pane: second.id, phase: .sessionStart, session: "claude-e2e", state: .thinking, attention: .permissionPrompt)
            let server = try LocalAPIServer(
                profile: profile,
                authorization: .unrestricted(scope: .workspace(workspace.id))
            ) { request, instance, _ in
                if request.operation == "list_agents" {
                    do { _ = try store.localAPIProviders() } catch {
                        return LocalAPIResponse(requestID: request.requestID, error: .staleTarget)
                    }
                }
                store.bindLocalAPIInstance(instance)
                return LocalAPIResponse(
                    requestID: request.requestID, profile: profile, appInstanceID: instance,
                    capturedAt: Date(), connectionStatus: request.operation == "get_connection_status" ? .connected : nil,
                    capabilities: request.operation == "get_capabilities" ? LocalAPICapabilities() : nil,
                    agents: request.operation == "list_agents" ? store.localAPIAgents() : nil
                )
            }
            server.start()
            return server
        }

        func checkRoster() async throws -> (LocalAPIResponse, UUID) {
            let selected = store.selectedSessionID
            let initial = try await call()
            try LocalAPIContract.encoder().encode(initial).write(to: artifact.appendingPathComponent("initial-roster.json"))
            try check(initial.agents?.count == 2 && initial.error == nil, "helper returns two pane-grain agents")
            try check(
                initial.agents?.first(where: { $0.paneID == second.id })?.attentionReason == "permissionPrompt",
                "raw native attention reason is retained")
            try check(initial.agents?.first(where: { $0.paneID == first.id })?.state == "waiting", "native waiting state is retained")
            try check(
                store.selectedSessionID == selected
                    && store.session(id: workspace.id)?.layout.pane(id: second.id)?.attentionReason == .permissionPrompt,
                "reads preserve selection and native acknowledgment")
            let original = initial.agents!.first { $0.paneID == first.id }!.targetVersion
            event(.codex, pane: first.id, phase: .promptSubmit, session: "codex-e2e", state: .thinking)
            let thinking = try await call()
            try check(
                thinking.agents?.first(where: { $0.paneID == first.id })?.targetVersion == original,
                "ordinary status change preserves target")
            event(.codex, pane: first.id, phase: .stop, session: "codex-e2e", state: .waiting)
            _ = store.movePaneToNewWorkspace(id: first.id, in: workspace.id)
            let movedWorkspace = store.sessionIDContainingPane(first.id)!
            try check(store.returnPaneToSourceWorkspace(sessionID: movedWorkspace), "pane returns to original workspace")
            let moved = try await call()
            try check(
                moved.agents?.first(where: { $0.paneID == first.id })?.targetVersion != original,
                "move away/back between reads invalidates target")
            let beforeProviderChange = moved.agents!.first { $0.paneID == first.id }!.targetVersion
            store.applyDetectedAgentState(
                id: workspace.id, paneID: first.id, detectedState: nil, agentKind: .claudeCode, clearsAttention: false)
            store.applyDetectedAgentState(id: workspace.id, paneID: first.id, detectedState: nil, agentKind: .codex, clearsAttention: false)
            let restoredProvider = try await call()
            try check(
                restoredProvider.agents?.first(where: { $0.paneID == first.id })?.targetVersion != beforeProviderChange,
                "provider flipback between reads invalidates target")
            let beforeRestart = restoredProvider.agents!.first { $0.paneID == first.id }!.targetVersion
            event(.codex, pane: first.id, phase: .sessionStart, session: "codex-replacement", state: .waiting)
            let replacement = try await call()
            try check(
                replacement.agents?.first(where: { $0.paneID == first.id })?.targetVersion != beforeRestart,
                "same-provider replacement invalidates target")
            return (initial, original)
        }

        func checkTransport() async throws {
            try await Task.detached { [profile, artifact, helper] in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                let transport = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                    .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("script/local-api-e2e/transport.py")
                process.arguments = [
                    "python3", transport.path, profile, artifact.appendingPathComponent("transport.json").path, helper,
                    CommandLine.arguments[0],
                ]
                try process.run()
                try process.waitUntilExitEventually()
                guard process.terminationStatus == 0 else { throw E2EFailure(message: "transport scenarios failed") }
            }.value
            let connected = try await call(.connectionStatus)
            try check(connected.connectionStatus == .connected && connected.agents == nil, "connection status is explicit without a roster")
            let capability = try await call(.capabilities)
            try check(
                capability.capabilities?.context == true && capability.capabilities?.instructions == false,
                "context is supported while input remains disabled")
            do {
                _ = try LocalAPIServer(profile: profile) { _, _, _ in LocalAPIResponse() }
                throw E2EFailure(message: "same-profile contender took ownership")
            } catch let error as LocalAPIError {
                try check(error == .endpointBusy, "same-profile contender cannot replace endpoint")
            }
        }
    }
}

extension LocalAPIE2E.RosterJourney {
    func checkAuthorization() async throws {
        let deniedProfile = "development:" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        let denied = try LocalAPIServer(profile: deniedProfile) { _, _, _ in
            LocalAPIE2E.throwawayResponse()
        }
        denied.start()
        defer { denied.stop() }
        let denial = try await Task.detached { try LocalAPIClient.call(LocalAPIRequest(profile: deniedProfile, operation: .listAgents)) }
            .value
        try check(
            denial.error == .accessDisabled && denial.agents == nil && denial.profile == nil,
            "default authorization denies without metadata")
        let gate = E2EAuthorization()
        let revokeProfile = "development:" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        let revokeCapture = E2ECaptureGate()
        revokeCapture.arm()
        let revocable = try LocalAPIServer(profile: revokeProfile, authorization: gate.provider) { request, instance, _ in
            await revokeCapture.enterIfArmed()
            return LocalAPIResponse(
                requestID: request.requestID, profile: revokeProfile, appInstanceID: instance, capturedAt: Date(),
                agents: store.localAPIAgents())
        }
        revocable.start()
        defer { revocable.stop() }
        let inFlight = Task.detached { try LocalAPIClient.call(LocalAPIRequest(profile: revokeProfile, operation: .listAgents)) }
        await revokeCapture.waitUntilEntered()
        gate.revoke()
        revokeCapture.release()
        let revoked = try await inFlight.value
        try check(revoked.error == .permissionDenied && revoked.agents == nil, "revocation during capture prevents status return")
    }

    func checkOverflow(_ initial: LocalAPIResponse) async throws {
        let largeProfile = "development:" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        let row = initial.agents![0]
        let large = try LocalAPIServer(
            profile: largeProfile,
            authorization: .unrestricted(scope: .workspace(workspace.id))
        ) { request, instance, _ in
            LocalAPIResponse(
                requestID: request.requestID, profile: largeProfile, appInstanceID: instance,
                capturedAt: Date(), agents: Array(repeating: row, count: 1024))
        }
        large.start()
        defer { large.stop() }
        let overflow = try await Task.detached { try LocalAPIClient.call(LocalAPIRequest(profile: largeProfile, operation: .listAgents)) }
            .value
        try check(overflow.error == .responseTooLarge && overflow.agents == nil, "response overflow fails without a truncated roster")
    }

    func checkRestart(_ server: LocalAPIServer, initial: LocalAPIResponse, original: UUID) async throws {
        for session in store.groups.flatMap(\.sessions) { store.closeSession(id: session.id) }
        let empty = try await call()
        try check(empty.agents?.isEmpty == true && empty.error == nil, "empty roster is successful")
        server.stop()
        // The ownership lock is released when the listener loop and workers exit.
        try await waitForStoppedEndpoint(profile: profile)
        let unavailable = try await call()
        try check(unavailable.error == .appUnavailable, "stopped app is unavailable without profile fallback")
        let restarted = try LocalAPIServer(
            profile: profile,
            authorization: .unrestricted(scope: .workspace(workspace.id))
        ) { request, instance, _ in
            do { _ = try store.localAPIProviders() } catch {
                return LocalAPIResponse(requestID: request.requestID, error: .staleTarget)
            }
            store.bindLocalAPIInstance(instance)
            return LocalAPIResponse(
                requestID: request.requestID, profile: profile, appInstanceID: instance,
                capturedAt: Date(), agents: store.localAPIAgents())
        }
        restarted.start()
        defer { restarted.stop() }
        let restartResponse = try await call()
        try check(restartResponse.appInstanceID != initial.appInstanceID, "endpoint restart has a fresh app-instance identity")
        let restored = SessionStore(groups: [SessionGroup(name: "E2E", sessions: [workspace])])
        store.replaceState(restoring: restored.snapshot())
        let reopened = try await call()
        try check(
            reopened.agents?.first(where: { $0.paneID == first.id })?.targetVersion != original,
            "closed and restored pane cannot resurrect a target")
        let duplicateWorkspace = TerminalSession(title: "Duplicate", workingDirectory: "/tmp", layout: .pane(first))
        let duplicateStore = SessionStore(groups: [SessionGroup(name: "Duplicates", sessions: [workspace, duplicateWorkspace])])
        state.store = duplicateStore
        let duplicate = try await call()
        try check(duplicate.error == .staleTarget && duplicate.agents == nil, "duplicate pane IDs fail without a crash or ambiguous roster")
        state.store = restored
        let afterDuplicate = try await call()
        try check(afterDuplicate.error == nil && afterDuplicate.agents?.count == 2, "valid roster recovers after duplicate pane rejection")
    }

    func checkSocketRecovery() async throws {
        let unsafeProfile = "development:" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        let unsafe = try LocalAPIEndpoint(profile: unsafeProfile, create: true)
        let sentinel = artifact.appendingPathComponent("symlink-sentinel.txt")
        try Data("unchanged".utf8).write(to: sentinel)
        try FileManager.default.createSymbolicLink(atPath: unsafe.socketPath, withDestinationPath: sentinel.path)
        do {
            _ = try LocalAPIServer(profile: unsafeProfile) { _, _, _ in LocalAPIResponse() }
            throw E2EFailure(message: "symlink socket was accepted")
        } catch let error as LocalAPIError {
            try check(error == .insecureEndpoint, "symlink socket is refused")
        }
        try check(try String(contentsOf: sentinel, encoding: .utf8) == "unchanged", "symlink refusal preserves the target file")
        guard unlink(unsafe.socketPath) == 0 else { throw E2EFailure(message: "Could not remove E2E socket symlink") }
        let recovered = try LocalAPIServer(
            profile: unsafeProfile,
            authorization: .unrestricted(scope: .workspace(workspace.id))
        ) { request, instance, _ in
            LocalAPIResponse(
                requestID: request.requestID, profile: unsafeProfile, appInstanceID: instance,
                capturedAt: Date(), connectionStatus: .connected)
        }
        recovered.start()
        defer { recovered.stop() }
        let recoveredResponse = try await Task.detached {
            try LocalAPIClient.call(LocalAPIRequest(profile: unsafeProfile, operation: .connectionStatus))
        }.value
        try check(recoveredResponse.connectionStatus == .connected, "failed startup releases ownership for same-process retry")
    }
}
