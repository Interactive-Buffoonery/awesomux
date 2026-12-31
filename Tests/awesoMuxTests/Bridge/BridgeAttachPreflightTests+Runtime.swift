import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxTestSupport
import Foundation
import Testing
@testable import awesoMux

extension BridgeAttachPreflightTests {
    @MainActor
    @Test("quit drains a committed generation before surface promotion")
    func quitDrainsCommittedGenerationBeforePromotion() async throws {
        let ledger = BridgeSocketLedger()
        let commands = TerminationCommandRecorder()
        let registry = BridgeGenerationRegistry(
            ledger: ledger,
            execChannel: { _ in Data() },
            syncExec: { commands.record($0) }
        )
        let preflight = BridgeAttachPreflight(
            ledger: ledger,
            now: { Date(timeIntervalSince1970: 1_000_000) },
            execChannel: { command, _ in
                if command.contains("stat -c %a") { return Data("600\n".utf8) }
                return Data()
            },
            makeListener: { _, _ in
                BridgeAttachPreflight.PreparedListener(
                    socketPath: "/tmp/termination-visible.sock",
                    shutdown: {}
                )
            },
            stageGeneration: { request, channel, listener, terminationBarrier in
                await registry.stageForTermination(
                    BridgeGenerationRegistry.Generation(
                        controlPath: request.controlPath,
                        remote: request.remote,
                        channel: channel,
                        shutdown: listener.shutdown,
                        terminationBarrier: terminationBarrier
                    )
                )
            },
            unstageGeneration: { token in
                await registry.discardStaged(token: token)
            }
        )

        guard case let .ready(channel, _) = await preflight.attach(Self.request) else {
            Issue.record("the fixture generation must reach its readiness commit")
            return
        }
        #expect(registry.currentToken(for: Self.session) == nil)

        registry.drainForTermination()

        #expect(commands.values.count == 3)
        #expect(commands.values.contains { $0.contains("-O cancel") })
        #expect(commands.values.contains { $0.contains(channel.remoteSocketPath) })
        #expect(commands.values.contains { $0.contains(channel.stateFilePath) })
    }

    @MainActor
    @Test("quit cancels a staged preflight before its first remote mutation")
    func quitCancelsStagedPreflightBeforeMutation() async {
        let ledger = BridgeSocketLedger()
        let stageGate = PublishGate()
        let resources = RemoteMutationRecorder()
        let registry = BridgeGenerationRegistry(
            ledger: ledger,
            execChannel: { _ in Data() },
            syncExec: { resources.apply($0) }
        )
        let preflight = BridgeAttachPreflight(
            ledger: ledger,
            execChannel: { command, _ in
                resources.apply(command)
                if command.contains("stat -c %a") { return Data("600\n".utf8) }
                return Data()
            },
            makeListener: { _, _ in
                BridgeAttachPreflight.PreparedListener(
                    socketPath: "/tmp/termination-before-mutation.sock",
                    shutdown: {}
                )
            },
            stageGeneration: { request, channel, listener, terminationBarrier in
                await registry.stageForTermination(
                    BridgeGenerationRegistry.Generation(
                        controlPath: request.controlPath,
                        remote: request.remote,
                        channel: channel,
                        shutdown: listener.shutdown,
                        terminationBarrier: terminationBarrier
                    )
                )
                await stageGate.waitOnce()
            },
            unstageGeneration: { token in
                await registry.discardStaged(token: token)
            }
        )

        let attach = Task { await preflight.attach(Self.request) }
        await stageGate.waitUntilSuspended()
        registry.drainForTermination()
        await stageGate.release()

        #expect(await attach.value == .cancelled)
        #expect(resources.forwardCreationCount == 0)
        #expect(resources.liveForwardCount == 0)
    }

    @MainActor
    @Test("rollback removes a prepared generation from the quit sweep")
    func rollbackUnstagesGenerationFromTermination() async {
        let ledger = BridgeSocketLedger()
        let commands = TerminationCommandRecorder()
        let registry = BridgeGenerationRegistry(
            ledger: ledger,
            execChannel: { _ in Data() },
            syncExec: { commands.record($0) }
        )
        let preflight = BridgeAttachPreflight(
            ledger: ledger,
            execChannel: { command, _ in
                if command.contains("stat -c %a") { return Data("640\n".utf8) }
                return Data()
            },
            makeListener: { _, _ in
                BridgeAttachPreflight.PreparedListener(
                    socketPath: "/tmp/termination-rollback.sock",
                    shutdown: {}
                )
            },
            stageGeneration: { request, channel, listener, terminationBarrier in
                await registry.stageForTermination(
                    BridgeGenerationRegistry.Generation(
                        controlPath: request.controlPath,
                        remote: request.remote,
                        channel: channel,
                        shutdown: listener.shutdown,
                        terminationBarrier: terminationBarrier
                    )
                )
            },
            unstageGeneration: { token in
                await registry.discardStaged(token: token)
            }
        )

        #expect(await preflight.attach(Self.request) == .degraded(.admissionRejected))
        registry.drainForTermination()
        #expect(commands.values.isEmpty)
    }

}

extension BridgeAttachPreflightTests {
    @MainActor
    @Test("stale ready local teardown releases a replacement before remote cleanup")
    func staleReadyLocalTeardownReleasesReplacementBeforeRemoteCleanup() async throws {
        let timeline = TimelineLog()
        let publishGate = PublishGate()
        let teardownGate = PublishGate()
        let factoryCounter = FactoryCounter()
        let runtime = makeSuspendedRuntime(
            timeline: timeline, publishGate: publishGate, teardownGate: teardownGate, factoryCounter: factoryCounter)
        let ledger = runtime.bridgeSocketLedger
        let preflight = makePreflightProvider(runtime)
        let originalActor = preflight()
        let original = Task { await originalActor.attachForSurfaceLifecycle(Self.request) }
        await publishGate.waitUntilSuspended()

        runtime.forgetBridgeAttachPreflight(for: Self.session)
        let replacementActor = preflight()
        let replacementFinished = EventRecorder<Void>()
        let replacement = Task.detached {
            let outcome = await replacementActor.attachForSurfaceLifecycle(Self.request)
            await replacementFinished.record(())
            return outcome
        }

        #expect(factoryCounter.value == 1)
        #expect(replacementActor === originalActor)
        #expect(Self.execCommands(await timeline.events).filter { $0.contains("cat >") }.count == 1)

        await publishGate.release()
        guard case let .ready(channel, _) = await original.value else {
            Issue.record("cancelled publish should report its committed ready outcome")
            return
        }
        await checkTeardown(
            runtime: runtime, channel: channel, originalActor: originalActor, teardownGate: teardownGate,
            replacementFinished: replacementFinished)
        guard case .ready = await replacement.value else {
            Issue.record("replacement should publish after local cleanup")
            return
        }

        let commands = Self.execCommands(await timeline.events)
        let publishIndices = commands.indices.filter { commands[$0].contains("cat >") }
        #expect(publishIndices.count == 2)
        #expect(await ledger.previousGeneration(for: Self.session) == 1)
    }

    @MainActor
    private func makePreflightProvider(_ runtime: GhosttyRuntime) -> @MainActor () -> BridgeAttachPreflight {
        let pane = TerminalPane(
            title: "bridge",
            workingDirectory: "/tmp",
            executionPlan: .local
        )
        let session = TerminalSession(
            title: "session",
            workingDirectory: "/tmp",
            layout: .pane(pane),
            activePaneID: pane.id
        )
        let store = SessionStore(
            groups: [SessionGroup(name: "awesoMux", sessions: [session])],
            selectedSessionID: session.id
        )
        return {
            runtime.bridgeAttachPreflight(
                for: Self.session,
                paneID: pane.id,
                workspaceSessionID: session.id,
                sessionStore: store
            )
        }
    }

    @MainActor
    private func checkTeardown(
        runtime: GhosttyRuntime, channel: BridgeChannel, originalActor: BridgeAttachPreflight,
        teardownGate: PublishGate, replacementFinished: EventRecorder<Void>
    ) async {
        let staleCleanup = Task { @MainActor in
            await runtime.discardCommittedBridgeGeneration(
                session: Self.session,
                channel: channel,
                controlPath: Self.request.controlPath,
                remote: Self.request.remote
            )
            await originalActor.completeReadyOutcome(token: channel.token)
        }
        await teardownGate.waitUntilSuspended()

        let replacementFinishedBeforeRemoteCleanup = await replacementFinished.waitForCount(
            1,
            deadline: .seconds(10)
        )
        await teardownGate.release()
        await staleCleanup.value
        #expect(replacementFinishedBeforeRemoteCleanup)
    }

    @MainActor
    private func makeSuspendedRuntime(
        timeline: TimelineLog, publishGate: PublishGate, teardownGate: PublishGate, factoryCounter: FactoryCounter
    ) -> GhosttyRuntime {
        let listenerCounter = ListenerCounter()
        let runtime = GhosttyRuntime(initialCommandBridgeEnabled: true)
        let ledger = runtime.bridgeSocketLedger
        runtime.bridgeAttachPreflightFactoryOverride = { _ in
            factoryCounter.value += 1
            return BridgeAttachPreflight(
                ledger: ledger,
                now: { Date(timeIntervalSince1970: 1_000_000) },
                execChannel: { command, _ in
                    await timeline.record("exec:\(command)")
                    if command.contains("cat >") {
                        await publishGate.waitOnce()
                    }
                    if command.contains("stat -c %a") { return Data("600\n".utf8) }
                    return Data()
                },
                makeListener: { _, _ in
                    let path = "/tmp/fake-listener-\(await listenerCounter.next()).sock"
                    await timeline.record("bind:\(path)")
                    return BridgeAttachPreflight.PreparedListener(socketPath: path) {
                        await timeline.record("shutdown:\(path)")
                    }
                }
            )
        }
        runtime.bridgeGenerationRegistry = BridgeGenerationRegistry(
            ledger: ledger,
            execChannel: { command in
                await teardownGate.waitOnce()
                return Data(command.utf8)
            }
        )
        return runtime
    }

    // MARK: - Owner-only admission parse

    @Test(
        "owner-only admission accepts owner-only modes and rejects group/world access",
        arguments: [("600", true), ("700", true), ("640", false), ("660", false), ("666", false), ("", false), ("garbage", false)]
    )
    func admissionParse(mode: String, passes: Bool) {
        #expect(AmxBackend.bridgeAdmissionPassed(statOutput: mode.isEmpty ? "" : mode + "\n") == passes)
    }

    // MARK: - Helpers

    static func execCommands(_ events: [String]) -> [String] {
        events.filter { $0.hasPrefix("exec:") }.map { String($0.dropFirst("exec:".count)) }
    }
}
