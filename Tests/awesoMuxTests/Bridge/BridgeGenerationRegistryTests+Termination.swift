import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxTestSupport
import Dispatch
import Foundation
import Testing
@testable import awesoMux

extension BridgeGenerationRegistryTests {
    // MARK: - App-quit sweep

    @Test("the quit sweep runs exact-path cancel + rm for every live generation")
    func quitSweepIsExactPathForEveryGeneration() async {
        let harness = GenerationRegistryHarness()
        let sessionB = TerminalSessionID(rawValue: "def456-bridge")!
        let channelA = Self.channel(remoteSuffix: "aaaa")
        let channelB = Self.channel(session: sessionB, remoteSuffix: "bbbb")
        harness.registry.register(harness.generation(channel: channelA), for: Self.session)
        harness.registry.register(harness.generation(channel: channelB), for: sessionB)

        harness.registry.drainForTermination(budget: 2)
        await harness.awaitSyncDrained(expected: 6)

        let cmds = harness.syncCommands
        #expect(cmds.count == 6)  // cancel + socket rm + state-file rm per generation
        for suffix in ["aaaa", "bbbb"] {
            #expect(cmds.contains { $0.contains("-O cancel") && $0.contains("awesomux-bridge-\(suffix).sock") })
            #expect(cmds.contains { $0.contains("rm -f") && $0.contains("awesomux-bridge-\(suffix).sock") })
        }
        // One exact-path state-file rm per generation (finding #7).
        #expect(cmds.filter { $0.contains("rm -f") && $0.contains(".awesomux/bridge/") }.count == 2)
        for command in cmds {
            #expect(!command.contains("*"), "glob found: \(command)")
            #expect(!command.contains("find "), "find-sweep found: \(command)")
        }
    }

    @Test("the quit sweep respects its bound even when the exec is slow")
    func quitSweepRespectsBound() async {
        // Each command sleeps far past the budget; the sweep must still return
        // in ~budget by abandoning the still-running background work.
        let harness = GenerationRegistryHarness(slowSyncExecSeconds: 5)
        for index in 0..<3 {
            harness.registry.register(
                harness.generation(
                    channel: Self.channel(session: TerminalSessionID(rawValue: "s\(index)-bridge")!, remoteSuffix: "s\(index)")),
                for: TerminalSessionID(rawValue: "s\(index)-bridge")!
            )
        }

        harness.registry.drainForTermination(budget: 0.3)

        // None of the five-second commands can have completed inside the
        // 0.3-second drain budget; the returned recorder state proves the
        // sweep abandoned the still-running background work.
        #expect(harness.syncCommands.isEmpty)
    }

    @Test("approved termination waits past the old budget for mutation then cleanup")
    func approvedTerminationWaitsForMutationAndCleanup() async throws {
        let ledger = BridgeSocketLedger()
        let mutationGate = RemoteCleanupGate()
        let cleanup = CommandRecorder()
        let drainCompletion = CommandRecorder()
        let barrier = BridgePreflightTerminationBarrier()
        let channel = Self.channel(remoteSuffix: "termination-barrier")
        let shutdown = CommandRecorder()
        let registry = stageTermination(ledger: ledger, channel: channel, cleanup: cleanup, shutdown: shutdown, barrier: barrier)
        await ledger.commit(
            session: Self.session,
            generation: channel.gen,
            remoteSocketPath: channel.remoteSocketPath,
            mintedAt: Date(timeIntervalSince1970: 1_000_000)
        )

        let mutation = Task {
            try? await barrier.performMutation {
                await mutationGate.block("mutation")
                return Data()
            }
        }
        await mutationGate.waitForCount(1)
        let drain = Task {
            await registry.drainForTerminationBeforeExit()
            drainCompletion.record("complete")
        }

        await Task.yield()
        registry.register(
            BridgeGenerationRegistry.Generation(
                controlPath: Self.controlPath,
                remote: Self.remote,
                channel: channel,
                shutdown: { shutdown.recordShutdown() }
            ),
            for: Self.session
        )

        try await Task.sleep(for: .milliseconds(2_100))
        #expect(cleanup.commands.isEmpty)
        #expect(drainCompletion.count == 0)

        await mutationGate.release()
        _ = await mutation.value
        await drain.value
        #expect(cleanup.count == 3)
        #expect(drainCompletion.count == 1)
        #expect(shutdown.shutdownCount == 1)
        #expect(await ledger.previousGeneration(for: Self.session) == 0)
    }

    private func stageTermination(
        ledger: BridgeSocketLedger, channel: BridgeChannel, cleanup: CommandRecorder, shutdown: CommandRecorder,
        barrier: BridgePreflightTerminationBarrier
    ) -> BridgeGenerationRegistry {
        let registry = BridgeGenerationRegistry(
            ledger: ledger,
            execChannel: { command in
                cleanup.record(command)
                return Data()
            },
            syncExec: { _ in }
        )
        registry.stageForTermination(
            BridgeGenerationRegistry.Generation(
                controlPath: Self.controlPath,
                remote: Self.remote,
                channel: channel,
                shutdown: { shutdown.recordShutdown() },
                terminationBarrier: barrier
            )
        )
        return registry
    }
}

// MARK: - Test doubles

final class CommandRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _commands: [String] = []
    private var _shutdownCount = 0

    var commands: [String] {
        lock.lock(); defer { lock.unlock() }
        return _commands
    }
    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return _commands.count
    }
    var shutdownCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _shutdownCount
    }

    func record(_ command: String) {
        lock.lock(); defer { lock.unlock() }
        _commands.append(command)
    }
    func recordShutdown() {
        lock.lock(); defer { lock.unlock() }
        _shutdownCount += 1
    }
}

actor RemoteCleanupGate {
    private(set) var commands: [String] = []
    private var releaseWaiters: [SignalResumer] = []
    private var countWaiter: (expected: Int, continuation: SignalResumer)?

    func block(_ command: String) async {
        commands.append(command)
        if let countWaiter, commands.count >= countWaiter.expected {
            self.countWaiter = nil
            countWaiter.continuation.resume()
        }
        await awaitSignal { releaseWaiters.append($0) }
    }

    func waitForCount(_ expected: Int) async {
        guard commands.count < expected else { return }
        await awaitSignal { countWaiter = (expected, $0) }
    }

    func release() {
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

@MainActor
struct GenerationRegistryHarness {
    let registry: BridgeGenerationRegistry
    let ledger: BridgeSocketLedger
    private let execRecorder = CommandRecorder()
    private let syncRecorder = CommandRecorder()
    private let shutdownRecorder = CommandRecorder()

    var execCommands: [String] { execRecorder.commands }
    var shutdownCount: Int { shutdownRecorder.shutdownCount }
    var syncCommands: [String] { syncRecorder.commands }

    init(slowSyncExecSeconds: Double = 0) {
        let ledger = BridgeSocketLedger()
        let exec = execRecorder
        let sync = syncRecorder
        self.ledger = ledger
        self.registry = BridgeGenerationRegistry(
            ledger: ledger,
            execChannel: { command in
                exec.record(command)
                return Data()
            },
            syncExec: { command in
                if slowSyncExecSeconds > 0 {
                    Thread.sleep(forTimeInterval: slowSyncExecSeconds)
                }
                sync.record(command)
            }
        )
    }

    func generation(channel: BridgeChannel) -> BridgeGenerationRegistry.Generation {
        let recorder = shutdownRecorder
        return BridgeGenerationRegistry.Generation(
            controlPath: BridgeGenerationRegistryTests.controlPath,
            remote: BridgeGenerationRegistryTests.remote,
            channel: channel,
            shutdown: { recorder.recordShutdown() }
        )
    }

    func commitLedger(session: TerminalSessionID, channel: BridgeChannel) async {
        await ledger.commit(
            session: session,
            generation: channel.gen,
            remoteSocketPath: channel.remoteSocketPath,
            mintedAt: Date(timeIntervalSince1970: 1_000_000)
        )
    }

    /// The quit sweep runs its commands off the main thread; poll until the spy
    /// has recorded them (fast-exec cases) so assertions see a settled state.
    func awaitSyncDrained(expected: Int) async {
        for _ in 0..<200 where syncRecorder.count < expected {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}
