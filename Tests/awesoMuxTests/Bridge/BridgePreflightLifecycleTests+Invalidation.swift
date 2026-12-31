import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPI
import AwesoMuxTestSupport
import Foundation
import Testing
@testable import awesoMux

extension BridgePreflightLifecycleTests {
    @Test("preflight outcomes spawn their command once", arguments: ["ready", "degraded", "home-failed", "incompatible"])
    func preflightSpawnsOnce(outcome: String) async throws {
        let fixture = try makeFixture()
        if outcome == "home-failed" || outcome == "incompatible" {
            fixture.view.lifecycleState.bridgePreflightDependencies = BridgePreflightDependencies(
                resolveRemoteHome: { _, _ in outcome == "home-failed" ? nil : "/Users/alice" },
                helperSupportsBridge: { _, _, _ in
                    #expect(outcome != "home-failed")
                    return false
                },
                attach: { _, _ in
                    Issue.record("attach must not run without a compatible helper")
                    return .cancelled
                }
            )
        }
        fixture.view.createSurfaceIfNeeded()
        if outcome == "ready" || outcome == "degraded" {
            await fixture.preflight.waitForRequestCount(1)
            let channel = BridgeChannel(
                token: "ready-token", gen: 1, localSocketPath: "/tmp/ready-local.sock",
                remoteSocketPath: "/tmp/ready-remote.sock", stateFilePath: "/Users/alice/.awesomux/bridge/ready.json",
                session: fixture.pane.terminalSessionID
            )
            await fixture.preflight.resumeRequest(
                0,
                returning: outcome == "ready"
                    ? .ready(channel: channel, command: "ready-command") : .degraded(.admissionRejected))
        }
        await fixture.surfaceCommands.waitForCount(1)
        await drainMainQueue(rounds: 1)
        #expect(
            fixture.surfaceCommands.values == [outcome == "ready" ? "ready-command" : "base-\(fixture.pane.terminalSessionID.rawValue)"])
    }

    @Test("a failed surface creation discards the committed staged generation")
    func failedSurfaceCreationDiscardsCommittedStagedGeneration() async throws {
        let fixture = try makeFixture()
        let token = "surface-create-failure-token"
        let staged = try fixture.runtime.buildStagedBridgeTrio(
            token: token,
            session: fixture.pane.terminalSessionID,
            paneID: fixture.pane.id,
            workspaceSessionID: fixture.session.id,
            sessionStore: fixture.store
        )
        let stagedRuntime = try #require(
            fixture.runtime.bridgeCoordinatorStore.takeStaged(token: token)
        )
        let teardown = BridgePreflightTeardownSignal()
        fixture.runtime.bridgeCoordinatorStore.stage(
            token: token,
            BridgeCoordinatorStore.StagedBridgeRuntime(
                coordinator: stagedRuntime.coordinator,
                teardown: {
                    await stagedRuntime.teardown()
                    await teardown.signal()
                }
            )
        )
        let channel = failedSurfaceChannel(fixture, token: token, socketPath: staged.socketPath)
        #expect(FileManager.default.fileExists(atPath: staged.socketPath))

        fixture.view.createSurfaceIfNeeded()
        await fixture.preflight.waitForRequestCount(1)
        await fixture.preflight.resumeRequest(
            0,
            returning: .ready(channel: channel, command: "ready-command")
        )
        await fixture.surfaceCommands.waitForCount(1)
        await teardown.wait()

        #expect(fixture.view.surface == nil)
        #expect(
            fixture.runtime.bridgeGenerationRegistry?.currentToken(
                for: fixture.pane.terminalSessionID
            ) == nil
        )
        #expect(!FileManager.default.fileExists(atPath: staged.socketPath))
        #expect(
            fixture.runtime.bridgeCoordinatorStore.coordinator(
                for: fixture.pane.terminalSessionID
            ) == nil
        )
    }

    private func failedSurfaceChannel(_ fixture: Fixture, token: String, socketPath: String) -> BridgeChannel {
        BridgeChannel(
            token: token,
            gen: 1,
            localSocketPath: socketPath,
            remoteSocketPath: "/tmp/failed-create-remote.sock",
            stateFilePath: "/Users/alice/.awesomux/bridge/failed-create.json",
            session: fixture.pane.terminalSessionID
        )
    }

    @Test("promoting a replacement generation clears prior remote liveness")
    func replacementGenerationClearsPriorRemoteLiveness() throws {
        let fixture = try makeFixture()
        let oldSnapshot = RemoteForegroundLivenessSnapshot(
            workspaceID: fixture.session.id,
            paneID: fixture.pane.id,
            terminalSessionID: fixture.pane.terminalSessionID,
            connectionGeneration: "generation-1",
            liveness: .busyShell,
            sampledAt: Date()
        )
        #expect(
            fixture.store.setRemoteForegroundLivenessSnapshot(
                oldSnapshot,
                sessionID: fixture.session.id,
                paneID: fixture.pane.id
            )
        )

        let channel = replacementChannel(fixture)
        fixture.runtime.bridgeCoordinatorStore.stage(
            token: channel.token,
            BridgeCoordinatorStore.StagedBridgeRuntime(
                coordinator: BridgePermissionCoordinator(
                    expectedToken: channel.token,
                    expectedSession: fixture.pane.terminalSessionID.rawValue,
                    paneTitle: { "bridge" },
                    sendDecision: { _, _ in },
                    announce: { _, _ in }
                ),
                teardown: {}
            )
        )

        fixture.runtime.promoteBridgeGeneration(
            session: fixture.pane.terminalSessionID,
            channel: channel,
            controlPath: "/tmp/control",
            remote: try #require(fixture.pane.executionPlan.remoteTarget),
            helperPath: "/Users/alice/.awesomux/bin/awesomux-bridge-helper"
        )

        #expect(
            fixture.store.session(id: fixture.session.id)?
                .layout.pane(id: fixture.pane.id)?
                .remoteForegroundLivenessSnapshot == nil
        )
        #expect(
            fixture.store.session(id: fixture.session.id)?
                .layout.pane(id: fixture.pane.id)?
                .remoteConnectionGeneration == "generation-2"
        )
    }

    private func replacementChannel(_ fixture: Fixture) -> BridgeChannel {
        BridgeChannel(
            token: "generation-2",
            gen: 2,
            localSocketPath: "/tmp/replacement-local.sock",
            remoteSocketPath: "/tmp/replacement-remote.sock",
            stateFilePath: "/Users/alice/.awesomux/bridge/replacement.json",
            session: fixture.pane.terminalSessionID
        )
    }

    @Test("ready acknowledgment cannot replay an old command after repoint")
    func readyAcknowledgmentCannotReplayOldCommandAfterRepoint() async throws {
        let fixture = try makeFixture()
        let acknowledgment = SuspendedStage<Void>(fallback: ())
        fixture.view.lifecycleState.bridgePreflightDependencies = BridgePreflightDependencies(
            resolveRemoteHome: { _, _ in "/Users/alice" },
            helperSupportsBridge: { _, _, _ in true },
            attach: { _, request in await fixture.preflight.attach(request) },
            acknowledgeReady: { _, _ in await acknowledgment.wait() }
        )
        let channel = BridgeChannel(
            token: "acknowledgment-token",
            gen: 1,
            localSocketPath: "/tmp/acknowledgment-local.sock",
            remoteSocketPath: "/tmp/acknowledgment-remote.sock",
            stateFilePath: "/Users/alice/.awesomux/bridge/acknowledgment.json",
            session: fixture.pane.terminalSessionID
        )

        fixture.view.createSurfaceIfNeeded()
        await fixture.preflight.waitForRequestCount(1)
        await fixture.preflight.resumeRequest(
            0,
            returning: .ready(channel: channel, command: "old-target-command")
        )
        await acknowledgment.waitUntilSuspended()
        #expect(fixture.surfaceCommands.values == ["old-target-command"])

        var repointedPane = fixture.pane
        repointedPane.terminalSessionID = .generate()
        repointedPane.executionPlan = .ssh(
            SSHExecution(
                target: try #require(RemoteTarget(user: "alice", host: "new-box"))
            ))
        var repointedSession = fixture.session
        repointedSession.layout = .pane(repointedPane)
        fixture.view.update(
            sessionStore: fixture.store,
            session: repointedSession,
            pane: repointedPane,
            enabledAgentRuntimeFileDropSources: [],
            grokIconEnabled: false
        )

        await acknowledgment.resume(returning: ())
        await acknowledgment.waitUntilCompleted()
        await drainMainQueue(rounds: 1)
        #expect(fixture.surfaceCommands.values == ["old-target-command"])
    }
}

extension BridgePreflightLifecycleTests {
    @Test(
        "invalidation stops before the next preflight stage",
        arguments: ["invalidationDuringHomeResolutionStopsBeforeHelper", "invalidationDuringHelperProbeStopsBeforeAttach"])
    func invalidationStopsBeforeNextStage(scenario: String) async throws {
        switch scenario {
        case "invalidationDuringHomeResolutionStopsBeforeHelper":
            try await checkInvalidationDuringHomeResolutionStopsBeforeHelper()
        case "invalidationDuringHelperProbeStopsBeforeAttach":
            try await checkInvalidationDuringHelperProbeStopsBeforeAttach()
        default: Issue.record("Unknown scenario: \(scenario)")
        }
    }

    private func checkInvalidationDuringHomeResolutionStopsBeforeHelper() async throws {
        let fixture = try makeFixture()
        let home = SuspendedStage<String?>(fallback: nil)
        fixture.view.lifecycleState.bridgePreflightDependencies = BridgePreflightDependencies(
            resolveRemoteHome: { _, _ in await home.wait() },
            helperSupportsBridge: { _, _, _ in
                Issue.record("helper probe must not run after home-stage invalidation")
                return true
            },
            attach: { _, _ in
                Issue.record("attach must not run after home-stage invalidation")
                return .cancelled
            }
        )

        fixture.view.createSurfaceIfNeeded()
        await home.waitUntilSuspended()
        fixture.policy.bridgeEnabled = false
        fixture.view.update(
            sessionStore: fixture.store,
            session: fixture.session,
            pane: fixture.pane,
            enabledAgentRuntimeFileDropSources: [],
            grokIconEnabled: false
        )
        await home.resume(returning: "/Users/alice")
        await home.waitUntilCompleted()
        await drainMainQueue(rounds: 1)

        #expect(fixture.surfaceCommands.values.isEmpty)
        #expect(fixture.view.lifecycleState.bridgePreflightTask == nil)
    }

    private func checkInvalidationDuringHelperProbeStopsBeforeAttach() async throws {
        let fixture = try makeFixture()
        let helper = SuspendedStage<Bool>(fallback: false)
        fixture.view.lifecycleState.bridgePreflightDependencies = BridgePreflightDependencies(
            resolveRemoteHome: { _, _ in "/Users/alice" },
            helperSupportsBridge: { _, _, _ in await helper.wait() },
            attach: { _, _ in
                Issue.record("attach must not run after helper-stage invalidation")
                return .cancelled
            }
        )

        fixture.view.createSurfaceIfNeeded()
        await helper.waitUntilSuspended()
        fixture.policy.bridgeEnabled = false
        fixture.view.update(
            sessionStore: fixture.store,
            session: fixture.session,
            pane: fixture.pane,
            enabledAgentRuntimeFileDropSources: [],
            grokIconEnabled: false
        )
        await helper.resume(returning: true)
        await helper.waitUntilCompleted()
        await drainMainQueue(rounds: 1)

        #expect(fixture.surfaceCommands.values.isEmpty)
        #expect(fixture.view.lifecycleState.bridgePreflightTask == nil)
    }

    @Test("approved helper setup resumes the managed bridge attach")
    func approvedHelperSetupResumesAttach() async throws {
        let fixture = try makeFixture()
        var setupOffers = 0
        fixture.view.lifecycleState.bridgePreflightDependencies = BridgePreflightDependencies(
            resolveRemoteHome: { _, _ in "/home/alice" },
            helperSupportsBridge: { _, _, _ in false },
            offerHelperSetup: { controlPath, remote, home, helperPath, _, authorityIsCurrent in
                setupOffers += 1
                #expect(controlPath.contains("%C"))
                #expect(remote == fixture.pane.executionPlan.remoteTarget)
                #expect(home == "/home/alice")
                #expect(helperPath == "/home/alice/.awesomux/bin/awesomux-bridge-helper")
                #expect(authorityIsCurrent())
                return true
            },
            attach: { _, request in await fixture.preflight.attach(request) }
        )

        fixture.view.createSurfaceIfNeeded()
        await fixture.preflight.waitForRequestCount(1)
        await fixture.preflight.resumeRequest(0, returning: .degraded(.admissionRejected))
        await fixture.surfaceCommands.waitForCount(1)

        #expect(setupOffers == 1)
        #expect(fixture.surfaceCommands.values == ["base-\(fixture.pane.terminalSessionID.rawValue)"])
    }
}
