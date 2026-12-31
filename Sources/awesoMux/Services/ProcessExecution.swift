import Darwin
import Foundation

// MARK: - ProcessExecution

/// Boxes the non-`Sendable` `Process`/`Pipe` trio so the timeout, drain, and
/// cancellation closures can reach them across threads. `terminate()`,
/// `isRunning`, and `kill(2)` are all safe to call off-thread.
final class ProcessExecution: @unchecked Sendable {
    let process = Process()
    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    let stdoutReader: ProcessCommandOutputReader
    let stderrReader: ProcessCommandOutputReader

    init() {
        stdoutReader = ProcessCommandOutputReader(stdoutPipe.fileHandleForReading)
        stderrReader = ProcessCommandOutputReader(stderrPipe.fileHandleForReading)
    }

    var isComplete: Bool {
        !process.isRunning && stdoutReader.isFinished && stderrReader.isFinished
    }

    func stopReading() {
        stdoutReader.stop()
        stderrReader.stop()
    }

    func terminate() {
        if process.isRunning {
            process.terminate()
        }
    }

    func kill() {
        if process.isRunning {
            Darwin.kill(process.processIdentifier, SIGKILL)
        }
    }
}

// MARK: - ProcessCommandOutputReader

/// The serial queue owns the buffer and descriptor. Cancellation is thread-safe,
/// but only the source's cancellation handler closes the descriptor, after any
/// in-flight read has returned. Each stream has its own queue and drains independently.
final class ProcessCommandOutputReader: @unchecked Sendable {
    private let handle: FileHandle
    private let queue = DispatchQueue(label: "awesomux.command-output", qos: .utility)
    private let source: DispatchSourceRead
    private var data = Data()
    private var started = false
    private var stopRequested = false
    private let completionLock = NSLock()
    private var finished = false
    private var truncated = false

    var isTruncated: Bool { completionLock.withLock { truncated } }

    var isFinished: Bool { completionLock.withLock { finished } }

    init(_ handle: FileHandle) {
        self.handle = handle
        source = DispatchSource.makeReadSource(fileDescriptor: handle.fileDescriptor, queue: queue)
    }

    func readToEnd() async -> Data {
        await withCheckedContinuation { continuation in
            queue.async {
                let descriptor = self.handle.fileDescriptor
                let flags = fcntl(descriptor, F_GETFL)
                let configured = flags >= 0 && fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0
                self.source.setEventHandler {
                    var buffer = [UInt8](repeating: 0, count: 16_384)
                    let count = Darwin.read(descriptor, &buffer, buffer.count)
                    if count > 0 {
                        let retained = min(count, ProcessCommandRunner.maxOutputBytes - self.data.count)
                        self.data.append(contentsOf: buffer.prefix(retained))
                        if retained < count {
                            self.completionLock.withLock { self.truncated = true }
                        }
                    } else if count == 0 || (errno != EINTR && errno != EAGAIN) {
                        self.source.cancel()
                    }
                }
                self.source.setCancelHandler {
                    try? self.handle.close()
                    self.source.setEventHandler(handler: nil)
                    self.source.setCancelHandler(handler: nil)
                    self.completionLock.withLock { self.finished = true }
                    continuation.resume(returning: self.data)
                }
                self.started = true
                self.source.activate()
                if self.stopRequested || !configured { self.source.cancel() }
            }
        }
    }

    func stop() {
        queue.async {
            self.stopRequested = true
            if self.started { self.source.cancel() }
        }
    }
}
