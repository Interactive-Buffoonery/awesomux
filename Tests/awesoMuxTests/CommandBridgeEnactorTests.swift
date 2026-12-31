import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxTestSupport
import Foundation
import Observation
import Synchronization
import Testing

@testable import awesoMux

/// Full-lifecycle SEQUENCE coverage for ``CommandBridgeEnactor`` (INT-613): the
/// transitions the isolated policy atoms (`CommandBridgeExitSupervisionTests`)
/// and the view-heal suite don't assert as one continuous enactor lifetime —
/// crash-loop budget draining to the error latch, detach→reconnect spending no
/// budget, fresh-incarnation clearing transient per-pane state, and a latched
/// pane staying inert to stray status events.
///
/// Drives a real enactor through a real `GhosttySurfaceNSView` host against a
/// real `SessionStore` + `GhosttyRuntime`; `surface == nil` makes the native
/// dispose/remount calls inert, exactly as the existing view suite relies on.
@MainActor
@Suite("Command bridge enactor lifecycle")
struct CommandBridgeEnactorTests {
    enum Announcement: Equatable {
        case freshRespawn
        case errorEntered
        /// Claims the session is back. Only an `attached` status event earns it.
        case remoteReconnected(host: String?)
        /// Claims only that a reconnect was dialed.
        case remoteReconnectStarted(host: String?)
    }

    let establishedMetadata = TerminalBackendMetadata(rawValue: "amx:v1:established")

    @Test(arguments: [false, true], [false, true])
    func freshIncarnationClearsTransientState(established: Bool, created: Bool) async throws {
        let pane = TerminalPane(
            terminalBackendMetadata: established ? establishedMetadata : .empty,
            title: "restart notice",
            workingDirectory: "/tmp", executionPlan: .local
        )
        let candidate = try makeFixture(sessionID: pane.terminalSessionID, pane: pane)
        let bridge = candidate.view.commandBridgeEnactor
        bridge.attachCommandProvider = { _, _, _, _ in "amx attach" }
        var notices = 0
        bridge.announceSessionRespawnedFresh = { _, _ in notices += 1 }
        let launch = bridge.prepareAttach(for: pane, bridgeEnabled: true)
        candidate.view.applyPostSpawnPaneState(for: launch)
        // A failed first attach may prepare again after the spawn stamp.
        // It must keep the original saved-pane classification.
        _ = bridge.prepareAttach(for: try #require(candidate.livePane), bridgeEnabled: true)
        let event = try attachedEvent(
            pid: 300, createdAt: 1_700_000_200,
            sessionID: pane.terminalSessionID, created: created
        )
        bridge.handleStatusEvents([event, event])
        #expect(notices == (established && created ? 1 : 0))
        #expect((candidate.runtime.restartedSessionNotices[pane.id] != nil) == (established && created))
        candidate.runtime.discardSurface(for: pane.id, preservingRestartNotice: true)
        #expect((candidate.runtime.restartedSessionNotices[pane.id] != nil) == (established && created))
        candidate.runtime.discardSurface(for: pane.id)
        await awaitSignal { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(!(candidate.runtime.restartedSessionNotices[pane.id] != nil))
        candidate.runtime.restartedSessionNotices[pane.id] = .init(kind: .freshShell)
        bridge.markError()
        #expect(!(candidate.runtime.restartedSessionNotices[pane.id] != nil))
    }

    @Test(arguments: [false, true])
    func terminalInputAcknowledgesRestartNotice(newRestartBeforeLayout: Bool) async throws {
        let fixture = try makeFixture()
        let enactor = fixture.view.commandBridgeEnactor
        enactor.announceSessionRespawnedFresh = { _, _ in }
        enactor.onFreshDaemonIncarnation()
        let noticeID = try #require(fixture.runtime.restartedSessionNotices[fixture.paneID])
        let siblingID = UUID()
        let siblingNoticeID = GhosttyRuntime.SessionRestartNotice(kind: .freshShell)
        fixture.runtime.restartedSessionNotices[siblingID] = siblingNoticeID

        fixture.view.observeBindingAction("paste_from_clipboard", accepted: false, hasContent: true)
        fixture.view.observeBindingAction("paste_from_clipboard", accepted: true, hasContent: false)
        fixture.view.observeBindingAction("copy_to_clipboard", accepted: true, hasContent: true)
        await awaitSignal { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(fixture.runtime.restartedSessionNotices[fixture.paneID] == noticeID)

        fixture.view.observeBindingAction("paste_from_clipboard", accepted: true, hasContent: true)
        // Keep pane geometry stable until the input handler has returned.
        #expect(fixture.runtime.restartedSessionNotices[fixture.paneID] == noticeID)
        if newRestartBeforeLayout {
            enactor.onFreshDaemonIncarnation()
        }
        let latestNoticeID = fixture.runtime.restartedSessionNotices[fixture.paneID]
        await awaitSignal { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(fixture.runtime.restartedSessionNotices[fixture.paneID] == (newRestartBeforeLayout ? latestNoticeID : nil))
        #expect(fixture.runtime.restartedSessionNotices[siblingID] == siblingNoticeID)
    }

    enum ExitOutcomesCase: String, CaseIterable {
        case cleanExitClearsStateAndCloses
        case remoteCleanShellExitClosesPane
        case remoteShellErrorKeepsPane = "remoteAbnormalShellExitLatchesErrorWithoutClosing"
        case remoteOwnedCleanExitClosesPane
        case remoteOwnedErrorDisconnects = "remoteOwnedAbnormalExitLatchesDisconnected"
        case remoteOwnedExitIgnoresStaleCache = "remoteOwnedExitIgnoresStaleCommandExitCache"
        case remoteOwnedExitWithoutBridge = "remoteOwnedExitWithBridgeDisabledDoesNotLoop"
        case reconnectSpendsNoBudgetAndKeepsChrome
    }

    @Test(arguments: ExitOutcomesCase.allCases)
    func exitOutcomes(_ scenario: ExitOutcomesCase) async throws {
        switch scenario {
        case .cleanExitClearsStateAndCloses:
            try await checkCleanExitClearsStateAndCloses()
        case .remoteCleanShellExitClosesPane:
            try await checkRemoteCleanShellExitClosesPane()
        case .remoteShellErrorKeepsPane:
            try await checkRemoteShellErrorKeepsPane()
        case .remoteOwnedCleanExitClosesPane:
            try await checkRemoteOwnedCleanExitClosesPane()
        case .remoteOwnedErrorDisconnects:
            try await checkRemoteOwnedErrorDisconnects()
        case .remoteOwnedExitIgnoresStaleCache:
            try await checkRemoteOwnedExitIgnoresStaleCache()
        case .remoteOwnedExitWithoutBridge:
            try await checkRemoteOwnedExitWithoutBridge()
        case .reconnectSpendsNoBudgetAndKeepsChrome:
            try await checkReconnectSpendsNoBudgetAndKeepsChrome()
        }
    }

    private func checkCleanExitClearsStateAndCloses() async throws {
        let fixture = try makeFixture()
        let enactor = fixture.view.commandBridgeEnactor

        // `.shellExit` maps to `.markExited`, whose arm clears bridge state
        // (nilling `sessionID`) BEFORE re-entering `closeAfterProcessExit`. The
        // re-entry hits the `sessionID != nil` recursion floor and falls through
        // to the normal close instead of looping back into supervision. This
        // asserts the floor holds: the drive returns (no unbounded recursion),
        // the bridge state is cleared, and the pane is gone from the store.
        try driveSessionEnd(fixture: fixture, reason: .shellExit)

        #expect(enactor.sessionID == nil)
        #expect(!enactor.errorLatched)
        #expect(!enactor.exitProbeInFlight)
        #expect(fixture.livePane == nil)
    }

    private func checkRemoteCleanShellExitClosesPane() async throws {
        let fixture = try makeRemoteFixture()
        let enactor = fixture.view.commandBridgeEnactor

        // ssh returns 0 when the user (or remote shell) exits cleanly. That should
        // close the pane like a local shell, not leave a corpse in an error state.
        try driveSessionEnd(fixture: fixture, reason: .shellExit, code: 0)

        #expect(enactor.sessionID == nil)
        #expect(!enactor.errorLatched)
        #expect(!enactor.exitProbeInFlight)
        #expect(fixture.livePane == nil)
    }

    private func checkRemoteShellErrorKeepsPane() async throws {
        let fixture = try makeRemoteFixture()
        let enactor = fixture.view.commandBridgeEnactor

        // ssh returns 255 on a dropped connection: keep the persistent workgroup
        // and surface an error to recover from, never silently close.
        try driveSessionEnd(fixture: fixture, reason: .shellExit, code: 255)

        #expect(enactor.sessionID == fixture.sessionID)
        #expect(enactor.errorLatched)
        #expect(!enactor.exitProbeInFlight)
        let pane = try #require(fixture.livePane)
        #expect(pane.agentExecutionState == .error)
    }

    private func checkRemoteOwnedCleanExitClosesPane() async throws {
        let fixture = try makeRemoteOwnedFixture()
        let enactor = fixture.view.commandBridgeEnactor
        enactor.sessionExistsProvider = { _ in
            Issue.record("a remote-owned pane must never probe the local amx daemon")
            return true
        }
        enactor.sessionID = fixture.sessionID
        // ssh forwards the remote shell's own status, so 0 is a deliberate
        // `exit` on the far side — INT-769 parity with a local shell.
        stubRemoteOwnedExitStatus(0, on: enactor)

        enactor.beginExitSupervision(exitCode: nil)

        #expect(enactor.sessionID == nil)
        #expect(!enactor.errorLatched)
        #expect(!enactor.exitProbeInFlight)
        #expect(fixture.livePane == nil)
    }

    private func checkRemoteOwnedErrorDisconnects() async throws {
        for status in [Int16(255), Int16(127), nil] {
            let fixture = try makeRemoteOwnedFixture()
            // Failures: read-after-dispose, oversized/control text, nil recapture
            // erasing diagnostics, duplicate exits wedging retry, and persistence.
            let host = TestHost(fixture: fixture)
            host.hasNativeSurface = true
            host.terminalText = String(repeating: "α", count: 5000) + "\rError marker Ｆ\u{202E}\u{001B}\n\n"
            let enactor = CommandBridgeEnactor(host: host)
            enactor.sessionExistsProvider = { _ in
                Issue.record("a remote-owned pane must never probe the local amx daemon")
                return true
            }
            enactor.sessionID = fixture.sessionID
            stubRemoteOwnedExitStatus(status, on: enactor)

            enactor.beginExitSupervision(exitCode: nil)

            #expect(enactor.errorLatched)
            #expect(!enactor.exitProbeInFlight)
            let pane = try #require(fixture.livePane)
            #expect(pane.agentExecutionState == .error)
            let diagnostic = try #require(pane.remoteReconnect?.context.diagnosticText)
            #expect(diagnostic.utf8.count <= 4096)
            #expect(diagnostic.contains("Error marker Ｆ"))
            #expect(!diagnostic.contains("\r") && !diagnostic.contains("\u{202E}") && !diagnostic.contains("\u{001B}"))
            #expect(host.exitEvents == ["read", "dispose"])
            #expect(!host.hasNativeSurface)
            let encodedText = try #require(String(data: JSONEncoder().encode(pane), encoding: .utf8))
            #expect(!encodedText.contains("Error marker"))
            #expect(enactor.handleChildExited())
            await Task.yield()
            #expect(!enactor.exitResolutionPending)
            #expect(fixture.livePane?.remoteReconnect?.context.diagnosticText == diagnostic)
            #expect(fixture.livePane?.remoteReconnect?.context.displacedNonErrorState == true)
            enactor.beginManualReconnect()
            #expect(!enactor.errorLatched)
            enactor.markError()
            #expect(fixture.livePane?.remoteReconnect?.context.displacedNonErrorState == true)
            #expect(fixture.livePane?.remoteReconnect?.context.diagnosticText == nil)
            enactor.beginManualReconnect()
            #expect(!enactor.errorLatched)
            #expect(fixture.store.confirmPaneRemoteReconnected(sessionID: fixture.hostSessionID, paneID: fixture.paneID))
            #expect(fixture.livePane?.agentExecutionState == .idle)
            #expect(fixture.livePane?.remoteReconnect == nil)
            host.hasNativeSurface = true
            enactor.beginExitSupervision(exitCode: nil)
            #expect(enactor.errorLatched)
            #expect(fixture.livePane?.remoteReconnect?.context.diagnosticText == nil)
        }
    }

    private func checkRemoteOwnedExitIgnoresStaleCache() async throws {
        let fixture = try makeRemoteOwnedFixture()
        let enactor = fixture.view.commandBridgeEnactor
        enactor.sessionID = fixture.sessionID
        // What a remote `grep` with no match leaves behind.
        fixture.view.handleCommandFinished(exitCode: 1)
        stubRemoteOwnedExitStatus(0, on: enactor)

        enactor.beginExitSupervision(exitCode: 1)

        #expect(!enactor.errorLatched)
        #expect(fixture.livePane == nil)
    }

    private func checkRemoteOwnedExitWithoutBridge() async throws {
        // The legacy exit path answers a bridge-disabled clean exit by clearing
        // state and re-driving surface creation — for a remote-owned pane the
        // policy would answer that with another remote-owned attach, forever.
        let fixture = try makeRemoteOwnedFixture(bridgeEnabled: false)
        let host = TestHost(fixture: fixture)
        let enactor = CommandBridgeEnactor(host: host)
        enactor.sessionExistsProvider = { _ in
            Issue.record("a remote-owned pane must never probe the local amx daemon")
            return true
        }
        enactor.sessionID = fixture.sessionID
        stubRemoteOwnedExitStatus(0, on: enactor)

        enactor.beginExitSupervision(exitCode: nil)

        #expect(host.closeAfterProcessExitCount == 1)
        #expect(host.scheduleSurfaceCreationCount == 0)
        #expect(enactor.sessionID == nil)
        #expect(!enactor.errorLatched)
    }

    private func checkReconnectSpendsNoBudgetAndKeepsChrome() async throws {
        let fixture = try makeAgentFixture()
        let enactor = fixture.view.commandBridgeEnactor
        var announcements: [Announcement] = []
        enactor.announceSessionRespawnedFresh = { _, _ in announcements.append(.freshRespawn) }
        enactor.announceErrorEntered = { announcements.append(.errorEntered) }

        // Live-daemon reconnect: `.detached` maps to `.reconnect`, which
        // re-attaches without metering the crash budget. A detach-happy user
        // repeats this many times; the budget must stay pinned at zero across
        // every hop, not just the first.
        for _ in 1...3 {
            try driveSessionEnd(fixture: fixture, reason: .detached)
            #expect(enactor.respawnLedger.respawnAttempts == 0)
            #expect(!enactor.errorLatched)
            // Chrome is only reset on a fresh incarnation, not on a reconnect.
            let pane = try #require(fixture.livePane)
            #expect(pane.agentKind == AgentKind.codex)
        }
        #expect(announcements.isEmpty)
    }

}
