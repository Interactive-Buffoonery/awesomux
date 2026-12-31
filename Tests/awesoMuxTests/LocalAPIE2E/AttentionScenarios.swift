import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxLocalAPI
import AwesoMuxLocalAPIAccess
import AwesoMuxTestSupport
import Foundation

extension LocalAPIE2E {
    @MainActor static func runAttentionScenarios(
        helper: String, artifact: URL
    ) async throws -> [String] {
        var checks: [String] = []
        func check(_ condition: Bool, _ name: String) throws {
            guard condition else { throw E2EFailure(message: name) }
            checks.append(name)
            print("PASS: \(name)")
        }
        let profile = "development:" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        let first = TerminalPane(title: "First", workingDirectory: "/tmp/shared", agentKind: .codex, executionPlan: .local)
        let second = TerminalPane(title: "Second", workingDirectory: "/tmp/shared", agentKind: .codex, executionPlan: .local)
        let sibling = TerminalPane(title: "Shell", workingDirectory: "/tmp/shared", executionPlan: .local)
        let firstWorkspace = TerminalSession(
            title: "First workspace", workingDirectory: "/tmp/shared",
            layout: .split(TerminalSplit(orientation: .horizontal, first: .pane(first), second: .pane(sibling)))
        )
        let secondWorkspace = TerminalSession(title: "Second workspace", workingDirectory: "/tmp/shared", layout: .pane(second))
        let store = SessionStore(groups: [SessionGroup(name: "Attention E2E", sessions: [firstWorkspace, secondWorkspace])])
        let supportDirectory = try fixtureSupportDirectory(profile)
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        let access = LocalAPIAccessStore(profile: profile, supportDirectoryURL: supportDirectory)
        let incarnations = [first.id: "fixture:1:100", second.id: "fixture:2:200"]
        var beforeReturn: (() throws -> Void)?
        func startSession(_ paneID: UUID, _ sessionID: String) {
            store.applyAgentRuntimeEvent(
                AgentRuntimeEvent(
                    source: .codex, executionState: .thinking, phase: .sessionStart,
                    eventID: UUID().uuidString, providerSessionID: sessionID, timestamp: Date()
                ), to: store.sessionIDContainingPane(paneID)!, paneID: paneID
            )
        }
        startSession(first.id, "first-session")
        startSession(second.id, "second-session")
        func makeServer() throws -> LocalAPIServer {
            try makeAttentionServer(profile: profile, access: access, store: store, incarnations: incarnations) {
                try beforeReturn?()
            }
        }
        var server = try makeServer()
        defer { server.stop() }
        let dot = try access.registerAgent(name: "Dot fixture", scope: .workspace(firstWorkspace.id))
        let other = try access.registerAgent(name: "Second client fixture", scope: .allWorkspaces)
        let dotCredential = try LocalAPIAgentToken.load(name: dot.label, supportDirectory: supportDirectory).credential
        let scenario = AttentionJourney(
            helper: helper, profile: profile, dotCredential: dotCredential, first: first, second: second, firstWorkspace: firstWorkspace,
            secondWorkspace: secondWorkspace, store: store, access: access, dot: dot, other: other, startSession: startSession, check: check
        )
        let (betweenChecks, empty) = try await scenario.checkAttentionHistory()
        try await scenario.checkInvalidRequests()
        try await scenario.checkWaitingState(empty)
        let gap = try await scenario.checkRetention(empty)
        try await scenario.checkScopeChanges()
        beforeReturn = { try access.setGloballyEnabled(false) }
        let interrupted = try await scenario.call(dot)
        beforeReturn = nil
        try check(
            interrupted.error == .accessDisabled && interrupted.attentionEvents == nil,
            "global disable during capture prevents event return")
        try access.setGloballyEnabled(true)
        let beforeRestart = try scenario.page(try await scenario.call(dot))
        server.stop()
        var successor: LocalAPIServer?
        for _ in 0..<100 {
            do {
                successor = try makeServer()
                break
            } catch LocalAPIError.endpointBusy {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        guard let successor else { throw E2EFailure(message: "Attention server could not restart") }
        server = successor
        let restarted = try scenario.page(try await scenario.call(dot, cursor: beforeRestart.nextCursor))
        try check(
            restarted.cursorStatus == .appRestarted && restarted.events.isEmpty && restarted.currentStateRecoveryRequired,
            "app restart explicitly resets event history and cursor")
        let restartHistory = try scenario.page(try await scenario.call(dot))
        try check(
            restartHistory.events.count == 1 && restartHistory.events[0].change == .raised,
            "restart seeds only current attention instead of replaying old history")
        beforeReturn = { try access.revoke(connectionID: dot.id) }
        let revoked = try await scenario.call(dot)
        beforeReturn = nil
        try check(revoked.error == .permissionDenied && revoked.attentionEvents == nil, "revocation during capture prevents event return")
        let otherHistory = try scenario.page(try await scenario.call(other))
        try check(
            otherHistory.events.count == 1 && otherHistory.events[0].paneID == second.id,
            "revoking Dot leaves the other connection usable")
        try LocalAPIContract.encoder().encode(LocalAPIResponse(attentionEvents: betweenChecks)).write(
            to: artifact.appending(path: "attention-between-checks.json"))
        try LocalAPIContract.encoder().encode(LocalAPIResponse(attentionEvents: gap)).write(
            to: artifact.appending(path: "attention-gap.json"))
        try JSONSerialization.data(
            withJSONObject: [
                "kind": "Attention socket and token-file helper E2E",
                "providerAndProcessEvidence": "labeled fixtures", "checks": checks,
                "nativeRealAgentAndPhoneAcceptance": "not exercised",
            ], options: [.prettyPrinted, .sortedKeys]
        ).write(to: artifact.appending(path: "attention-report.json"))
        return checks
    }

    @MainActor private static func makeAttentionServer(
        profile: String, access: LocalAPIAccessStore, store: SessionStore, incarnations: [UUID: String],
        beforeReturn: @escaping @MainActor () throws -> Void
    ) throws -> LocalAPIServer {
            let result = try LocalAPIServer(profile: profile, authorization: access.runtimeAuthority.provider) { request, instance, lease in
                store.bindLocalAPIInstance(instance)
                do {
                    let agents = store.localAPIAgents(processIncarnations: incarnations).filter {
                        lease.statusScope.allows(workspaceID: $0.workspaceID)
                    }
                    let page =
                        request.operation == LocalAPIOperation.attentionEvents.rawValue
                        ? try store.localAPIAttentionEvents(
                            cursor: request.cursor, limit: request.limit ?? 0, lease: lease
                        ) : nil
                try beforeReturn()
                    return LocalAPIResponse(
                        requestID: request.requestID, profile: profile, appInstanceID: instance, capturedAt: Date(),
                        capabilities: request.operation == LocalAPIOperation.capabilities.rawValue ? LocalAPICapabilities() : nil,
                        agents: request.operation == LocalAPIOperation.listAgents.rawValue ? agents : nil, attentionEvents: page
                    )
                } catch {
                    return LocalAPIResponse(requestID: request.requestID, error: error as? LocalAPIError ?? .transportFailure)
                }
            }
            store.bindLocalAPIInstance(result.instanceID)
            _ = store.localAPIAgents(processIncarnations: incarnations)
            result.start()
            return result
        }

    @MainActor private struct AttentionJourney {
        let helper: String
        let profile: String
        let dotCredential: String
        let first: TerminalPane
        let second: TerminalPane
        let firstWorkspace: TerminalSession
        let secondWorkspace: TerminalSession
        let store: SessionStore
        let access: LocalAPIAccessStore
        let dot: LocalAPIConnectionGrant
        let other: LocalAPIConnectionGrant
        let startSession: @MainActor (UUID, String) -> Void
        let check: @MainActor (Bool, String) throws -> Void

        func call(
            _ client: LocalAPIConnectionGrant, cursor: String? = nil, limit: Int = 100,
            operation: LocalAPIOperation = .attentionEvents, extra: [String] = []
        ) async throws -> LocalAPIResponse {
            try await Task.detached { [helper, profile] in
                let process = Process()
                let output = Pipe()
                process.executableURL = URL(fileURLWithPath: helper)
                var arguments = ["--profile", profile, "--agent", client.label, operation.rawValue]
                if operation == .attentionEvents {
                    arguments += ["--limit", String(limit)]
                    if let cursor { arguments += ["--cursor", cursor] }
                }
                arguments += extra
                process.arguments = arguments
                process.standardOutput = output
                try process.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                try process.waitUntilExitEventually()
                return try LocalAPIContract.decoder().decode(LocalAPIResponse.self, from: data)
            }.value
        }
        func page(_ response: LocalAPIResponse) throws -> LocalAPIAttentionPage {
            guard response.error == nil, let page = response.attentionEvents else {
                throw E2EFailure(message: "Expected attention page, got \(response.error?.rawValue ?? "no page")")
            }
            return page
        }
        func latestPage(_ client: LocalAPIConnectionGrant) async throws -> LocalAPIAttentionPage {
            var latest = try page(try await call(client))
            while latest.hasMore {
                latest = try page(try await call(client, cursor: latest.nextCursor))
            }
            return latest
        }
        func attention(_ paneID: UUID, _ raised: Bool) {
            store.updatePermissionPromptAttention(
                sessionID: store.sessionIDContainingPane(paneID)!, paneID: paneID,
                countDelta: raised ? 1 : 0, hasPending: raised
            )
        }
        func checkAttentionHistory() async throws -> (LocalAPIAttentionPage, LocalAPIAttentionPage) {
            let disabled = try await call(dot)
            try check(
                disabled.error == .accessDisabled && disabled.attentionEvents == nil, "attention is denied while global access is off")
            try access.setGloballyEnabled(true)
            let capability = try await call(dot, operation: .capabilities)
            try check(
                capability.capabilities?.attentionEvents == true && capability.capabilities?.monitoring == false
                    && capability.capabilities?.maximumAttentionEvents == 512,
                "capabilities advertise bounded attention reads without monitoring"
            )
            let baseline = try page(try await call(dot))
            let otherBaseline = try page(try await call(other))
            try check(baseline.events.isEmpty && baseline.cursorStatus == .initial, "first attention check starts with retained history")
            attention(second.id, true)
            attention(second.id, false)
            attention(first.id, true)
            attention(first.id, true)
            let selected = store.selectedSessionID
            let unread = store.unreadNotificationTotal
            let raised = try page(try await call(dot, cursor: baseline.nextCursor))
            try check(raised.events.count == 1 && raised.events[0].change == .raised, "repeated attention state emits one raised record")
            try check(
                raised.events[0].paneID == first.id && raised.events[0].providerSessionID == "first-session",
                "event preserves the exact pane and provider session identity"
            )
            try check(
                store.selectedSessionID == selected && store.unreadNotificationTotal == unread
                    && store.session(id: firstWorkspace.id)?.layout.pane(id: first.id)?.attentionReason == .permissionPrompt,
                "attention reads preserve selection unread and native acknowledgment"
            )
            attention(first.id, false)
            let resolved = try page(try await call(dot, cursor: raised.nextCursor))
            try check(
                resolved.events.count == 1 && resolved.events[0].change == .resolved
                    && resolved.events[0].attentionID == raised.events[0].attentionID && resolved.events[0].resolvedAt != nil,
                "resolution after a previous read has a correlated attention ID and time"
            )
            let betweenChecks = try page(try await call(other, cursor: otherBaseline.nextCursor))
            try check(
                betweenChecks.events.filter { $0.workspaceID == firstWorkspace.id }.map(\.change) == [.raised, .resolved]
                    && betweenChecks.events.filter { $0.workspaceID == firstWorkspace.id }.map(\.id) == raised.events.map(\.id)
                        + resolved.events.map(\.id),
                "two clients independently see an alert that resolves between checks"
            )
            try check(
                betweenChecks.events.contains { $0.workspaceID == secondWorkspace.id },
                "all-workspaces grant also sees unrelated workspace history")
            let firstPage = try page(try await call(dot, cursor: baseline.nextCursor, limit: 1))
            let secondPage = try page(try await call(dot, cursor: firstPage.nextCursor, limit: 1))
            try check(
                firstPage.hasMore && !secondPage.hasMore && firstPage.events[0].id == raised.events[0].id
                    && secondPage.events[0].id == resolved.events[0].id,
                "pagination skips hidden events without skipping authorized resolution"
            )
            let empty = try page(try await call(dot, cursor: secondPage.nextCursor))
            try check(empty.events.isEmpty && !empty.hasMore, "a consumed cursor does not replay events")
            try await checkCursors(after: secondPage)
            return (betweenChecks, empty)
        }

        func checkCursors(after secondPage: LocalAPIAttentionPage) async throws {
            let invalid = try await call(dot, cursor: "invalid")
            try check(invalid.error == .invalidCursor && invalid.attentionEvents == nil, "malformed cursor fails explicitly")
            let instance = secondPage.nextCursor.split(separator: ".")[0]
            let future = try await call(dot, cursor: "\(instance).\(UInt64.max)")
            try check(future.error == .invalidCursor && future.attentionEvents == nil, "future cursor position fails explicitly")
        }

        func checkInvalidRequests() async throws {
            try check(try await call(dot, limit: 0).error == .invalidRequest, "zero page size is rejected")
            try check(
                try await call(dot, extra: ["--source", "transcript"]).error == .invalidRequest,
                "attention helper rejects context-only flags before loading credentials"
            )
            let wireInvalid = try await Task.detached { [profile, dot, first, dotCredential] in
                try LocalAPIClient.call(
                    LocalAPIRequest(
                        profile: profile, operation: .attentionEvents, connectionID: dot.id,
                        credential: dotCredential, paneID: first.id, limit: 1
                    ))
            }.value
            try check(wireInvalid.error == .invalidRequest, "attention wire request rejects context selectors")
        }

        func checkWaitingState(_ empty: LocalAPIAttentionPage) async throws {
            store.applyAgentRuntimeEvent(
                AgentRuntimeEvent(
                    source: .codex, executionState: .waiting, phase: .stop,
                    eventID: UUID().uuidString, providerSessionID: "first-session", timestamp: Date()
                ), to: firstWorkspace.id, paneID: first.id
            )
            let waiting = try page(try await call(dot, cursor: empty.nextCursor))
            try check(
                waiting.events.last?.reason == "waitingForInput", "native waiting state produces an alert without an attention overlay")
            store.applyAgentRuntimeEvent(
                AgentRuntimeEvent(
                    source: .codex, executionState: .thinking, phase: .promptSubmit,
                    eventID: UUID().uuidString, providerSessionID: "first-session", timestamp: Date()
                ), to: firstWorkspace.id, paneID: first.id
            )
            let resumed = try page(try await call(dot, cursor: waiting.nextCursor))
            try check(
                resumed.events.last?.change == .resolved && resumed.events.last?.attentionID == waiting.events.last?.attentionID,
                "agent resumption resolves the native waiting alert"
            )
        }

        func checkRetention(_ empty: LocalAPIAttentionPage) async throws -> LocalAPIAttentionPage {
            for _ in 0..<260 {
                attention(first.id, true)
                attention(first.id, false)
            }
            let gap = try page(try await call(dot, cursor: empty.nextCursor))
            try check(
                gap.cursorStatus == .historyGap && gap.currentStateRecoveryRequired && gap.events.isEmpty,
                "retention overflow explicitly requires current-state recovery"
            )
            let history = try page(try await call(dot, limit: Int.max))
            try check(history.events.count == 100 && history.hasMore, "oversized page request clamps to 100 events")
            var all = history.events
            var continuation = history
            while continuation.hasMore {
                continuation = try page(try await call(dot, cursor: continuation.nextCursor))
                all.append(contentsOf: continuation.events)
            }
            try check(
                all.count == 512 && Set(all.map(\.id)).count == 512, "retained event history is bounded to 512 distinct ordered changes")
            let recoveredRoster = try await call(dot, operation: .listAgents)
            try check(
                recoveredRoster.agents?.count == 1 && recoveredRoster.agents?.first?.paneID == first.id,
                "gap recovery returns only authorized current agents")
            attention(first.id, true)
            let recoveredEvents = try page(try await call(dot, cursor: gap.nextCursor))
            try check(recoveredEvents.events.count == 1, "a fresh recovery cursor resumes with later events")
            attention(first.id, false)
            attention(first.id, true)
            store.applyAgentRuntimeEvent(
                AgentRuntimeEvent(
                    source: .codex, phase: .sessionEnd, eventID: UUID().uuidString,
                    providerSessionID: "first-session", timestamp: Date()
                ), to: firstWorkspace.id, paneID: first.id
            )
            startSession(first.id, "replacement-session")
            let lifecycle = try page(try await call(dot, cursor: recoveredEvents.nextCursor))
            try check(
                lifecycle.events.contains { $0.change == .resolved && $0.providerSessionID == "first-session" },
                "session replacement resolves attention under the original identity")
            attention(first.id, false)
            return gap
        }

        func checkScopeChanges() async throws {
            attention(first.id, true)
            let beforeMove = try await latestPage(dot)
            _ = store.movePaneToNewWorkspace(id: first.id, in: firstWorkspace.id)
            let moved = try page(try await call(dot, cursor: beforeMove.nextCursor))
            try check(
                moved.events.count == 1 && moved.events[0].change == .resolved && moved.events[0].workspaceID == firstWorkspace.id,
                "moving a pane resolves its old workspace alert without exposing the new workspace"
            )
            let movedWorkspaceID = store.sessionIDContainingPane(first.id)!
            let beforeClose = try await latestPage(other)
            store.closeSession(id: movedWorkspaceID)
            let closed = try page(try await call(other, cursor: beforeClose.nextCursor))
            try check(closed.events.last?.change == .resolved, "closing a pane records its final resolution")
            let beforeScopeEdit = try await latestPage(dot)
            try access.updateAgentGrant(connectionID: dot.id, level: .observe, scope: .workspace(secondWorkspace.id))
            let edited = try page(try await call(dot, cursor: beforeScopeEdit.nextCursor))
            try check(
                edited.cursorStatus == .current && edited.events.isEmpty,
                "cursor continues after a scope change without returning old history")
            attention(second.id, true)
            let secondCurrent = try page(try await call(dot, cursor: edited.nextCursor))
            try check(
                secondCurrent.events.count == 1 && secondCurrent.events[0].paneID == second.id,
                "new grant scope resumes only its own events")
        }
    }
}
