import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Foundation
import Testing
@testable import awesoMux

@MainActor
@Suite("Command bridge runtime-death view heal")
struct CommandBridgeRuntimeDeathHealViewTests {
    let establishedMetadata = TerminalBackendMetadata(rawValue: "amx:v1:established")

    @Test("late process-exit callback on evicted healed view does not collapse split")
    func lateProcessExitAfterHealDoesNotClosePane() throws {
        let fixture = try makeSplitFixture()
        let runtime = GhosttyRuntime(initialCommandBridgeEnabled: true)
        let staleView = runtime.surfaceView(
            sessionStore: fixture.store,
            session: fixture.session,
            pane: fixture.deadPane,
            enabledAgentRuntimeFileDropSources: [], grokIconEnabled: false
        )

        try driveDaemonDeathHeal(on: staleView, terminalSessionID: fixture.deadSessionID)

        staleView.commandBridgeSessionID = nil
        staleView.commandExitCache.record(
            exitCode: 0,
            at: Date().timeIntervalSinceReferenceDate
        )
        staleView.closeAfterProcessExit(processAlive: false)

        let healedSession = try #require(fixture.store.session(id: fixture.session.id))
        #expect(healedSession.layout == fixture.layout)
        #expect(healedSession.layout.pane(id: fixture.deadPane.id) == fixture.deadPane)
        #expect(healedSession.layout.pane(id: fixture.siblingPane.id) == fixture.siblingPane)
        #expect(healedSession.activePaneID == fixture.deadPane.id)
    }

    @Test("cached attach-client exit code does not bypass established bridge heal")
    func cachedExitCodeDoesNotCloseEstablishedBridgePane() throws {
        let fixture = try makeSplitFixture()
        let runtime = GhosttyRuntime(initialCommandBridgeEnabled: true)
        let staleView = runtime.surfaceView(
            sessionStore: fixture.store,
            session: fixture.session,
            pane: fixture.deadPane,
            enabledAgentRuntimeFileDropSources: [], grokIconEnabled: false
        )

        staleView.commandBridgeSessionID = nil
        staleView.commandExitCache.record(
            exitCode: 0,
            at: Date().timeIntervalSinceReferenceDate
        )
        staleView.closeAfterProcessExit(processAlive: false)

        let healedSession = try #require(fixture.store.session(id: fixture.session.id))
        let freshView = runtime.surfaceView(
            sessionStore: fixture.store,
            session: healedSession,
            pane: fixture.deadPane,
            enabledAgentRuntimeFileDropSources: [], grokIconEnabled: false
        )

        #expect(freshView !== staleView)
        #expect(staleView.ignoresProcessExitAfterCommandBridgeHeal)
        #expect(healedSession.layout == fixture.layout)
        #expect(healedSession.activePaneID == fixture.deadPane.id)
    }

    @Test("crash-loop cap survives healed surface recreation")
    func crashLoopCapSurvivesHealedSurfaceRecreation() throws {
        let fixture = try makeSplitFixture()
        let runtime = GhosttyRuntime(initialCommandBridgeEnabled: true)
        var activeView = runtime.surfaceView(
            sessionStore: fixture.store,
            session: fixture.session,
            pane: fixture.deadPane,
            enabledAgentRuntimeFileDropSources: [], grokIconEnabled: false
        )

        for _ in 0..<CommandBridgeEnactor.maxRespawnAttempts {
            let healed = try driveSessionEnd(
                on: activeView,
                terminalSessionID: fixture.deadSessionID,
                reason: .daemonDied
            )
            #expect(healed)
            #expect(activeView.ignoresProcessExitAfterCommandBridgeHeal)

            let healedSession = try #require(fixture.store.session(id: fixture.session.id))
            let nextView = runtime.surfaceView(
                sessionStore: fixture.store,
                session: healedSession,
                pane: fixture.deadPane,
                enabledAgentRuntimeFileDropSources: [], grokIconEnabled: false
            )
            #expect(nextView !== activeView)
            activeView = nextView
        }

        let healed = try driveSessionEnd(
            on: activeView,
            terminalSessionID: fixture.deadSessionID,
            reason: .daemonDied
        )
        #expect(!healed)
        #expect(activeView.commandBridgeErrorLatched)
        #expect(!activeView.ignoresProcessExitAfterCommandBridgeHeal)
    }

    @Test("first attach restores chrome only for the surviving daemon", arguments: [false, true])
    func firstAttachChrome(created: Bool) throws {
        let fixture = try makeAgentFixture()
        let runtime = GhosttyRuntime(initialCommandBridgeEnabled: true)
        let view = runtime.surfaceView(
            sessionStore: fixture.store, session: fixture.session, pane: fixture.agentPane,
            enabledAgentRuntimeFileDropSources: [], grokIconEnabled: false)
        view.commandBridgeSessionID = fixture.agentSessionID
        view.handleCommandBridgeStatusEvents([
            try #require(
                Self.attachedEvent(
                    token: "tok", terminalSessionID: fixture.agentSessionID, created: created, daemonPid: 100,
                    daemonCreatedAt: 1_700_000_000
                ))
        ])
        let pane = try #require(fixture.store.session(id: fixture.session.id)?.layout.pane(id: fixture.agentPane.id))
        #expect(pane.agentKind == (created ? .shell : .codex))
        #expect(pane.agentExecutionState == (created ? (AgentKind.shell.initialSessionState.executionState ?? .idle) : .thinking))
        #expect(pane.attentionReason == (created ? nil : .permissionPrompt))
    }

    @Test("ordinary command completion keeps the bridge surface mounted", arguments: [Int16(0), -1])
    func ordinaryCommandCompletionKeepsBridgeSurfaceMounted(exitCode: Int16) throws {
        let fixture = try makeSplitFixture()
        let runtime = GhosttyRuntime(initialCommandBridgeEnabled: true)
        let view = runtime.surfaceView(
            sessionStore: fixture.store,
            session: fixture.session,
            pane: fixture.deadPane,
            enabledAgentRuntimeFileDropSources: [], grokIconEnabled: false
        )
        let channel = try #require(AmxBackend.makeStatusChannel(for: fixture.deadSessionID))
        defer { try? FileManager.default.removeItem(at: channel.fileURL) }

        view.commandBridgeSessionID = fixture.deadSessionID
        view.beginCommandBridgeStatusWatch(channel: channel)
        #expect(view.commandBridgeStatusWatcher?.isArmed == true)

        let now = Date().timeIntervalSinceReferenceDate
        view.commandExitCache.record(exitCode: 7, at: now)
        #expect(view.commandExitCache.hasFreshNonZeroExitCode(now: now))
        view.handleCommandFinished(exitCode: exitCode)

        #expect(view.commandExitCache.exitCode == (exitCode >= 0 ? exitCode : nil))
        #expect(!view.commandExitCache.hasFreshNonZeroExitCode(now: Date().timeIntervalSinceReferenceDate))
        #expect(!view.commandExitCache.shouldSignalSiblingPaneExit(now: Date().timeIntervalSinceReferenceDate, paneCount: 2))
        #expect(!CommandExitCache(exitCode: -1, recordedAt: now).hasFreshNonZeroExitCode(now: now))

        #expect(runtime.cachedSurfaceView(for: fixture.deadPane.id) === view)
        #expect(!view.ignoresProcessExitAfterCommandBridgeHeal)
        #expect(fixture.store.session(id: fixture.session.id)?.layout == fixture.layout)
    }

    @Test("process exit after session-end drain closes instead of respawning")
    func processExitAfterSessionEndDrainClosesInsteadOfRespawning() throws {
        let fixture = try makeSplitFixture()
        let runtime = GhosttyRuntime(initialCommandBridgeEnabled: true)
        let view = runtime.surfaceView(
            sessionStore: fixture.store,
            session: fixture.session,
            pane: fixture.deadPane,
            enabledAgentRuntimeFileDropSources: [], grokIconEnabled: false
        )
        let channel = try #require(AmxBackend.makeStatusChannel(for: fixture.deadSessionID))
        defer { try? FileManager.default.removeItem(at: channel.fileURL) }

        view.commandBridgeSessionID = fixture.deadSessionID
        view.beginCommandBridgeStatusWatch(channel: channel)
        #expect(view.commandBridgeStatusWatcher?.isArmed == true)
        try writeSessionEndLine(
            to: channel,
            terminalSessionID: fixture.deadSessionID,
            reason: .shellExit
        )

        view.handleCommandFinished(exitCode: 0)

        #expect(runtime.cachedSurfaceView(for: fixture.deadPane.id) === view)
        #expect(fixture.store.session(id: fixture.session.id)?.layout == fixture.layout)

        view.closeAfterProcessExit(processAlive: false)

        let healedSession = try #require(fixture.store.session(id: fixture.session.id))
        #expect(healedSession.layout.pane(id: fixture.deadPane.id) == nil)
        #expect(healedSession.layout.pane(id: fixture.siblingPane.id) == fixture.siblingPane)
        #expect(healedSession.layout.paneCount == 1)
        #expect(!view.ignoresProcessExitAfterCommandBridgeHeal)
    }

    @Test(
        "closing healed sessions and pre-attach views frees recovery records",
        arguments: ["sessionTeardownFreesPreservedRecoveryRecord", "closeBeforeReattachFreesPreservedRecoveryRecord"])
    func closeFreesRecoveryRecord(scenario: String) async throws {
        switch scenario {
        case "sessionTeardownFreesPreservedRecoveryRecord":
            let fixture = try makeSplitFixture()
            let runtime = GhosttyRuntime(initialCommandBridgeEnabled: true)
            let staleView = runtime.surfaceView(
                sessionStore: fixture.store,
                session: fixture.session,
                pane: fixture.deadPane,
                enabledAgentRuntimeFileDropSources: [], grokIconEnabled: false
            )

            // A daemon-death heal on an unmounted view (nil scrollContainer) bails after
            // `discardSurface` has already preserved the recovery record, so the record
            // outlives the evicted surface — exactly the orphan a later true close must
            // free rather than leak for the app's lifetime.
            try driveDaemonDeathHeal(on: staleView, terminalSessionID: fixture.deadSessionID)
            #expect(runtime.commandBridgeRecoveryRecords[fixture.deadSessionID] != nil)

            let healedSession = try #require(fixture.store.session(id: fixture.session.id))
            runtime.discardSurfaces(for: healedSession)

            #expect(runtime.commandBridgeRecoveryRecords[fixture.deadSessionID] == nil)
            #expect(runtime.commandBridgeRecoveryRecords.isEmpty)
        case "closeBeforeReattachFreesPreservedRecoveryRecord":
            let fixture = try makeSplitFixture()
            let runtime = GhosttyRuntime(initialCommandBridgeEnabled: true)
            let staleView = runtime.surfaceView(
                sessionStore: fixture.store,
                session: fixture.session,
                pane: fixture.deadPane,
                enabledAgentRuntimeFileDropSources: [], grokIconEnabled: false
            )

            // Heal preserves the record and evicts the stale surface.
            try driveDaemonDeathHeal(on: staleView, terminalSessionID: fixture.deadSessionID)

            // Re-foreground builds a fresh view. Until it mounts and the `.bridgeAttach`
            // path runs, `commandBridgeSessionID` is still nil, so the record resolves
            // only via the pane's terminalSessionID — the case the discard fallback
            // covers. The record is still preserved from the heal.
            let healedSession = try #require(fixture.store.session(id: fixture.session.id))
            let freshView = runtime.surfaceView(
                sessionStore: fixture.store,
                session: healedSession,
                pane: fixture.deadPane,
                enabledAgentRuntimeFileDropSources: [], grokIconEnabled: false
            )
            #expect(freshView.commandBridgeSessionID == nil)
            #expect(!freshView.ignoresProcessExitAfterCommandBridgeHeal)
            #expect(runtime.commandBridgeRecoveryRecords[fixture.deadSessionID] != nil)

            // A genuine single-pane close in that pre-attach window must still free it.
            runtime.discardSurface(for: fixture.deadPane.id)
            #expect(runtime.commandBridgeRecoveryRecords[fixture.deadSessionID] == nil)
        default: Issue.record("Unknown scenario: \(scenario)")
        }
    }
}
