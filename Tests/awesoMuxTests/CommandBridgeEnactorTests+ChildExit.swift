import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxTestSupport
import Foundation
import Observation
import Synchronization
import Testing
@testable import awesoMux

extension CommandBridgeEnactorTests {
    // MARK: - Remote-owned (`.remoteZmx`) panes

    /// The pane's exit used to sit behind libghostty's "Press any key to close
    /// the terminal." screen: setting a surface command forces
    /// `wait-after-command` on, and a remote-owned pane has no status feed to
    /// act on instead. Claiming the child-exited action is what closes that gap.
    ///
    /// The claim must be answered synchronously, but the teardown must NOT run
    /// before the action returns: `Surface.childExited` keeps using the surface
    /// afterward and supervision frees it. Asserting the pane is still alive at
    /// return is what fails if anyone re-inlines the teardown.
    enum ChildExitCase: String, CaseIterable {
        case remoteOwnedChildExitDefersSupervision
        case remoteOwnedFailureShowsOverlay = "remoteOwnedChildExitFailureLatchesOverlay"
        case remoteOwnedRepeatedChildExitEnactsOnce
        case ordinaryBridgeChildExitDefersSupervision
        case statuslessExitUsesLegacyFallback = "statuslessBridgeChildExitUsesLegacyFallback"
        case localShellChildExitIsNotClaimed
    }

    @Test(arguments: ChildExitCase.allCases)
    func childExit(_ scenario: ChildExitCase) async throws {
        switch scenario {
        case .remoteOwnedChildExitDefersSupervision:
            try await checkRemoteOwnedChildExitDefersSupervision()
        case .remoteOwnedFailureShowsOverlay:
            try await checkRemoteOwnedFailureShowsOverlay()
        case .remoteOwnedRepeatedChildExitEnactsOnce:
            try await checkRemoteOwnedRepeatedChildExitEnactsOnce()
        case .ordinaryBridgeChildExitDefersSupervision:
            try await checkOrdinaryBridgeChildExitDefersSupervision()
        case .statuslessExitUsesLegacyFallback:
            try await checkStatuslessExitUsesLegacyFallback()
        case .localShellChildExitIsNotClaimed:
            try await checkLocalShellChildExitIsNotClaimed()
        }
    }

    private func checkRemoteOwnedChildExitDefersSupervision() async throws {
        let fixture = try makeRemoteOwnedFixture()
        let enactor = fixture.view.commandBridgeEnactor
        enactor.sessionExistsProvider = { _ in
            Issue.record("a remote-owned pane must never probe the local amx daemon")
            return true
        }
        enactor.sessionID = fixture.sessionID
        stubRemoteOwnedExitStatus(0, on: enactor)

        #expect(fixture.view.handleChildExited())

        // Nothing freed yet — this is the invariant the C boundary depends on.
        #expect(enactor.sessionID == fixture.sessionID)
        #expect(fixture.livePane != nil)

        await Task.yield()

        #expect(enactor.sessionID == nil)
        #expect(!enactor.errorLatched)
        #expect(fixture.livePane == nil)
    }

    private func checkRemoteOwnedFailureShowsOverlay() async throws {
        let fixture = try makeRemoteOwnedFixture()
        let enactor = fixture.view.commandBridgeEnactor
        enactor.sessionID = fixture.sessionID
        stubRemoteOwnedExitStatus(255, on: enactor)

        #expect(fixture.view.handleChildExited())
        await Task.yield()

        #expect(enactor.errorLatched)
        let pane = try #require(fixture.livePane)
        #expect(pane.remoteReconnect == .disconnected(.init(target: try remoteOwnedTarget())))
    }

    private func checkRemoteOwnedRepeatedChildExitEnactsOnce() async throws {
        let fixture = try makeRemoteOwnedFixture()
        let enactor = fixture.view.commandBridgeEnactor
        enactor.sessionID = fixture.sessionID
        var consumed = 0
        enactor.remoteOwnedExitStatusFile = URL(fileURLWithPath: "/tmp/unused.exit")
        enactor.remoteOwnedExitStatusConsumer = { _ in
            consumed += 1
            return 0
        }

        #expect(fixture.view.handleChildExited())
        #expect(fixture.view.handleChildExited())
        await Task.yield()

        #expect(consumed == 1)
    }

    private func checkOrdinaryBridgeChildExitDefersSupervision() async throws {
        let sessionID = try #require(
            TerminalSessionID(rawValue: "99999999-9999-4999-8999-999999999999"))
        let fixture = try makeFixture(
            sessionID: sessionID,
            pane: TerminalPane(
                terminalSessionID: sessionID,
                terminalBackendMetadata: establishedMetadata,
                title: "silent bridge",
                workingDirectory: "/tmp/silent-bridge",
                executionPlan: .local
            )
        )
        let enactor = fixture.view.commandBridgeEnactor
        let channel = try #require(AmxBackend.makeStatusChannel(for: fixture.sessionID))
        defer { try? FileManager.default.removeItem(at: channel.fileURL) }

        enactor.sessionID = fixture.sessionID
        enactor.beginStatusWatch(channel: channel)
        #expect(enactor.statusWatcher?.isArmed == true)

        // No session-end was written: this is the killed/crashed attach-client
        // shape, not a direct beginExitSupervision shortcut.
        #expect(fixture.view.handleChildExited())
        #expect(enactor.sessionID == fixture.sessionID)
        #expect(!enactor.exitProbeInFlight)
        #expect(fixture.livePane != nil)

        await Task.yield()

        #expect(!enactor.errorLatched)
        #expect(enactor.respawnLedger.respawnAttempts == 1)
        #expect(fixture.livePane != nil)
    }

    private func checkStatuslessExitUsesLegacyFallback() async throws {
        let sessionID = try #require(
            TerminalSessionID(rawValue: "88888888-8888-4888-8888-888888888888"))
        let fixture = try makeFixture(
            sessionID: sessionID,
            pane: TerminalPane(
                terminalSessionID: sessionID,
                terminalBackendMetadata: establishedMetadata,
                title: "statusless bridge",
                workingDirectory: "/tmp/statusless-bridge",
                executionPlan: .local
            )
        )
        let enactor = fixture.view.commandBridgeEnactor
        var sessionExistenceProbes = 0
        enactor.sessionExistsProvider = { sessionID in
            #expect(sessionID == fixture.sessionID)
            sessionExistenceProbes += 1
            return true
        }

        enactor.sessionID = fixture.sessionID
        #expect(enactor.statusWatcher == nil)

        #expect(fixture.view.handleChildExited())
        // libghostty can deliver COMMAND_FINISHED on its queued main-actor hop
        // after the synchronous child-exited decision.
        fixture.view.commandExitCache.record(
            exitCode: 0,
            at: Date().timeIntervalSinceReferenceDate
        )
        #expect(enactor.sessionID == fixture.sessionID)
        #expect(!enactor.exitProbeInFlight)

        await Task.yield()
        await waitForLegacyProbeToSettle(enactor)

        #expect(sessionExistenceProbes == 1)
        #expect(!enactor.errorLatched)
        #expect(fixture.livePane != nil)
    }

    private func checkLocalShellChildExitIsNotClaimed() async throws {
        let sessionID = try #require(
            TerminalSessionID(rawValue: "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee"))
        let fixture = try makeFixture(
            sessionID: sessionID,
            pane: TerminalPane(
                terminalSessionID: sessionID,
                title: "local",
                workingDirectory: "/tmp",
                executionPlan: .local
            )
        )

        #expect(!fixture.view.handleChildExited())
        #expect(fixture.livePane != nil)
    }

    /// An ordinary bridge attach has the same wait-after-command hazard as a
    /// remote-owned attach when its client dies before writing session-end.

    @Test(
        "pre-attach recovery failures preserve existing-only metadata after deferred error chrome",
        arguments: [false, true]
    )
    func preAttachRecoveryFailurePreservesMetadata(channelCommandUnavailable: Bool) async throws {
        let sessionID = TerminalSessionID.generate()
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
        if channelCommandUnavailable {
            SessionRecoveryConfirmationCenter.shared.begin(
                sessionID, daemonPID: 42, createdEpoch: 100
            )
        }
        defer { SessionRecoveryConfirmationCenter.shared.cancel(sessionID) }
        var sawChannelCommand = false
        enactor.attachCommandProvider = { _, channel, _, mode in
            #expect(mode == .existingOnly)
            if channel != nil {
                sawChannelCommand = true
                if channelCommandUnavailable { return nil }
            }
            return "amx attach --existing"
        }

        let launch = enactor.prepareAttach(for: fixture.view.pane, bridgeEnabled: true)

        #expect(sawChannelCommand)
        #expect(launch == .localShell)
        #expect(enactor.errorLatched)
        await pumpMainQueue()

        #expect(fixture.livePane?.agentExecutionState == .error)
        #expect(fixture.livePane?.terminalBackendMetadata == existingOnly)
        #expect(enactor.statusWatcher == nil)
        #expect(enactor.respawnLedger.respawnAttempts == 0)
    }
}
