import Darwin
import Foundation

extension ProcessCommandRunner {
    struct Lifecycle: Sendable {
        let execution: ProcessExecution
        let timeout: Duration
        let delay: Delay
        let resume = SingleResume()
        let timeoutState = TimeoutState()
        let cancellationState = CancellationState()

        func terminateAfterCancellation() {
            execution.terminate()
            if !execution.process.isRunning {
                execution.stopReading()
                resume.resume(returning: ())
            }
            cancellationState.armEscalation {
                do { try await delay(.seconds(1)) } catch { return }
                execution.kill()
                execution.stopReading()
                resume.resume(returning: ())
            }
        }

        func scheduleSpawn(_ executable: String, continuation: CheckedContinuation<Void, Error>, schedule: Schedule, spawn: @escaping Spawn)
        {
            resume.install(continuation)

            execution.process.terminationHandler = { _ in
                if timeoutState.didTimeOut || cancellationState.isCancelled {
                    execution.stopReading()
                }
                resume.resume(returning: ())
            }

            guard !Task.isCancelled, !cancellationState.isCancelled else {
                _ = cancellationState.cancel()
                try? execution.stdoutPipe.fileHandleForWriting.close()
                try? execution.stderrPipe.fileHandleForWriting.close()
                resume.resume(throwing: CancellationError())
                return
            }

            schedule {

                launch(executable, spawn: spawn)
            }
        }

        private func launch(_ executable: String, spawn: Spawn) {
            guard !cancellationState.isCancelled else {
                timeoutState.finish()
                cancellationState.finish()
                try? execution.stdoutPipe.fileHandleForWriting.close()
                try? execution.stderrPipe.fileHandleForWriting.close()
                resume.resume(throwing: CancellationError())
                return
            }
            do {
                try spawn(execution.process)
                if cancellationState.didSpawn(cancelledNow: false) {
                    // Cancellation may arrive while spawn is blocked, when
                    // the cancellation handler has no child to terminate yet.
                    terminateAfterCancellation()
                } else {
                    armTimeout()
                }
            } catch {
                timeoutState.finish()
                cancellationState.finish()
                // A failed spawn leaves parent-owned pipe writers open. Close
                // them before resuming so both drains reach EOF.
                try? execution.stdoutPipe.fileHandleForWriting.close()
                try? execution.stderrPipe.fileHandleForWriting.close()
                if cancellationState.isCancelled {
                    resume.resume(throwing: CancellationError())
                } else {
                    resume.resume(
                        throwing: CommandRunnerError.spawnFailed(
                            executable,
                            reason: error.localizedDescription
                        ))
                }
            }
        }

        private func armTimeout() {
            timeoutState.arm {
                do { try await delay(timeout) } catch { return }
                guard timeoutState.claimTimeout(if: { !execution.isComplete }) else {
                    // Foundation can drop or delay the exit callback. Once
                    // the child and readers finish, preserve its real result.
                    if execution.isComplete { resume.resume(returning: ()) }
                    return
                }
                execution.terminate()  // SIGTERM
                if !execution.process.isRunning {
                    execution.stopReading()
                    resume.resume(returning: ())
                }
                do { try await delay(.seconds(1)) } catch { return }
                execution.kill()  // SIGKILL
                execution.stopReading()
                resume.resume(returning: ())
            }
        }
    }
}
// MARK: - CancellationState

/// Coordinates cancellation with synchronous spawn. Exactly one side starts
/// termination: cancellation immediately when a child exists, or the spawn path
/// after a cancellation that arrived while no child existed.
final class CancellationState: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var spawned = false
    private var startedTermination = false
    private var escalationTask: Task<Void, Never>?
    private var finished = false

    func cancel() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        return claimTerminationIfReady()
    }

    func didSpawn(cancelledNow: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        spawned = true
        cancelled = cancelled || cancelledNow
        return claimTerminationIfReady()
    }

    func armEscalation(_ operation: @escaping @Sendable () async -> Void) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        escalationTask = Task { await operation() }
        lock.unlock()
    }

    func finish() {
        lock.lock()
        finished = true
        let escalationTask = escalationTask
        self.escalationTask = nil
        lock.unlock()
        escalationTask?.cancel()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    private func claimTerminationIfReady() -> Bool {
        guard cancelled, spawned, !startedTermination else { return false }
        startedTermination = true
        return true
    }
}

// MARK: - TimeoutState

/// Arms the deadline after spawn and keeps it active until child exit and both
/// output readers have completed. Child exit alone does not finish the operation.
final class TimeoutState: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var finished = false
    private var timedOut = false

    func arm(_ operation: @escaping @Sendable () async -> Void) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        task = Task { await operation() }
        lock.unlock()
    }

    func claimTimeout(if operationIsPending: () -> Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        // Foundation may report isRunning=false before delivering its exit
        // callback. Completed output plus an exited child must remain success.
        guard !finished, operationIsPending() else { return false }
        timedOut = true
        return true
    }

    func finish() {
        lock.lock()
        finished = true
        let task = task
        self.task = nil
        lock.unlock()
        task?.cancel()
    }

    var didTimeOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return timedOut
    }
}

/// The callback, deadline, cancellation, and spawn failure paths race to release
/// the same wait. The continuation is installed before any spawn is scheduled,
/// so none of those paths can resume it before installation.
final class SingleResume: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    func install(_ continuation: CheckedContinuation<Void, Error>) {
        lock.withLock { self.continuation = continuation }
    }

    func resume(returning value: Void) {
        take()?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        take()?.resume(throwing: error)
    }

    private func take() -> CheckedContinuation<Void, Error>? {
        lock.lock()
        defer { lock.unlock() }
        let continuation = continuation
        self.continuation = nil
        return continuation
    }
}
