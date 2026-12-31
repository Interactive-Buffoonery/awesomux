import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPI
import AwesoMuxTestSupport
import Foundation
import Testing
@testable import awesoMux

@MainActor
@Suite("Bridge preflight lifecycle")
struct BridgePreflightLifecycleTests {
    @Test("disabling bridge policy invalidates a suspended preflight")
    func policyDisableInvalidatesSuspendedPreflight() async throws {
        let fixture = try makeFixture()
        fixture.view.createSurfaceIfNeeded()
        await fixture.preflight.waitForRequestCount(1)
        #expect(fixture.view.commandBridgeEnactor.sessionID == fixture.pane.terminalSessionID)
        #expect(fixture.view.commandBridgeEnactor.statusChannel != nil)

        fixture.policy.bridgeEnabled = false
        fixture.view.update(
            sessionStore: fixture.store,
            session: fixture.session,
            pane: fixture.pane,
            enabledAgentRuntimeFileDropSources: [],
            grokIconEnabled: false
        )
        await fixture.preflight.resumeRequest(0, returning: .degraded(.forwardFailed))
        await fixture.preflight.waitForCompletionCount(1)

        #expect(fixture.surfaceCommands.values.isEmpty)
        #expect(!fixture.view.commandBridgeEnactor.bridgePreflightInFlight)
        #expect(fixture.view.commandBridgeEnactor.sessionID == nil)
        #expect(fixture.view.commandBridgeEnactor.statusChannel == nil)
        #expect(fixture.view.lifecycleState.bridgePreflightTask == nil)
    }

    @Test("changing the remote target retires the old bridge generation off-window")
    func remoteTargetChangeRetiresOldGenerationOffWindow() async throws {
        let fixture = try makeFixture()
        fixture.view.createSurfaceIfNeeded()
        await fixture.preflight.waitForRequestCount(1)

        let teardown = BridgePreflightTeardownSignal()
        let registry = BridgeGenerationRegistry(
            ledger: fixture.runtime.bridgeSocketLedger,
            execChannel: { _ in Data() },
            syncExec: { _ in }
        )
        fixture.runtime.bridgeGenerationRegistry = registry
        let channel = try #require(
            BridgeChannel.mint(
                session: fixture.pane.terminalSessionID,
                previousGeneration: 0,
                localSocketPath: "/tmp/old-target.sock",
                remoteHome: "/Users/alice"
            ))
        registry.register(
            BridgeGenerationRegistry.Generation(
                controlPath: "/tmp/old-target.ctl",
                remote: try #require(RemoteTarget(user: "alice", host: "old-box")),
                channel: channel,
                shutdown: { await teardown.signal() }
            ),
            for: fixture.pane.terminalSessionID
        )

        var retargetedPane = fixture.pane
        retargetedPane.executionPlan = .ssh(
            SSHExecution(
                target: try #require(RemoteTarget(user: "alice", host: "new-box"))
            ))
        var retargetedSession = fixture.session
        retargetedSession.layout = .pane(retargetedPane)
        fixture.view.update(
            sessionStore: fixture.store,
            session: retargetedSession,
            pane: retargetedPane,
            enabledAgentRuntimeFileDropSources: [],
            grokIconEnabled: false
        )

        await teardown.wait()
        #expect(await teardown.wasSignalled)

        await fixture.preflight.resumeRequest(0, returning: .cancelled)
        await fixture.preflight.waitForCompletionCount(1)
    }

    @Test("disabling agent chrome preserves a suspended remote preflight")
    func chromeDisablePreservesSuspendedPreflight() async throws {
        let fixture = try makeFixture()
        fixture.view.createSurfaceIfNeeded()
        await fixture.preflight.waitForRequestCount(1)
        let window = hostInSettledWindow(fixture.view)
        defer { window.close() }

        fixture.policy.chromeEnabled = false
        fixture.view.update(
            sessionStore: fixture.store,
            session: fixture.session,
            pane: fixture.pane,
            enabledAgentRuntimeFileDropSources: [],
            grokIconEnabled: false
        )
        #expect(fixture.surfaceCommands.values.isEmpty)

        // Detach before completing the preflight: a nil fake surface otherwise lets layout retry.
        window.contentView = nil
        #expect(fixture.view.window == nil)
        await fixture.preflight.resumeRequest(0, returning: .degraded(.forwardFailed))
        await fixture.preflight.waitForCompletionCount(1)
        await fixture.surfaceCommands.waitForCount(1)
        await drainMainQueue(rounds: 1)

        #expect(fixture.surfaceCommands.values == ["base-\(fixture.pane.terminalSessionID.rawValue)"])
        #expect(await fixture.preflight.requestCount == 1)
    }

    @Test("repointing invalidates a suspended preflight generation")
    func repointInvalidatesSuspendedPreflightGeneration() async throws {
        let fixture = try makeFixture()
        fixture.view.createSurfaceIfNeeded()
        await fixture.preflight.waitForRequestCount(1)
        let window = hostInSettledWindow(fixture.view)
        defer { window.close() }

        var repointedPane = fixture.pane
        repointedPane.terminalSessionID = .generate()
        var repointedSession = fixture.session
        repointedSession.layout = .pane(repointedPane)
        repointedSession.activePaneID = repointedPane.id
        fixture.view.update(
            sessionStore: fixture.store,
            session: repointedSession,
            pane: repointedPane,
            enabledAgentRuntimeFileDropSources: [],
            grokIconEnabled: false
        )

        await fixture.preflight.waitForRequestCount(2)
        // Detach before completing the preflight: a nil fake surface otherwise lets layout retry.
        window.contentView = nil
        #expect(fixture.view.window == nil)
        await fixture.preflight.resumeRequest(0, returning: .degraded(.forwardFailed))
        await fixture.preflight.resumeRequest(1, returning: .degraded(.forwardFailed))
        await fixture.preflight.waitForCompletionCount(2)
        await fixture.surfaceCommands.waitForCount(1)
        await drainMainQueue(rounds: 1)

        #expect(fixture.surfaceCommands.values == ["base-\(repointedPane.terminalSessionID.rawValue)"])
        #expect(await fixture.preflight.requestCount == 2)
    }

    @Test("discarding a view invalidates its suspended preflight")
    func discardInvalidatesSuspendedPreflight() async throws {
        let fixture = try makeFixture()
        fixture.view.createSurfaceIfNeeded()
        await fixture.preflight.waitForRequestCount(1)

        fixture.runtime.discardSurface(for: fixture.pane.id)
        await fixture.preflight.resumeRequest(0, returning: .degraded(.forwardFailed))
        await fixture.preflight.waitForCompletionCount(1)
        await drainMainQueue(rounds: 1)

        #expect(fixture.runtime.cachedSurfaceView(for: fixture.pane.id) == nil)
        #expect(fixture.surfaceCommands.values.isEmpty)
    }
}
