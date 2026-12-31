import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPI
import AwesoMuxLocalAPIAccess
import AwesoMuxTestSupport
import Darwin
import Foundation

extension LocalAPIE2E.GrantJourney {
    func installServerHandler() {
        let initialStore = self.initialStore
        let profile = self.profile
        let roster = self.roster
        let captureGate = self.captureGate
        var server: LocalAPIServer?
        initialStore.setGlobalAccessHandler { [weak initialStore] enabled in
            guard let initialStore else { return }
            if enabled {
                let listener = try LocalAPIE2E.makeGrantServer(
                    profile: profile, accessStore: initialStore, roster: roster, captureGate: captureGate
                )
                initialStore.setInvalidationHandler { [weak listener] connectionID in
                    listener?.invalidate(connectionID: connectionID)
                }
                listener.start()
                server = listener
            } else {
                server?.stop()
                server = nil
            }
        }
    }

    func checkRevocation() async throws {
        try initialStore.revoke(connectionID: firstGrant.id)
        let revoked = try await Task.detached { [profile, firstGrant, credentials] in
            try LocalAPIClient.call(
                LocalAPIRequest(
                    profile: profile,
                    operation: .listAgents,
                    connectionID: firstGrant.id,
                    credential: credentials[0]
                )
            )
        }.value
        try check(
            revoked.error == .permissionDenied && revoked.agents == nil
                && !FileManager.default.fileExists(atPath: firstTokenURL.path),
            "revocation denies a retained credential and removes its token file"
        )
        let secondAfterRevoke = try await LocalAPIE2E.callHelper(
            helper: helper,
            profile: profile,
            name: secondGrant.label
        )
        try check(secondAfterRevoke.error == nil && secondAfterRevoke.agents != nil, "revoking Client A leaves Client B working")

    }

    func checkSlowReader() async throws {
        roster.repeatCurrentAgents(count: 350)
        let slowClient = try E2ESlowClient(
            profile: profile,
            connectionID: slowGrant.id,
            credential: LocalAPICredential.decode(credentials[2])!
        )
        try await Task.detached { try slowClient.waitForResponseStart() }.value
        try initialStore.revoke(connectionID: slowGrant.id)
        roster.setAgents(agents)
        let independentRead = try await LocalAPIE2E.callHelper(
            helper: helper, profile: profile, name: secondGrant.label
        )
        try check(independentRead.error == nil && independentRead.agents != nil, "another client progresses after slow-reader revocation")
        let completeFrame = try await Task.detached { try slowClient.receivedCompleteFrameAfterEOF() }.value
        try check(!completeFrame, "slow reader cannot complete a response after revocation")
        roster.setAgents(agents)

    }

    func checkGlobalDisable() async throws {
        captureGate.arm()
        let disabling = Task.detached { [profile, helper, secondGrant] in
            try await LocalAPIE2E.callHelper(
                helper: helper,
                profile: profile,
                name: secondGrant.label
            )
        }
        await captureGate.waitUntilEntered()
        try initialStore.setGloballyEnabled(false)
        captureGate.release()
        let disabledInFlight = try await disabling.value
        try check(
            disabledInFlight.error != nil && disabledInFlight.agents == nil,
            "global disable prevents an in-flight response"
        )
        let disabledNewRead = try await LocalAPIE2E.callHelper(
            helper: helper,
            profile: profile,
            name: secondGrant.label
        )
        try check(
            disabledNewRead.error == .appUnavailable && disabledNewRead.agents == nil,
            "global disable removes the socket and blocks new reads")
        try initialStore.setGloballyEnabled(true)

    }

    func checkRestart() async throws {
        initialStore.relinquishAuthority()
        try await waitForStoppedEndpoint(profile: profile)
        let restartedStore = LocalAPIAccessStore(profile: profile, supportDirectoryURL: supportDirectory)
        try check(
            restartedStore.ownsAuthority && restartedStore.loadFailure == nil
                && restartedStore.state.globallyEnabled && restartedStore.state.connections.map(\.id) == [secondGrant.id]
                && restartedStore.state.connections.first?.level == .observe
                && restartedStore.state.connections.first?.statusScope == .allWorkspaces,
            "global state and remaining grants persist across restart"
        )
        let restartedServer = try LocalAPIE2E.makeGrantServer(
            profile: profile,
            accessStore: restartedStore,
            roster: roster,
            captureGate: captureGate
        )
        restartedStore.setInvalidationHandler { [weak restartedServer] connectionID in
            restartedServer?.invalidate(connectionID: connectionID)
        }
        restartedServer.start()
        defer {
            restartedServer.stop()
            restartedStore.relinquishAuthority()
        }
        let afterRestart = try await LocalAPIE2E.callHelper(
            helper: helper,
            profile: profile,
            name: secondGrant.label
        )
        try check(afterRestart.error == nil && afterRestart.agents != nil, "remaining helper credential works after app restart")

        restartedServer.stop()
        restartedStore.relinquishAuthority()
    }

    func checkLegacyAccess() throws {
        let accessFile = accessDirectory.appending(path: "access.json")
        let currentData = try Data(contentsOf: accessFile)
        guard var mixed = try JSONSerialization.jsonObject(with: currentData) as? [String: Any],
            var mixedRows = mixed["connections"] as? [[String: Any]], var phone = mixedRows.first
        else { throw E2EFailure(message: "Could not prepare mixed access state fixture") }
        phone["id"] = UUID().uuidString
        phone["kind"] = "companion"
        phone["companion"] = ["port": 12345]
        mixedRows.insert(phone, at: 0)
        mixed["connections"] = mixedRows
        try JSONSerialization.data(withJSONObject: mixed).write(to: accessFile)
        let mixedStore = LocalAPIAccessStore(profile: profile, supportDirectoryURL: supportDirectory)
        try check(
            mixedStore.loadFailure == nil
                && mixedStore.state == (try LocalAPIContract.decoder().decode(LocalAPIAccessState.self, from: currentData)),
            "retired phone pairings drop on load and agent grants survive"
        )
        mixedStore.relinquishAuthority()
        try checkLegacySchema(currentData: currentData, accessFile: accessFile)
    }

    private func checkLegacySchema(currentData: Data, accessFile: URL) throws {
        guard var legacy = try JSONSerialization.jsonObject(with: currentData) as? [String: Any],
            var legacyConnections = legacy["connections"] as? [[String: Any]]
        else { throw E2EFailure(message: "Could not prepare legacy access state fixture") }
        for index in legacyConnections.indices { legacyConnections[index].removeValue(forKey: "level") }
        legacy["connections"] = legacyConnections
        struct SchemaCase {
            let version: Any
            let failure: LocalAPIAccessFailure?
            let name: String
        }
        for sample in [
            SchemaCase(version: 1, failure: nil, name: "schema-1 access state starts empty and disabled"),
            SchemaCase(version: true, failure: .preservedInvalidState, name: "boolean schema version is rejected as invalid state"),
        ] {
            let failure = sample.failure
            let name = sample.name
            legacy["schemaVersion"] = sample.version
            try JSONSerialization.data(withJSONObject: legacy).write(to: accessFile)
            let loaded = LocalAPIAccessStore(profile: profile, supportDirectoryURL: supportDirectory)
            try check(
                loaded.ownsAuthority && loaded.loadFailure == failure
                    && !loaded.state.globallyEnabled && loaded.state.connections.isEmpty,
                name
            )
            if failure == nil {
                let persisted = try JSONSerialization.jsonObject(with: Data(contentsOf: accessFile)) as? [String: Any]
                try check(
                    persisted?["schemaVersion"] as? Int == 2
                        && persisted?["globallyEnabled"] as? Bool == false
                        && (persisted?["connections"] as? [Any])?.isEmpty == true,
                    "schema-1 access state is replaced on disk with disabled schema 2"
                )
            }
            loaded.relinquishAuthority()
        }
    }

    func checkCredentialPrivacy() throws {
        let credentialNeedles = credentials.flatMap { encoded -> [Data] in
            [LocalAPICredential.decode(encoded)!, Data(encoded.utf8)]
        }
        let artifactFiles = (FileManager.default.enumerator(at: artifact, includingPropertiesForKeys: nil)?.allObjects as? [URL]) ?? []
        let artifactData = try artifactFiles.filter(\.isFileURL).reduce(into: Data()) { aggregate, url in
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { return }
            aggregate.append(try Data(contentsOf: url))
        }
        try check(
            credentialNeedles.allSatisfy { !artifactData.contains($0) },
            "E2E artifacts contain no raw or encoded credentials"
        )
    }
}
