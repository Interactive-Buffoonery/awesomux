import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Foundation

/// Orders synchronous app-termination cleanup after any remote mutation that
/// an attach already started, while preventing the attach from starting another
/// mutation after termination begins. The approved-quit path awaits this
/// barrier asynchronously before replying to AppKit, so the main thread stays
/// responsive without allowing process exit ahead of cleanup.
final class BridgePreflightTerminationBarrier: @unchecked Sendable {
    enum Terminated: Error {
        case requested
    }

    private let condition = NSCondition()
    private var activeMutationCount = 0
    private var isTerminationRequested = false
    private var cancellation: (@Sendable () -> Void)?

    func installCancellation(_ cancellation: @escaping @Sendable () -> Void) {
        let shouldCancel = condition.withLock {
            self.cancellation = cancellation
            return isTerminationRequested
        }
        if shouldCancel { cancellation() }
    }

    func clearCancellation() {
        condition.withLock { cancellation = nil }
    }

    func requestTermination() {
        let cancellation = condition.withLock {
            isTerminationRequested = true
            return self.cancellation
        }
        cancellation?()
    }

    func performMutation<T: Sendable>(
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        guard beginMutation() else { throw Terminated.requested }
        defer { finishMutation() }
        return try await operation()
    }

    func waitUntilDrained() {
        condition.lock()
        while activeMutationCount > 0 {
            condition.wait()
        }
        condition.unlock()
    }

    func waitUntilDrainedAsync() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                self.waitUntilDrained()
                continuation.resume()
            }
        }
    }

    private func beginMutation() -> Bool {
        condition.withLock {
            guard !isTerminationRequested else { return false }
            activeMutationCount += 1
            return true
        }
    }

    private func finishMutation() {
        condition.withLock {
            activeMutationCount -= 1
            if activeMutationCount == 0 { condition.broadcast() }
        }
    }
}
