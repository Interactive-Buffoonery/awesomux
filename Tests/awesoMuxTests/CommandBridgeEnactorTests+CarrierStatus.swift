import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxTestSupport
import Foundation
import Observation
import Synchronization
import Testing
@testable import awesoMux

extension CommandBridgeEnactorTests {
    @Test("carrier status mint failure uses the direct SSH exit file")
    func remoteOwnedCarrierWithoutStatusFallsBack() throws {
        let fixture = try makeRemoteOwnedFixture(bridgeEnabled: true)
        let enactor = fixture.view.commandBridgeEnactor
        enactor.remoteOwnedCarrierCommandProvider = { _, _, _, _ in "carrier" }
        enactor.statusChannelProvider = { _ in nil }
        let launch = enactor.prepareAttach(for: fixture.view.pane, bridgeEnabled: true)
        guard case .remoteOwnedAttach = launch else {
            Issue.record("expected direct SSH fallback")
            return
        }
        #expect(enactor.remoteOwnedExitStatusFile != nil)
        #expect(enactor.statusWatcher == nil)
        enactor.remoteOwnedExitStatusConsumer = { _ in 0 }
        enactor.beginExitSupervision(exitCode: 0)
        #expect(!enactor.errorLatched)
        #expect(enactor.sessionID == nil)
    }

    @Test(arguments: [false, true])
    func remoteOwnedCarrierIgnoresBridgeToggle(bridgeEnabled: Bool) throws {
        let fixture = try makeRemoteOwnedFixture(bridgeEnabled: bridgeEnabled, agentKind: .codex)
        let enactor = fixture.view.commandBridgeEnactor
        defer { enactor.beginStatusWatch(channel: nil) }
        enactor.remoteOwnedCarrierCommandProvider = { id, status, execution, _ in
            #expect(execution.sessionName?.rawValue == "work")
            return "carrier \(id.rawValue) status=\(status != nil)"
        }
        let launch = enactor.prepareAttach(for: fixture.view.pane, bridgeEnabled: bridgeEnabled)
        #expect(launch == .bridgeAttach("carrier \(fixture.sessionID.rawValue) status=true"))
        #expect(enactor.statusWatcher?.isArmed == true)
        #expect(enactor.remoteOwnedExitStatusFile == nil)
        fixture.view.applyPostSpawnPaneState(for: launch)
        #expect(fixture.livePane?.terminalBackendMetadata == .amxRemoteCarrier)
        #expect(fixture.livePane?.localTerminalSessionName == fixture.sessionID.rawValue)
        enactor.handleStatusEvents([try attachedEvent(pid: 123, createdAt: 1, sessionID: fixture.sessionID)])
        #expect(fixture.livePane?.terminalBackendMetadata == .amxRemoteCarrier)
        #expect(fixture.livePane?.agentKind == AgentKind.codex)
        #expect(fixture.runtime.restartedSessionNotices[fixture.paneID] == nil)
        fixture.store.updateTerminalBackendMetadata(
            sessionID: fixture.hostSessionID, paneID: fixture.paneID,
            metadata: TerminalBackendMetadata(rawValue: "amx:recovery:existing"))
        fixture.view.pane = try #require(fixture.livePane)
        fixture.view.applyPostSpawnPaneState(for: launch)
        #expect(fixture.livePane?.terminalBackendMetadata.amxAttachDisposition == .existingOnly)
        enactor.beginExitSupervision(exitCode: 0)
        #expect(enactor.errorLatched)
        #expect(fixture.livePane?.terminalBackendMetadata.amxAttachDisposition == .existingOnly)
    }

    @Test(arguments: [false, true])
    func remoteOwnedCarrierExitPreservesSSHOutcome(bridgeEnabled: Bool) throws {
        for (reason, code): (SessionEndReason?, Int?) in [
            (.shellExit, 0), (.shellExit, 1), (.shellExit, 127), (.shellExit, 255),
            (.shellExit, nil), (.daemonDied, 0), (.detached, 0), (nil, nil),
        ] {
            let fixture = try makeRemoteOwnedFixture(bridgeEnabled: bridgeEnabled)
            let enactor = fixture.view.commandBridgeEnactor
            defer { enactor.beginStatusWatch(channel: nil) }
            enactor.sessionID = fixture.sessionID
            let channel = try #require(AmxBackend.makeStatusChannel(for: fixture.sessionID))
            enactor.beginStatusWatch(channel: channel)
            fixture.view.applyPostSpawnPaneState(for: .bridgeAttach("carrier"))
            enactor.latestSessionEndReason = reason
            enactor.latestSessionEndCode = code
            // Stale far-side OSC reports must never decide SSH's outcome.
            enactor.beginExitSupervision(exitCode: 0)
            if reason == .shellExit && code == 0 {
                #expect(!enactor.errorLatched)
                #expect(enactor.sessionID == nil)
            } else {
                #expect(enactor.errorLatched)
                #expect(fixture.livePane?.remoteReconnect == .disconnected(.init(target: try remoteOwnedTarget())))
                #expect(fixture.livePane?.terminalBackendMetadata == .empty)
            }
            #expect(enactor.respawnLedger.respawnAttempts == 0)
        }
    }

    enum NoStatusWatcherCase: String, CaseIterable {
        case statuslessAttachClearsWatcher = "noStatusAttachClearsPreviousStatusWatcher"
        case noWatcherWithoutBridgeCommand = "bridgeAttachWithoutChannelBearingCommandArmsNoWatcher"
        case remoteOwnedAttachHasNoStatus = "remoteOwnedPrepareAttachMintsNoStatusChannel"
        case remoteOwnedAttachDropsStaleStatusWatcher
    }

    @Test(arguments: NoStatusWatcherCase.allCases)
    func noStatusWatcher(_ scenario: NoStatusWatcherCase) throws {
        switch scenario {
        case .statuslessAttachClearsWatcher:
            try checkStatuslessAttachClearsWatcher()
        case .noWatcherWithoutBridgeCommand:
            try checkNoWatcherWithoutBridgeCommand()
        case .remoteOwnedAttachHasNoStatus:
            try checkRemoteOwnedAttachHasNoStatus()
        case .remoteOwnedAttachDropsStaleStatusWatcher:
            try checkRemoteOwnedAttachDropsStaleStatusWatcher()
        }
    }

    private func checkStatuslessAttachClearsWatcher() throws {
        let fixture = try makeFixture()
        let enactor = fixture.view.commandBridgeEnactor
        let channel = try #require(AmxBackend.makeStatusChannel(for: fixture.sessionID))
        defer { try? FileManager.default.removeItem(at: channel.fileURL) }

        enactor.beginStatusWatch(channel: channel)
        let previousWatcher = try #require(enactor.statusWatcher)
        #expect(previousWatcher.isArmed)
        #expect(enactor.statusChannel != nil)

        enactor.beginStatusWatch(channel: nil)

        #expect(!previousWatcher.isArmed)
        #expect(enactor.statusWatcher == nil)
        #expect(enactor.statusChannel == nil)
    }

    private func checkNoWatcherWithoutBridgeCommand() throws {
        let fixture = try makeFixture()
        let enactor = fixture.view.commandBridgeEnactor
        // The availability probe (`status == nil`) succeeds while the
        // channel-bearing rebuild fails. Arming off the mint alone would leave a
        // watcher on a file the spawned command never names, and the exit path
        // would then trust that permanently empty feed.
        enactor.attachCommandProvider = { sessionID, status, _, _ in
            status == nil ? "amx attach \(sessionID.rawValue)" : nil
        }

        let launch = enactor.prepareAttach(for: fixture.view.pane, bridgeEnabled: true)

        #expect(launch == .bridgeAttach("amx attach \(fixture.sessionID.rawValue)"))
        #expect(enactor.statusWatcher == nil)
        #expect(enactor.statusChannel == nil)
        #expect(statusFileNames(for: fixture.sessionID).isEmpty)
    }

    private func checkRemoteOwnedAttachHasNoStatus() throws {
        let fixture = try makeRemoteOwnedFixture()
        let enactor = fixture.view.commandBridgeEnactor
        var providedSessionName: RemoteSessionName?
        enactor.remoteOwnedAttachCommandProvider = { target, sessionName, _ in
            providedSessionName = sessionName
            return "ssh \(target.sshDestination) zmx attach \(sessionName.rawValue)"
        }

        let launch = enactor.prepareAttach(for: fixture.view.pane, bridgeEnabled: true)

        #expect(launch == .remoteOwnedAttach("ssh ed@example.invalid zmx attach work"))
        #expect(providedSessionName?.rawValue == "work")
        // Without the session id, `handleProcessExit` bails at its `sessionID
        // != nil` guard and the host silently closes a pane whose ssh died.
        #expect(enactor.sessionID == fixture.sessionID)
        // The far host reports into no local file: an armed watcher would sit on
        // a feed nothing ever writes, and the exit path must stay statusless.
        #expect(enactor.statusChannel == nil)
        #expect(enactor.statusWatcher == nil)
        #expect(statusFileNames(for: fixture.sessionID).isEmpty)

        // Control: prove the listing above can actually see a status file, so
        // the emptiness assertion isn't passing for the wrong reason.
        let channel = try #require(AmxBackend.makeStatusChannel(for: fixture.sessionID))
        defer { try? FileManager.default.removeItem(at: channel.fileURL) }
        #expect(statusFileNames(for: fixture.sessionID).count == 1)
    }

    private func checkRemoteOwnedAttachDropsStaleStatusWatcher() throws {
        let fixture = try makeRemoteOwnedFixture()
        let enactor = fixture.view.commandBridgeEnactor
        let channel = try #require(AmxBackend.makeStatusChannel(for: fixture.sessionID))
        defer { try? FileManager.default.removeItem(at: channel.fileURL) }

        // Models a pane re-pointed from a bridge session to a remote-owned one
        // without `handleSessionRepoint` having run first: the far host writes
        // nothing to this feed, so the arm must not survive the attach.
        enactor.beginStatusWatch(channel: channel)
        let staleWatcher = try #require(enactor.statusWatcher)
        #expect(staleWatcher.isArmed)

        _ = enactor.prepareAttach(for: fixture.view.pane, bridgeEnabled: true)

        #expect(!staleWatcher.isArmed)
        #expect(enactor.statusWatcher == nil)
        #expect(enactor.statusChannel == nil)
    }

    enum ForegroundEvidenceCase: String, CaseIterable {
        case foregroundCommUsesCurrentDaemon
        case nudgeForegroundCommFailsClosed
    }

    @Test(arguments: ForegroundEvidenceCase.allCases)
    func foregroundEvidence(_ scenario: ForegroundEvidenceCase) throws {
        switch scenario {
        case .foregroundCommUsesCurrentDaemon:
            let fixture = try makeFixture()
            let enactor = fixture.view.commandBridgeEnactor
            #expect(enactor.foregroundComm() == nil)

            enactor.sessionID = fixture.sessionID
            enactor.respawnLedger.recordAttach(AmxDaemonIncarnation(pid: 42, createdAt: 1))
            var probedDaemonPID: pid_t?
            let observed = enactor.foregroundComm { daemonPID in
                probedDaemonPID = daemonPID
                return "2.1.214"
            }
            #expect(observed == "2.1.214")
            #expect(probedDaemonPID == 42)

            enactor.errorLatched = true
            #expect(
                enactor.foregroundComm { _ in
                    Issue.record("latched panes must not probe")
                    return "zsh"
                } == nil
            )
        case .nudgeForegroundCommFailsClosed:
            let fixture = try makeFixture()

            // Non-bridged pane with no live surface: the quit-gate sampler has no
            // pid to read, so the nudge evidence must be nil (deny), never a guess.
            #expect(fixture.view.commandBridgeEnactor.sessionID == nil)
            #expect(fixture.view.documentNudgeForegroundComm() == nil)

            // Bridged pane with no recorded daemon incarnation: same deny.
            fixture.view.commandBridgeEnactor.sessionID = fixture.sessionID
            #expect(fixture.view.documentNudgeForegroundComm() == nil)
        }
    }

    enum StrayStatusEventsCase: String, CaseIterable {
        case mismatchedSessionStatusIsIgnored
        case latchedPaneIgnoresStrayAttached
    }

    @Test(arguments: StrayStatusEventsCase.allCases)
    func strayStatusEvents(_ scenario: StrayStatusEventsCase) throws {
        switch scenario {
        case .mismatchedSessionStatusIsIgnored:
            let fixture = try makeFixture()
            let enactor = fixture.view.commandBridgeEnactor
            enactor.sessionID = fixture.sessionID
            let event = try #require(
                Self.attachedStatusEvent(
                    pid: 42,
                    createdAt: 1,
                    session: "00000000-0000-4000-8000-000000000002"
                )
            )

            enactor.handleStatusEvents([event])

            #expect(enactor.respawnLedger.lastIncarnation == nil)
        case .latchedPaneIgnoresStrayAttached:
            let fixture = try makeFixture()
            let enactor = fixture.view.commandBridgeEnactor
            enactor.sessionID = fixture.sessionID
            enactor.errorLatched = true

            // A stray `attached` line must not un-latch the pane or record an
            // incarnation while the user is looking at the error state.
            enactor.handleStatusEvents([try attachedEvent(pid: 100, createdAt: 1_700_000_000, sessionID: fixture.sessionID)])

            #expect(enactor.errorLatched)
            #expect(enactor.respawnLedger.lastIncarnation == nil)
        }
    }

    enum RemoteNeverSpawnsLocalShellCase: String, CaseIterable {
        case remoteUnavailableNeverSpawnsLocalShell
        case bridgeDisabledNeverStartsLocalShell = "remoteWithBridgeDisabledNeverSpawnsLocalShell"
    }

    @Test(arguments: RemoteNeverSpawnsLocalShellCase.allCases)
    func remoteNeverSpawnsLocalShell(_ scenario: RemoteNeverSpawnsLocalShellCase) async throws {
        let bridgeEnabled = scenario == .remoteUnavailableNeverSpawnsLocalShell
        let fixture = try makeRemoteFixture(bridgeEnabled: bridgeEnabled)
        fixture.view.createSurfaceIfNeeded()
        #expect(fixture.view.surface == nil)
        #expect(fixture.view.commandBridgeErrorLatched)
        await pumpMainQueue()
        let pane = try #require(fixture.livePane)
        #expect(pane.agentExecutionState == .error)
    }
}
