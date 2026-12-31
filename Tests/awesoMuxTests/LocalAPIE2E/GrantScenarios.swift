import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPI
import AwesoMuxLocalAPIAccess
import AwesoMuxTestSupport
import Darwin
import Foundation

extension LocalAPIE2E {
    @MainActor
    static func runGrantScenarios(
        helper: String,
        artifact: URL,
        agents inputAgents: [LocalAPIAgent]
    ) async throws -> [String] {
        guard inputAgents.count == 2 else { throw E2EFailure(message: "grant scenarios need two agents") }
        let profile = "development:" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        let supportDirectory = try fixtureSupportDirectory(profile)
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        let agents = [inputAgents[0], Self.inAnotherWorkspace(inputAgents[1])]
        var checks: [String] = []
        func check(_ condition: Bool, _ name: String) throws {
            guard condition else { throw E2EFailure(message: name) }
            checks.append(name)
            print("PASS: \(name)")
        }

        let roster = E2EAgentRoster(agents)
        let captureGate = E2ECaptureGate()
        let initialStore = LocalAPIAccessStore(
            profile: profile,
            supportDirectoryURL: supportDirectory
        )
        try check(initialStore.ownsAuthority && initialStore.loadFailure == nil, "isolated grant store owns its profile authority")
        let firstGrant = try initialStore.registerAgent(name: "Client A", scope: .workspace(agents[0].workspaceID))
        let secondGrant = try initialStore.registerAgent(name: "Client B", scope: .allWorkspaces)
        let slowGrant = try initialStore.registerAgent(name: "Slow reader", scope: .allWorkspaces)
        let registrations = [firstGrant, secondGrant, slowGrant]
        let firstTokenURL = supportDirectory.appending(path: "agents/Client A.token")
        try checkRegistration(initialStore: initialStore, firstTokenURL: firstTokenURL, registrations: registrations, check: check)
        let credentials = try registrations.map {
            try LocalAPIAgentToken.load(name: $0.label, supportDirectory: supportDirectory).credential
        }
        let accessDirectory = supportDirectory.appending(path: "LocalAPI", directoryHint: .isDirectory)
        let scenario = GrantJourney(
            helper: helper, profile: profile, artifact: artifact, supportDirectory: supportDirectory, firstTokenURL: firstTokenURL,
            accessDirectory: accessDirectory, agents: agents, roster: roster, captureGate: captureGate, initialStore: initialStore,
            firstGrant: firstGrant, secondGrant: secondGrant, slowGrant: slowGrant, credentials: credentials, check: check)
        try scenario.checkSavedCredentials()
        scenario.installServerHandler()
        defer { initialStore.relinquishAuthority() }

        try await scenario.checkCredentialFailures()
        try await scenario.checkScopes()
        try await scenario.checkScopeChanges()
        try await scenario.checkPersistence()
        try await scenario.checkRevocation()
        try await scenario.checkSlowReader()
        try await scenario.checkGlobalDisable()
        try await scenario.checkRestart()
        try scenario.checkLegacyAccess()
        try scenario.checkCredentialPrivacy()
        try writeGrantReport(checks: checks, profile: profile, artifact: artifact)
        return checks
    }

    @MainActor private static func checkRegistration(
        initialStore: LocalAPIAccessStore, firstTokenURL: URL, registrations: [LocalAPIConnectionGrant],
        check: (Bool, String) throws -> Void
    ) throws {
        let firstGrant = registrations[0]
        let mode = try FileManager.default.attributesOfItem(atPath: firstTokenURL.path)[.posixPermissions] as? NSNumber
        try check(firstGrant.level == .observe && mode?.intValue == 0o600, "registration defaults to Observe and writes a 0600 token")
        do {
            _ = try initialStore.registerAgent(name: "client a", scope: .allWorkspaces)
            throw E2EFailure(message: "Duplicate agent name was accepted")
        } catch LocalAPIAccessFailure.duplicateName {
            try check(initialStore.state.connections == registrations, "case-insensitive duplicate registration leaves grants intact")
        }
        do {
            _ = try initialStore.registerAgent(name: ".hidden", scope: .allWorkspaces)
            throw E2EFailure(message: "agent name with a leading period is refused")
        } catch LocalAPIAccessFailure.invalidLabel {
            try check(initialStore.state.connections == registrations, "agent name with a leading period is refused")
        }
    }

    private static func writeGrantReport(checks: [String], profile: String, artifact: URL) throws {
        let grantReport: [String: Any] = [
            "kind": "profile-scoped grant authorization through helper token files",
            "profile": profile,
            "checks": checks,
            "credentials": "omitted",
        ]
        try JSONSerialization.data(withJSONObject: grantReport, options: [.prettyPrinted, .sortedKeys]).write(
            to: artifact.appending(path: "grant-report.json")
        )
    }

    @MainActor
    private static func inAnotherWorkspace(_ agent: LocalAPIAgent) -> LocalAPIAgent {
        return LocalAPIAgent(
            paneID: agent.paneID,
            workspaceID: UUID(),
            workspaceName: agent.workspaceName,
            provider: agent.provider,
            executionLocation: agent.executionLocation,
            availability: agent.availability,
            state: agent.state,
            attentionReason: agent.attentionReason,
            unreadCount: agent.unreadCount,
            stateProvenance: agent.stateProvenance,
            observedAt: agent.observedAt,
            capturedAt: Date(),
            targetVersion: agent.targetVersion,
            identityEvidence: agent.identityEvidence,
            providerSessionID: agent.providerSessionID,
            capabilities: agent.capabilities
        )
    }

    @MainActor
    static func makeGrantServer(
        profile: String,
        accessStore: LocalAPIAccessStore,
        roster: E2EAgentRoster,
        captureGate: E2ECaptureGate
    ) throws -> LocalAPIServer {
        try LocalAPIServer(profile: profile, authorization: accessStore.runtimeAuthority.provider) { request, instance, lease in
            await captureGate.enterIfArmed()
            let scopedAgents = roster.current.filter {
                lease.statusScope.allows(workspaceID: $0.workspaceID)
            }
            return LocalAPIResponse(
                requestID: request.requestID,
                profile: profile,
                appInstanceID: instance,
                capturedAt: Date(),
                connectionStatus: request.operation == LocalAPIOperation.connectionStatus.rawValue ? .connected : nil,
                capabilities: request.operation == LocalAPIOperation.capabilities.rawValue ? LocalAPICapabilities() : nil,
                agents: request.operation == LocalAPIOperation.listAgents.rawValue ? scopedAgents : nil
            )
        }
    }

}

extension LocalAPIE2E {
    @MainActor struct GrantJourney {
        let helper: String
        let profile: String
        let artifact: URL
        let supportDirectory: URL
        let firstTokenURL: URL
        let accessDirectory: URL
        let agents: [LocalAPIAgent]
        let roster: E2EAgentRoster
        let captureGate: E2ECaptureGate
        let initialStore: LocalAPIAccessStore
        let firstGrant: LocalAPIConnectionGrant
        let secondGrant: LocalAPIConnectionGrant
        let slowGrant: LocalAPIConnectionGrant
        let credentials: [String]
        let check: @MainActor (Bool, String) throws -> Void

        func checkSavedCredentials() throws {
            let savedState = try Data(contentsOf: supportDirectory.appending(path: "LocalAPI/access.json"))
            try check(
                credentials.allSatisfy { credential in
                    let raw = LocalAPICredential.decode(credential)!
                    return !savedState.contains(Data(raw.base64EncodedString().utf8)) && !savedState.contains(Data(credential.utf8))
                },
                "saved grants contain no agent tokens"
            )
        }

        func checkCredentialFailures() async throws {
            let disabled = try await LocalAPIE2E.callHelper(
                helper: helper,
                profile: profile,
                name: firstGrant.label
            )
            try check(
                disabled.error == .appUnavailable && disabled.agents == nil, "registration leaves the socket closed while access is off")

            let missing = try await LocalAPIE2E.callHelper(
                helper: helper,
                profile: profile,
                name: "Missing agent"
            )
            try check(missing.error == .credentialUnavailable && missing.agents == nil, "unregistered name fails before requesting content")

            try initialStore.setGloballyEnabled(true)
            let labelOnly = try await Task.detached { [profile, firstGrant] in
                try LocalAPIClient.call(
                    LocalAPIRequest(
                        profile: profile,
                        operation: .listAgents,
                        connectionID: firstGrant.id
                    )
                )
            }.value
            try check(
                labelOnly.error == .permissionDenied && labelOnly.agents == nil, "connection identity without its credential is denied")

            let wrongCredential = try LocalAPIAgentToken.generate()
            let wrong = try await Task.detached { [profile, firstGrant] in
                try LocalAPIClient.call(
                    LocalAPIRequest(
                        profile: profile,
                        operation: .listAgents,
                        connectionID: firstGrant.id,
                        credential: LocalAPICredential.encode(wrongCredential)
                    )
                )
            }.value
            try check(wrong.error == .permissionDenied && wrong.agents == nil, "wrong credential fails closed without metadata")

            let crossProfile = "development:" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
            let crossProfileResponse = try await LocalAPIE2E.callHelper(
                helper: helper,
                profile: crossProfile,
                name: firstGrant.label
            )
            try check(
                crossProfileResponse.error == .credentialUnavailable && crossProfileResponse.agents == nil,
                "token files are isolated by profile"
            )

        }

        func checkScopes() async throws {
            let first = try await LocalAPIE2E.callHelper(
                helper: helper,
                profile: profile,
                name: firstGrant.label
            )
            let second = try await LocalAPIE2E.callHelper(
                helper: helper,
                profile: profile,
                name: secondGrant.label
            )
            try check(
                first.error == nil && first.agents?.map(\.paneID) == [agents[0].paneID],
                "Client A receives only its selected workspace"
            )
            try check(
                second.error == nil && Set(second.agents?.map(\.paneID) ?? []) == Set(agents.map(\.paneID)),
                "Client B receives all workspaces"
            )
            let agentDirectory = supportDirectory.appending(path: "agents")
            try FileManager.default.createSymbolicLink(
                at: agentDirectory.appending(path: "Linked agent.token"),
                withDestinationURL: agentDirectory.appending(path: "Client B.token")
            )
            let linked = try await LocalAPIE2E.callHelper(helper: helper, profile: profile, name: "Linked agent")
            try check(linked.error == .credentialUnavailable && linked.agents == nil, "helper refuses a symlinked token file")

            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: firstTokenURL.path)
            let permissive = try await LocalAPIE2E.callHelper(helper: helper, profile: profile, name: firstGrant.label)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: firstTokenURL.path)
            try check(permissive.error == .credentialUnavailable && permissive.agents == nil, "helper refuses a 0644 token file")

            let capabilities = try await LocalAPIE2E.callHelper(
                helper: helper,
                profile: profile,
                name: secondGrant.label,
                operation: .capabilities
            )
            try check(
                capabilities.capabilities?.context == true
                    && capabilities.capabilities?.instructions == false
                    && capabilities.capabilities?.monitoring == false,
                "context is supported while instructions and monitoring remain unavailable"
            )

        }

        func checkScopeChanges() async throws {
            for (scope, level): (LocalAPITargetScope, LocalAPIAccessLevel) in [
                (.workspace(agents[1].workspaceID), .observe), (.workspace(agents[1].workspaceID), .control),
            ] {
                captureGate.arm()
                let editing = Task.detached { [profile, helper, firstGrant] in
                    try await LocalAPIE2E.callHelper(helper: helper, profile: profile, name: firstGrant.label)
                }
                await captureGate.waitUntilEntered()
                try initialStore.updateAgentGrant(connectionID: firstGrant.id, level: level, scope: scope)
                captureGate.release()
                let editedInFlight = try await editing.value
                try check(
                    editedInFlight.error != nil && editedInFlight.agents == nil,
                    "\(level.rawValue) grant edit during capture cuts the live connection"
                )
            }
            let edited = try await LocalAPIE2E.callHelper(helper: helper, profile: profile, name: firstGrant.label)
            try check(edited.agents?.map(\.paneID) == [agents[1].paneID], "updated workspace scope applies to the next read")

        }

        func checkPersistence() async throws {
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: accessDirectory.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: accessDirectory.path) }
            var scopeSaveFailed = false
            do {
                try initialStore.updateAgentGrant(
                    connectionID: firstGrant.id, level: .control, scope: .workspace(agents[0].workspaceID)
                )
            } catch LocalAPIAccessFailure.persistenceFailed {
                scopeSaveFailed = true
            }
            try check(
                scopeSaveFailed && initialStore.persistenceFailureMessage != nil,
                "failed scope save keeps a visible retry state"
            )
            let deniedAfterFailedSave = try await LocalAPIE2E.callHelper(
                helper: helper,
                profile: profile,
                name: firstGrant.label
            )
            try check(
                deniedAfterFailedSave.error == .permissionDenied && deniedAfterFailedSave.agents == nil,
                "failed scope save denies the connection immediately"
            )
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: accessDirectory.path)
            try initialStore.retryPersistence()
            let retried = try await LocalAPIE2E.callHelper(
                helper: helper,
                profile: profile,
                name: firstGrant.label
            )
            let persistedData = try Data(contentsOf: accessDirectory.appending(path: "access.json"))
            let persistedDecoder = JSONDecoder()
            persistedDecoder.dateDecodingStrategy = .iso8601
            let persistedState = try persistedDecoder.decode(LocalAPIAccessState.self, from: persistedData)
            try check(
                initialStore.persistenceFailureMessage == nil
                    && retried.agents?.map(\.paneID) == [agents[0].paneID]
                    && persistedState.connections.first(where: { $0.id == firstGrant.id })?.statusScope
                        == .workspace(agents[0].workspaceID),
                "retry persists and restores the requested scope"
            )

        }
    }
}
