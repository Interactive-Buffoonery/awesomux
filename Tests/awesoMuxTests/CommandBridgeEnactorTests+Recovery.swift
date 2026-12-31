import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxTestSupport
import Foundation
import Observation
import Synchronization
import Testing
@testable import awesoMux

extension CommandBridgeEnactorTests {
    enum ExistingOnlyFailsClosedCase: String, CaseIterable {
        case failedExistingOnlyAttachDoesNotRespawn
        case rejectedRecoveryIdentityDoesNotEstablish
        case existingOnlyRequiresArmedStatus = "existingOnlyWithoutArmedStatusFailsClosed"
    }

    @Test(arguments: ExistingOnlyFailsClosedCase.allCases)
    func existingOnlyFailsClosed(_ scenario: ExistingOnlyFailsClosedCase) async throws {
        switch scenario {
        case .failedExistingOnlyAttachDoesNotRespawn:
            try await checkFailedExistingOnlyAttachDoesNotRespawn()
        case .rejectedRecoveryIdentityDoesNotEstablish:
            try await checkRejectedRecoveryIdentityDoesNotEstablish()
        case .existingOnlyRequiresArmedStatus:
            try await checkExistingOnlyRequiresArmedStatus()
        }
    }

    private func checkFailedExistingOnlyAttachDoesNotRespawn() async throws {
        let sessionID = try #require(
            TerminalSessionID(rawValue: "77777777-7777-4777-8777-777777777777"))
        let existingOnly = TerminalBackendMetadata(rawValue: "amx:v1:existing-only")
        let fixture = try makeFixture(
            sessionID: sessionID,
            pane: TerminalPane(
                terminalSessionID: sessionID,
                terminalBackendMetadata: existingOnly,
                title: "recover",
                workingDirectory: "/tmp/recover",
                executionPlan: .local
            )
        )
        let enactor = fixture.view.commandBridgeEnactor
        let channel = try #require(AmxBackend.makeStatusChannel(for: sessionID))
        defer { try? FileManager.default.removeItem(at: channel.fileURL) }
        SessionRecoveryConfirmationCenter.shared.begin(
            sessionID, daemonPID: 42, createdEpoch: 100
        )
        let expectationToken = try #require(
            SessionRecoveryConfirmationCenter.shared.expectationToken(for: sessionID)
        )
        enactor.sessionID = sessionID
        enactor.beginStatusWatch(
            channel: channel, recoveryExpectationToken: expectationToken
        )
        SessionRecoveryConfirmationCenter.shared.didStartAttach(sessionID)

        fixture.view.applyPostSpawnPaneState(for: .bridgeAttach("amx attach --existing …"))
        #expect(fixture.livePane?.terminalBackendMetadata == existingOnly)

        #expect(fixture.view.handleChildExited())
        await Task.yield()

        #expect(enactor.errorLatched)
        #expect(enactor.respawnLedger.respawnAttempts == 0)
        #expect(
            fixture.livePane?.terminalBackendMetadata.amxAttachDisposition == .existingOnly
        )
        #expect(
            await SessionRecoveryConfirmationCenter.shared.wait(
                for: sessionID, timeout: .milliseconds(10)
            ) == false
        )
    }

    private func checkRejectedRecoveryIdentityDoesNotEstablish() async throws {
        let sessionID = try #require(
            TerminalSessionID(rawValue: "66666666-6666-4666-8666-666666666666"))
        let existingOnly = TerminalBackendMetadata(rawValue: "amx:v1:existing-only")
        let fixture = try makeFixture(
            sessionID: sessionID,
            pane: TerminalPane(
                terminalSessionID: sessionID,
                terminalBackendMetadata: existingOnly,
                title: "recover",
                workingDirectory: "/tmp/recover",
                executionPlan: .local
            )
        )
        let enactor = fixture.view.commandBridgeEnactor
        SessionRecoveryConfirmationCenter.shared.begin(
            sessionID, daemonPID: 42, createdEpoch: 100
        )
        let token = try #require(
            SessionRecoveryConfirmationCenter.shared.expectationToken(for: sessionID)
        )
        enactor.sessionID = sessionID

        enactor.handleStatusEvents(
            [try attachedEvent(pid: 99, createdAt: 101, sessionID: sessionID)],
            recoveryExpectationToken: token
        )

        #expect(enactor.errorLatched)
        #expect(fixture.livePane?.terminalBackendMetadata == existingOnly)
        #expect(enactor.respawnLedger.respawnAttempts == 0)

        enactor.sessionExistsProvider = { _ in
            Issue.record("rejected recovery must not enter the legacy probe")
            return true
        }
        enactor.beginExitSupervision(exitCode: 0)
        await Task.yield()

        #expect(enactor.errorLatched)
        #expect(enactor.respawnLedger.respawnAttempts == 0)
        #expect(
            fixture.livePane?.terminalBackendMetadata.amxAttachDisposition == .existingOnly
        )
        #expect(
            await SessionRecoveryConfirmationCenter.shared.wait(
                for: sessionID, timeout: .milliseconds(10)
            ) == false
        )
    }

    private func checkExistingOnlyRequiresArmedStatus() async throws {
        let sessionID = try #require(
            TerminalSessionID(rawValue: "55555555-5555-4555-8555-555555555555"))
        let fixture = try makeFixture(
            sessionID: sessionID,
            pane: TerminalPane(
                terminalSessionID: sessionID,
                terminalBackendMetadata: TerminalBackendMetadata(
                    rawValue: "amx:v1:existing-only"
                ),
                title: "recover",
                workingDirectory: "/tmp/recover",
                executionPlan: .local
            )
        )
        let host = TestHost(fixture: fixture)
        host.hasNativeSurface = true
        let enactor = CommandBridgeEnactor(host: host)
        enactor.errorLatched = true
        SessionRecoveryConfirmationCenter.shared.begin(
            sessionID, daemonPID: 42, createdEpoch: 100
        )
        SessionRecoveryConfirmationCenter.shared.didStartAttach(sessionID)
        enactor.sessionID = sessionID
        enactor.sessionExistsProvider = { _ in
            Issue.record("existing-only failure must not enter the legacy probe")
            return true
        }

        enactor.beginExitSupervision(exitCode: 0)
        await Task.yield()

        #expect(enactor.errorLatched)
        #expect(host.disposeCount == 1 && !host.hasNativeSurface)
        #expect(enactor.respawnLedger.respawnAttempts == 0)
        #expect(
            fixture.livePane?.terminalBackendMetadata.amxAttachDisposition == .existingOnly
        )
        #expect(
            await SessionRecoveryConfirmationCenter.shared.wait(
                for: sessionID, timeout: .milliseconds(10)
            ) == false
        )
    }

    /// A plain local shell has no managed bridge identity, so libghostty keeps
    /// its normal child-exit handling and press-any-key behavior.

    @Test("manual reconnect announces its attempt and relatches on failure")
    func manualReconnectSequence() throws {
        let fixture = try makeRemoteOwnedFixture()
        let enactor = fixture.view.commandBridgeEnactor
        var announcements: [Announcement] = []
        enactor.announceRemoteReconnected = { host, _ in
            announcements.append(.remoteReconnected(host: host))
        }
        enactor.announceRemoteReconnectStarted = { host, _ in
            announcements.append(.remoteReconnectStarted(host: host))
        }
        enactor.sessionID = fixture.sessionID
        enactor.markError()
        #expect(fixture.livePane?.remoteReconnect == .disconnected(.init(target: try remoteOwnedTarget())))
        enactor.beginManualReconnect()
        #expect(fixture.livePane?.remoteReconnect == .reconnecting(.init(target: try remoteOwnedTarget())))

        // The spawn succeeds — libghostty forked a local ssh child. That says
        // nothing about `example.invalid`, which by RFC 2606 can never resolve,
        // so this models every unreachable-host/pending-auth/missing-zmx
        // reconnect: the local process starts and the attach still fails.
        fixture.view.applyPostSpawnPaneState(for: .remoteOwnedAttach("ssh …"))

        #expect(announcements == [.remoteReconnectStarted(host: "example.invalid")])
        // The overlay still clears on spawn (there is no `attached` event to
        // wait for), so the announcement is the only thing standing between a
        // VoiceOver user and a false "you're back" — assert the overlay
        // behaviour is unchanged so this can't silently pass by regressing it.
        #expect(fixture.livePane?.remoteReconnect == nil)
        #expect(!enactor.errorLatched)

        // ssh then reports the failure it was always going to report. The pane
        // re-latches and the disconnected overlay owns the failure voice; what
        // must never appear anywhere in this sequence is a success claim.
        enactor.beginExitSupervision(exitCode: 255)

        #expect(enactor.errorLatched)
        #expect(announcements == [.remoteReconnectStarted(host: "example.invalid")])
    }

    enum PostSpawnStateCase: String, CaseIterable {
        case onlyBridgeAttachMarksEstablished = "onlyBridgeAttachStampsEstablishedMetadata"
        case remoteOwnedSpawnKeepsAgentChrome
    }

    @Test(arguments: [false, true], [false, true])
    func savedPaneRequiresConfirmedAttach(confirmed: Bool, heal: Bool) throws {
        let pane = TerminalPane(title: "unconfirmed attach", workingDirectory: "/tmp", executionPlan: .local)
        let fixture = try makeFixture(sessionID: pane.terminalSessionID, pane: pane)
        let enactor = fixture.view.commandBridgeEnactor
        enactor.attachCommandProvider = { _, _, _, _ in "amx attach" }
        let launch = enactor.prepareAttach(for: pane, bridgeEnabled: true)
        defer { enactor.beginStatusWatch(channel: nil) }
        #expect(enactor.statusWatcher?.isArmed == true)
        fixture.view.applyPostSpawnPaneState(for: launch)
        if confirmed {
            enactor.handleStatusEvents([
                try attachedEvent(pid: 100, createdAt: 1, sessionID: pane.terminalSessionID, created: true)
            ])
        }
        if heal {
            enactor.latestSessionEndReason = .unknown
            enactor.beginExitSupervision(exitCode: 1)
        }
        let savedPane = try #require(fixture.livePane)
        #expect(savedPane.terminalBackendMetadata == (confirmed ? establishedMetadata : .empty))

        // A new runtime models quitting before the first confirmed attachment.
        let relaunched = try makeFixture(sessionID: pane.terminalSessionID, pane: savedPane)
        let reattach = relaunched.view.commandBridgeEnactor
        reattach.attachCommandProvider = { _, _, _, _ in "amx attach" }
        _ = reattach.prepareAttach(for: savedPane, bridgeEnabled: true)
        defer { reattach.beginStatusWatch(channel: nil) }
        reattach.handleStatusEvents([
            try attachedEvent(pid: 200, createdAt: 2, sessionID: pane.terminalSessionID, created: true)
        ])
        #expect((relaunched.runtime.restartedSessionNotices[pane.id] != nil) == confirmed)
        #expect(relaunched.livePane?.terminalBackendMetadata == establishedMetadata)
    }

    @Test(arguments: PostSpawnStateCase.allCases)
    func postSpawnState(_ scenario: PostSpawnStateCase) throws {
        switch scenario {
        case .onlyBridgeAttachMarksEstablished:
            let remoteOwned = try makeRemoteOwnedFixture()
            // `established` names a LOCAL amx session; stamping it for a remote-owned
            // pane points the Path Bar's `amx cwd` poll at an id no local daemon has.
            remoteOwned.view.applyPostSpawnPaneState(for: .remoteOwnedAttach("ssh …"))
            #expect(remoteOwned.livePane?.terminalBackendMetadata == .empty)

            let bridge = try makeFixture()
            bridge.store.updateTerminalBackendMetadata(
                sessionID: bridge.hostSessionID,
                paneID: bridge.paneID,
                metadata: .empty
            )
            bridge.view.applyPostSpawnPaneState(for: .bridgeAttach("amx attach …"))
            #expect(bridge.livePane?.terminalBackendMetadata == establishedMetadata)

            bridge.store.updateTerminalBackendMetadata(
                sessionID: bridge.hostSessionID, paneID: bridge.paneID, metadata: .empty
            )
            // A channel whose watcher cannot arm must retain the legacy path.
            bridge.view.commandBridgeEnactor.beginStatusWatch(
                channel: AmxStatusChannel(
                    fileURL: URL(fileURLWithPath: "/tmp/missing-amx-status-\(UUID().uuidString)"), token: "fixture"
                ))
            defer { bridge.view.commandBridgeEnactor.beginStatusWatch(channel: nil) }
            #expect(bridge.view.commandBridgeEnactor.statusWatcher?.isArmed == false)
            bridge.view.applyPostSpawnPaneState(for: .bridgeAttach("amx attach …"))
            #expect(bridge.livePane?.terminalBackendMetadata == establishedMetadata)
        case .remoteOwnedSpawnKeepsAgentChrome:
            // A remote-owned attach re-joins a session that survives on the far
            // host, so a live agent's identity must survive with it — unlike a fresh
            // local shell, whose restored chrome is definitionally dead.
            let remoteOwned = try makeRemoteOwnedFixture(agentKind: .codex)
            remoteOwned.view.applyPostSpawnPaneState(for: .remoteOwnedAttach("ssh …"))
            #expect(remoteOwned.livePane?.agentKind == AgentKind.codex)

            let local = try makeAgentFixture()
            local.view.applyPostSpawnPaneState(for: .localShell)
            #expect(local.livePane?.agentKind == AgentKind.shell)
        }
    }

    enum RemoteOwnedSpawnCase: String, CaseIterable {
        case remoteOwnedSurfaceSpawnsSSHCommand
        case remoteReentryKeepsSessionWithoutBridge = "remoteOwnedKeepsSessionAcrossReentryWithBridgeDisabled"
    }

    @Test(arguments: RemoteOwnedSpawnCase.allCases)
    func remoteOwnedSpawn(_ scenario: RemoteOwnedSpawnCase) throws {
        switch scenario {
        case .remoteOwnedSurfaceSpawnsSSHCommand:
            let fixture = try makeRemoteOwnedFixture()
            let spawned = SpawnedCommandBox()
            fixture.runtime.createSurfaceOverride = { _, _, _, command in
                spawned.record(command)
                return nil
            }
            fixture.view.commandBridgeEnactor.remoteOwnedAttachCommandProvider = { _, sessionName, _ in
                "remote-owned-\(sessionName.rawValue)"
            }

            fixture.view.createSurfaceIfNeeded()

            #expect(spawned.commands == ["remote-owned-work"])
            #expect(!fixture.view.commandBridgeErrorLatched)
            #expect(fixture.view.commandBridgeEnactor.statusChannel == nil)
            #expect(statusFileNames(for: fixture.sessionID).isEmpty)
        case .remoteReentryKeepsSessionWithoutBridge:
            let fixture = try makeRemoteOwnedFixture(bridgeEnabled: false)
            let enactor = fixture.view.commandBridgeEnactor
            let spawned = SpawnedCommandBox()
            fixture.runtime.createSurfaceOverride = { _, _, _, command in
                spawned.record(command)
                return nil
            }
            enactor.remoteOwnedAttachCommandProvider = { _, sessionName, _ in
                "remote-owned-\(sessionName.rawValue)"
            }

            fixture.view.createSurfaceIfNeeded()
            #expect(enactor.sessionID == fixture.sessionID)
            let record = try #require(enactor.recoveryRecord)

            // `surface` stays nil here, exactly as it does while a real spawn is
            // pending, so later layout passes re-enter. The bridge-disabled
            // pre-clear says nothing about a pane whose session lives on the far
            // host and must leave it alone. The identity check is the assertion that
            // bites: a clear discards the record and mints a replacement.
            fixture.view.createSurfaceIfNeeded()

            #expect(enactor.sessionID == fixture.sessionID)
            #expect(enactor.recoveryRecord === record)
            #expect(spawned.commands == ["remote-owned-work", "remote-owned-work"])
        }
    }
}
