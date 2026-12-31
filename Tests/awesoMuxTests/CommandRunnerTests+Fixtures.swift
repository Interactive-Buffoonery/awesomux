import AwesoMuxTestSupport
import Darwin
import Foundation
import Testing
@testable import awesoMux

/// The orphan keeps an inherited output pipe open while reading a fixture-owned
/// input pipe. Closing our writer releases it without signaling a reusable PID.
final class InheritedWriterFixture: @unchecked Sendable {
    let directory: URL
    let readyFile: URL
    let exitedFile: URL
    private let control = Pipe()
    private let lock = NSLock()
    private var cleaned = false

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "runner-writer-\(UUID().uuidString)")
        readyFile = directory.appending(path: "ready")
        exitedFile = directory.appending(path: "exited")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit {
        cleanup()
        try? FileManager.default.removeItem(at: directory)
    }

    func attach(to process: Process) {
        process.standardInput = control
    }

    func arguments(stderr: Bool) -> [String] {
        let redirect = stderr ? "1>/dev/null" : "2>/dev/null"
        // Preserve stdin on fd 3 because the shell redirects a background job's
        // stdin to /dev/null. read is a builtin, so cleanup leaves no grandchild.
        let script = "exec 3<&0; (: > \"$1\"; IFS= read -r line <&3; : > \"$2\") \(redirect) & echo ready; exit 0"
        return ["-c", script, "sh", readyFile.path, exitedFile.path]
    }

    var writerIsAlive: Bool {
        FileManager.default.fileExists(atPath: readyFile.path)
            && !FileManager.default.fileExists(atPath: exitedFile.path)
    }

    func cleanup() {
        lock.withLock {
            guard !cleaned else { return }
            cleaned = true
            try? control.fileHandleForWriting.close()
        }
    }
}

final class SpawnObservation: @unchecked Sendable {
    private let lock = NSLock()
    var process: Process?
    private var invoked = false

    var hasExited: Bool {
        lock.withLock { process.map { $0.processIdentifier > 0 && !$0.isRunning } ?? false }
    }

    var wasInvoked: Bool {
        lock.withLock { invoked }
    }

    func record() {
        lock.withLock { invoked = true }
    }

    func run(_ process: Process) throws {
        lock.withLock {
            invoked = true
            self.process = process
        }
        try process.run()
    }

    func forceKill() {
        let process = lock.withLock { self.process }
        if let process, process.isRunning {
            Darwin.kill(process.processIdentifier, SIGKILL)
        }
    }
}

final class ProcessDelayGate: @unchecked Sendable {
    private typealias DelayContinuation = ValueResumer<Result<Void, Error>>

    private let lock = NSLock()
    private var delayWaiters: [(id: UUID, continuation: DelayContinuation)] = []
    private var requestWaiters: [(count: Int, resumer: SignalResumer)] = []
    private var requests: [Duration] = []

    var requestedDurations: [Duration] {
        lock.withLock { requests }
    }

    func wait(for duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            let result = await awaitValue(fallback: Result<Void, Error>.failure(CancellationError())) { continuation in
                lock.lock()
                requests.append(duration)
                let ready = requestWaiters.filter { requests.count >= $0.count }
                requestWaiters.removeAll { requests.count >= $0.count }
                guard !Task.isCancelled else {
                    lock.unlock()
                    ready.forEach { $0.resumer.resume() }
                    continuation.resume(returning: .failure(CancellationError()))
                    return
                }
                delayWaiters.append((id, continuation))
                lock.unlock()
                ready.forEach { $0.resumer.resume() }
            }
            try result.get()
        } onCancel: {
            let continuation: DelayContinuation? = lock.withLock {
                guard let index = delayWaiters.firstIndex(where: { $0.id == id }) else {
                    return nil
                }
                return delayWaiters.remove(at: index).continuation
            }
            continuation?.resume(returning: .failure(CancellationError()))
        }
    }

    func waitForRequestCount(_ count: Int) async {
        await awaitSignal { resumer in
            lock.lock()
            guard requests.count < count else {
                lock.unlock()
                resumer.resume()
                return
            }
            requestWaiters.append((count, resumer))
            lock.unlock()
        }
    }

    func advanceOneCycle() {
        let continuations = lock.withLock {
            let continuations = delayWaiters
            delayWaiters.removeAll()
            return continuations
        }
        continuations.forEach { $0.continuation.resume(returning: .success(())) }
    }
}

final class ScheduledOperationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var operation: (@Sendable () -> Void)?

    var hasOperation: Bool {
        lock.withLock { operation != nil }
    }

    func schedule(_ operation: @escaping @Sendable () -> Void) {
        lock.withLock { self.operation = operation }
    }

    func run() {
        lock.withLock {
            let operation = self.operation
            self.operation = nil
            return operation
        }?()
    }
}
