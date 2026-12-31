import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxTestSupport
import Foundation
import Testing
@testable import awesoMux

// All coverage runs against the injected closure seams — no live ssh, no real
// socket binds. A spy exec channel records the exact assembled commands (and
// can inject failures per command); a fake make-listener records bind/shutdown
// so make-before-break ordering and rollback are observable on one timeline.
@Suite("Bridge attach preflight")
struct BridgeAttachPreflightTests {
    static let session = TerminalSessionID(rawValue: "abc123-bridge")!
    static let request = BridgeAttachPreflight.Request(
        session: session,
        remote: RemoteTarget(user: "alice", host: "box")!,
        controlPath: "/tmp/ctl/%C",
        remoteHome: "/Users/example",
        helperPath: "/usr/local/bin/awesomux-remote-helper",
        commandBuilder: { channel in
            AmxBackend.bridgeEnvironmentPrefixedRemoteCommand(
                stateFilePath: channel.stateFilePath,
                session: session,
                helperPath: "/usr/local/bin/awesomux-remote-helper",
                remoteCommand: "zmx attach remote-id"
            )
        }
    )

    // MARK: - Happy path + ledger threading

    @Test("previousGeneration threads ledger → mint so gen strictly increments across reattaches")
    func generationIncrementsAcrossReattaches() async {
        let harness = AttachPreflightHarness()
        var gens: [Int] = []
        for _ in 0..<3 {
            let outcome = await harness.preflight.attach(Self.request)
            guard case let .ready(channel, _) = outcome else {
                Issue.record("expected ready, got \(outcome)")
                return
            }
            gens.append(channel.gen)
        }
        #expect(gens == [1, 2, 3])
        #expect(await harness.ledger.previousGeneration(for: Self.session) == 3)
    }

    // MARK: - Make-before-break ordering

    @Test("reattaches publish before breaking prior resources without accumulating forwards")
    func makeBeforeBreakOrdering() async {
        let harness = AttachPreflightHarness()
        let first = await harness.preflight.attach(Self.request)
        let second = await harness.preflight.attach(Self.request)
        guard case let .ready(channel1, _) = first, case .ready = second else {
            Issue.record("expected two ready outcomes")
            return
        }

        let events = await harness.timeline.events
        let cmds = Self.execCommands(events)
        let forwards = cmds.indices.filter { cmds[$0].contains("-O forward") }
        let publishes = cmds.indices.filter { cmds[$0].contains("cat >") }
        let cancels = cmds.indices.filter { cmds[$0].contains("-O cancel") }

        #expect(forwards.count == 2)
        #expect(publishes.count == 2)
        // Exactly one cancel across a single reattach — no dead-forward pileup.
        #expect(cancels.count == 1)
        // New forward before its publish; old forward cancelled only after publish.
        #expect(publishes[1] > forwards[1])
        #expect(cancels[0] > publishes[1])

        // The old listener is shut down only after the new publish committed.
        let shutdownIdx = events.firstIndex(of: "shutdown:/tmp/fake-listener-1.sock")
        let publishEventIdxs = events.indices.filter { events[$0].contains("cat >") }
        #expect(shutdownIdx != nil)
        #expect((shutdownIdx ?? 0) > publishEventIdxs[1])

        // The old socket is removed by its exact ledger path, never the new one.
        #expect(cmds.contains { $0.contains("rm -f") && $0.contains(channel1.remoteSocketPath) })

        _ = await harness.preflight.attach(Self.request)
        let allCommands = Self.execCommands(await harness.timeline.events)
        // 3 attaches → forwards on each, cancels only on the two reattaches.
        #expect(allCommands.filter { $0.contains("-O forward") }.count == 3)
        #expect(allCommands.filter { $0.contains("-O cancel") }.count == 2)
        #expect(allCommands.filter { $0.contains("rm -f") && $0.contains("awesomux-bridge-") }.count == 2)
    }

    @Test("retargeting tears the old generation down through its original host")
    func retargetUsesOriginalGenerationIdentityForTeardown() async {
        let harness = AttachPreflightHarness()
        guard case let .ready(oldChannel, _) = await harness.preflight.attach(Self.request) else {
            Issue.record("initial attach should be ready")
            return
        }
        let retargeted = BridgeAttachPreflight.Request(
            session: Self.session,
            remote: RemoteTarget(user: "alice", host: "new-box")!,
            controlPath: "/tmp/new-ctl/%C",
            remoteHome: "/Users/example",
            helperPath: "/usr/local/bin/awesomux-remote-helper",
            commandBuilder: Self.request.commandBuilder
        )

        guard case .ready = await harness.preflight.attach(retargeted) else {
            Issue.record("retargeted attach should be ready")
            return
        }

        let commands = Self.execCommands(await harness.timeline.events)
        let cancel = commands.first { $0.contains("-O cancel") }
        let oldSocketRemove = commands.first {
            $0.contains("rm -f") && $0.contains(oldChannel.remoteSocketPath)
        }
        #expect(cancel?.contains("alice@box") == true)
        #expect(cancel?.contains("/tmp/ctl/%C") == true)
        #expect(oldSocketRemove?.contains("alice@box") == true)
        #expect(oldSocketRemove?.contains("/tmp/ctl/%C") == true)
    }

    // MARK: - Rollback per mid-sequence failure step

    @Test("failed preparation rolls back every resource it reached", arguments: ["bind", "assembly", "forward", "admission", "publish"])
    func failedPreparationRollsBack(stage: String) async {
        let harness = AttachPreflightHarness(
            admissionMode: { stage == "admission" ? "660" : "600" },
            failIf: { command in
                (stage == "forward" && command.contains("-O forward")) || (stage == "publish" && command.contains("cat >"))
            },
            listenerFailsOn: { stage == "bind" && $0 == 1 }
        )
        let request = BridgeAttachPreflight.Request(
            session: Self.session, remote: Self.request.remote, controlPath: Self.request.controlPath,
            remoteHome: Self.request.remoteHome, helperPath: Self.request.helperPath,
            commandBuilder: { channel in stage == "assembly" ? nil : Self.request.commandBuilder(channel) }
        )
        let outcome = await harness.preflight.attach(request)
        let events = await harness.timeline.events
        let commands = Self.execCommands(events)
        switch stage {
        case "bind":
            #expect(outcome == .degraded(.listenerFailed))
            #expect(commands.isEmpty)
        case "assembly":
            #expect(outcome == .degraded(.commandFailed))
            #expect(events == ["bind:/tmp/fake-listener-1.sock", "shutdown:/tmp/fake-listener-1.sock"])
        case "forward": #expect(outcome == .degraded(.forwardFailed))
        case "admission":
            #expect(outcome == .degraded(.admissionRejected))
            #expect(commands.contains { $0.contains("stat -c %a") })
        case "publish": #expect(outcome == .degraded(.publishFailed))
        default: Issue.record("Unknown stage")
        }
        if stage != "bind" {
            #expect(events.contains("shutdown:/tmp/fake-listener-1.sock"))
        }
        if !["bind", "assembly"].contains(stage) {
            #expect(commands.contains { $0.contains("-O forward") })
            #expect(commands.contains { $0.contains("-O cancel") })
        }
        #expect(commands.contains { $0.contains("cat >") } == (stage == "publish"))
    }

    @Test("a mid-sequence failure leaves the old generation working and does not advance the ledger")
    func failureLeavesOldGenerationIntact() async {
        // First attach succeeds (gen 1). Second attach fails at publish. The old
        // gen's listener is never shut down, and the ledger stays at gen 1 so the
        // NEXT successful attach mints gen 2 (the failed attach consumed nothing).
        let box = FailBox()
        let harness = AttachPreflightHarness(failIf: { command in box.active && command.contains("cat >") })

        let first = await harness.preflight.attach(Self.request)
        guard case .ready = first else { Issue.record("first should be ready"); return }

        box.active = true
        let second = await harness.preflight.attach(Self.request)
        #expect(second == .degraded(.publishFailed))
        #expect(await harness.ledger.previousGeneration(for: Self.session) == 1)
        // The old (first) listener is untouched by the failed reattach.
        let eventsAfterFailure = await harness.timeline.events
        #expect(!eventsAfterFailure.contains("shutdown:/tmp/fake-listener-1.sock"))

        box.active = false
        let third = await harness.preflight.attach(Self.request)
        guard case let .ready(channel3, _) = third else { Issue.record("third should be ready"); return }
        #expect(channel3.gen == 2)
    }

    // MARK: - Step-5 no-op shapes (finding 16 a/b/c)

    @Test(
        "break-old teardown failures still resolve ready (finding 16 a/b/c)",
        arguments: [["-O cancel"], ["rm -f"], ["-O cancel", "rm -f"]]
    )
    func stepFiveTeardownFailuresStillReady(failing: [String]) async {
        // (a) `-O cancel` fails (master death / nothing to cancel),
        // (b) stale-socket `rm` fails (orphaned forward after restart),
        // (c) `-O cancel` rejected by the master — all degrade-never-wrong: the
        // new generation is already committed, so ready stands.
        let harness = AttachPreflightHarness(failIf: { command in
            failing.contains { needle in
                if needle == "rm -f" {
                    return command.contains(needle) && command.contains("awesomux-bridge-")
                }
                return command.contains(needle)
            }
        })
        _ = await harness.preflight.attach(Self.request)  // gen 1, no teardown yet
        let second = await harness.preflight.attach(Self.request)
        guard case .ready = second else {
            Issue.record("teardown failure must not demote a committed ready, got \(second)")
            return
        }
    }
}

extension BridgeAttachPreflightTests {
    // MARK: - Single-flight cancel-and-restart

    @Test(
        "caller or superseding attach cancellation rolls back and allows replacement",
        arguments: ["secondAttachCancelsAndRestarts", "callerCancellationThenReplacement"])
    func cancellationThenReplacement(scenario: String) async throws {
        switch scenario {
        case "secondAttachCancelsAndRestarts":
            let harness = AttachPreflightHarness()
            await harness.gate.arm()

            let first = Task { await harness.preflight.attach(Self.request) }
            // Wait until the first attach is parked at its (gated) forward — its new
            // listener is bound by now.
            await harness.gate.awaitWaiting()

            // The second attach cancels the in-flight first; the gate is cancellation-
            // aware, so the first unblocks, observes cancellation, and rolls back.
            let second = Task { await harness.preflight.attach(Self.request) }

            let firstOutcome = await first.value
            let secondOutcome = await second.value

            #expect(firstOutcome == .cancelled)
            guard case .ready = secondOutcome else {
                Issue.record("restarted attach should be ready, got \(secondOutcome)")
                return
            }
            // The cancelled attach's new listener was shut down.
            #expect(await harness.timeline.events.contains("shutdown:/tmp/fake-listener-1.sock"))
            // Only the surviving attach committed a generation.
            #expect(await harness.ledger.previousGeneration(for: Self.session) == 1)
        case "callerCancellationThenReplacement":
            let harness = AttachPreflightHarness()
            await harness.gate.arm()

            let cancelled = Task { await harness.preflight.attach(Self.request) }
            await harness.gate.awaitWaiting()
            cancelled.cancel()
            await harness.gate.release()

            #expect(await cancelled.value == .cancelled)
            #expect(await harness.ledger.previousGeneration(for: Self.session) == 0)
            #expect(await harness.timeline.events.contains("shutdown:/tmp/fake-listener-1.sock"))
            let replacement = await harness.preflight.attach(Self.request)

            guard case let .ready(channel, _) = replacement else {
                Issue.record("replacement should be ready, got \(replacement)")
                return
            }
            #expect(channel.gen == 1)
            #expect(await harness.ledger.previousGeneration(for: Self.session) == 1)
            let commands = Self.execCommands(await harness.timeline.events)
            #expect(commands.filter { $0.contains("cat >") }.count == 1)
        default: Issue.record("Unknown scenario: \(scenario)")
        }
    }

    @MainActor
    @Test("delayed retirement does not cancel an admitted same-session replacement")
    func delayedRetirementPreservesAdmittedReplacement() async throws {
        let replacementCommitted = EventRecorder<Void>()
        let timeline = TimelineLog()
        let runtime = retirementRuntime(timeline: timeline)
        let (pane, session) = retirementSession()
        let store = SessionStore(
            groups: [SessionGroup(name: "awesoMux", sessions: [session])],
            selectedSessionID: session.id
        )

        _ = runtime.bridgeAttachPreflight(
            for: Self.session,
            paneID: pane.id,
            workspaceSessionID: session.id,
            sessionStore: store
        )
        runtime.forgetBridgeAttachPreflight(for: Self.session)
        let replacementActor = runtime.bridgeAttachPreflight(
            for: Self.session,
            paneID: pane.id,
            workspaceSessionID: session.id,
            sessionStore: store
        )
        let replacement = Task.detached {
            let outcome = await replacementActor.attach(Self.request)
            await replacementCommitted.record(())
            return outcome
        }
        defer { replacement.cancel() }
        try #require(await replacementCommitted.waitForCount(1, deadline: .seconds(10)))
        guard case .ready = await replacement.value else {
            Issue.record("an admitted replacement must survive stale retirement")
            return
        }

        let retirementQueueDrained = Task { @MainActor in () }
        await retirementQueueDrained.value

        guard case .ready = await replacementActor.attach(Self.request) else {
            Issue.record("the replacement actor must remain reusable")
            return
        }
        #expect(
            await timeline.events.contains(
                "shutdown:/tmp/delayed-retirement-1.sock"
            )
        )
    }

    @MainActor private func retirementRuntime(timeline: TimelineLog) -> GhosttyRuntime {
        let listenerCounter = ListenerCounter()
        let runtime = GhosttyRuntime(initialCommandBridgeEnabled: true)
        let ledger = runtime.bridgeSocketLedger
        runtime.bridgeAttachPreflightFactoryOverride = { _ in
            BridgeAttachPreflight(
                ledger: ledger,
                now: { Date(timeIntervalSince1970: 1_000_000) },
                execChannel: { command, _ in
                    if command.contains("stat -c %a") { return Data("600\n".utf8) }
                    return Data()
                },
                makeListener: { _, _ in
                    let path = "/tmp/delayed-retirement-\(await listenerCounter.next()).sock"
                    await timeline.record("bind:\(path)")
                    return BridgeAttachPreflight.PreparedListener(socketPath: path) {
                        await timeline.record("shutdown:\(path)")
                    }
                }
            )
        }
        return runtime
    }

    @MainActor private func retirementSession() -> (TerminalPane, TerminalSession) {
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
        return (pane, session)
    }

}
