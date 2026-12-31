import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxTestSupport
import Foundation
import Testing
@testable import awesoMux

// MARK: - Test doubles

private enum HarnessError: Error { case injected }

/// A plain mutable flag flipped between attaches. Only ever touched from the
/// test's own serialized flow (before/after an `await attach`), so a lock buys
/// nothing; `@unchecked Sendable` documents that the closure captures it.
final class FailBox: @unchecked Sendable {
    var active = false
}

@MainActor
final class FactoryCounter {
    var value = 0
}

actor TimelineLog {
    private(set) var events: [String] = []
    func record(_ event: String) { events.append(event) }
}

actor ListenerCounter {
    var value = 0
    func next() -> Int { value += 1; return value }
}

/// A one-shot, cancellation-aware gate used only by the single-flight test to
/// park an attach at its forward step until the run's own cancellation unblocks
/// it — making cancel-and-restart deterministic without sleeps or yield races.
actor AttachGate {
    private var armed = false
    private var waiter: SignalResumer?
    private var isWaiting = false
    private var entryWaiters: [SignalResumer] = []
    private var released = false

    func arm() { armed = true }

    func waitOnceForForward(_ command: String) async {
        guard armed, command.contains("-O forward") else { return }
        armed = false
        _ = await withTaskCancellationHandler {
            await awaitSignal { continuation in
                if released {
                    continuation.resume()
                    return
                }
                waiter = continuation
                isWaiting = true
                let pending = entryWaiters
                entryWaiters.removeAll()
                pending.forEach { $0.resume() }
            }
        } onCancel: {
            Task { await self.release() }
        }
    }

    func awaitWaiting() async {
        guard !isWaiting else { return }
        await awaitSignal { entryWaiters.append($0) }
    }

    func release() {
        released = true
        waiter?.resume()
        waiter = nil
    }
}

actor PublishGate {
    private var continuation: SignalResumer?
    private var suspensionWaiters: [SignalResumer] = []
    private var hasWaited = false

    func waitOnce() async {
        guard !hasWaited else { return }
        hasWaited = true
        await awaitSignal { continuation in
            self.continuation = continuation
            suspensionWaiters.forEach { $0.resume() }
            suspensionWaiters.removeAll()
        }
    }

    func waitUntilSuspended() async {
        guard continuation == nil else { return }
        await awaitSignal { suspensionWaiters.append($0) }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

final class TerminationCommandRecorder: @unchecked Sendable {
    private let lock = NSLock()
    var commands: [String] = []

    var values: [String] {
        lock.withLock { commands }
    }

    func record(_ command: String) {
        lock.withLock { commands.append(command) }
    }
}

final class RemoteMutationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var forwardCreations = 0
    private var liveForwards = 0

    var forwardCreationCount: Int {
        lock.withLock { forwardCreations }
    }

    var liveForwardCount: Int {
        lock.withLock { liveForwards }
    }

    func apply(_ command: String) {
        lock.withLock {
            if command.contains("-O forward") {
                forwardCreations += 1
                liveForwards += 1
            } else if command.contains("-O cancel") {
                liveForwards = max(0, liveForwards - 1)
            }
        }
    }
}

struct AttachPreflightHarness {
    let preflight: BridgeAttachPreflight
    let ledger: BridgeSocketLedger
    let timeline: TimelineLog
    let gate: AttachGate

    init(
        admissionMode: @escaping @Sendable () -> String = { "600" },
        failIf: @escaping @Sendable (String) -> Bool = { _ in false },
        listenerFailsOn: @escaping @Sendable (Int) -> Bool = { _ in false }
    ) {
        let timeline = TimelineLog()
        let ledger = BridgeSocketLedger()
        let gate = AttachGate()
        let counter = ListenerCounter()

        let exec: BridgeAttachPreflight.ExecChannel = { command, _ in
            await timeline.record("exec:\(command)")
            await gate.waitOnceForForward(command)
            if failIf(command) { throw HarnessError.injected }
            if command.contains("stat -c %a") {
                return Data((admissionMode() + "\n").utf8)
            }
            return Data()
        }
        let makeListener: BridgeAttachPreflight.MakeListener = { _, _ in
            let attempt = await counter.next()
            if listenerFailsOn(attempt) { throw HarnessError.injected }
            let path = "/tmp/fake-listener-\(attempt).sock"
            await timeline.record("bind:\(path)")
            return BridgeAttachPreflight.PreparedListener(socketPath: path) {
                await timeline.record("shutdown:\(path)")
            }
        }

        self.timeline = timeline
        self.ledger = ledger
        self.gate = gate
        self.preflight = BridgeAttachPreflight(
            ledger: ledger,
            now: { Date(timeIntervalSince1970: 1_000_000) },
            execChannel: exec,
            makeListener: makeListener
        )
    }
}
