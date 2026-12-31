import UnicodeHygiene
import Darwin
import Foundation

// MARK: - ProcessCommandRunner

/// Real `CommandRunner` backed by `Process`. Execs the binary directly (no
/// shell), drains stdout and stderr fully so a chatty child can't deadlock on a
/// full pipe, and bounds child execution plus output collection by `timeout`.
/// Timeout/cancellation sends SIGTERM to a live child, escalating to SIGKILL
/// after one second. Collection stops when that child exits or is killed;
/// descendants are not signaled.
///
/// The environment is built explicitly from a minimal base plus the caller's
/// keys: a bundled `.app` inherits launchd's stripped `PATH`, so a
/// trusted default `PATH` is seeded when the caller did not pin one, letting the
/// Claude Node CLI resolve its own sub-tools. Nothing else from the host
/// environment leaks in.
struct ProcessCommandRunner: CommandRunner {
    /// Retained bytes per stream; overflow is drained but never returned as a result.
    static let maxOutputBytes = 512 * 1024

    typealias ReadOutput = @Sendable (ProcessCommandOutputReader) async -> Data
    typealias Delay = @Sendable (Duration) async throws -> Void
    typealias Schedule = @Sendable (@escaping @Sendable () -> Void) -> Void
    typealias Spawn = @Sendable (Process) throws -> Void

    /// Trusted absolute tool dirs, used as the `PATH` of last resort when the
    /// caller did not supply one.
    static var defaultToolPath: String {
        [
            FileManager.default.homeDirectoryForCurrentUser
                .appending(path: ".local/bin", directoryHint: .isDirectory)
                .path,
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
        ].joined(separator: ":")
    }

    /// Resolve an executable reference to an on-disk URL, or `nil` if no
    /// executable is found. A reference containing `/` is tilde-expanded and
    /// checked directly; a bare name is searched across the `:`-separated
    /// `searchPath` dirs (each tilde-expanded), first executable match wins.
    ///
    /// Shared by `resolvedExecutableURL` and the Codex app-server transport so the
    /// two spawn paths resolve bare names identically. Callers throw their own
    /// not-found error on `nil` — the resolver stays error-type-agnostic.
    static func resolveExecutable(
        _ reference: String,
        searchPath: String,
        homeDirectoryURL: URL
    ) -> URL? {
        func expandingTilde(_ path: String) -> String {
            if path == "~" {
                return homeDirectoryURL.path
            }
            if path.hasPrefix("~/") {
                return homeDirectoryURL.appending(path: String(path.dropFirst(2))).path
            }
            return path
        }

        if reference.contains("/") {
            let path = expandingTilde(reference)
            return FileManager.default.isExecutableFile(atPath: path) ? URL(fileURLWithPath: path) : nil
        }

        for rawDirectory in searchPath.split(separator: ":", omittingEmptySubsequences: true) {
            let directory = expandingTilde(String(rawDirectory))
            let candidate = URL(fileURLWithPath: directory, isDirectory: true)
                .appending(path: reference)
                .path
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate)
            }
        }

        return nil
    }

    var timeout: Duration
    private let defaultPath: String
    private let homeDirectoryURL: URL
    private let delay: Delay
    private let schedule: Schedule
    private let spawn: Spawn
    private let readOutput: ReadOutput

    init(
        timeout: Duration = .seconds(30),
        defaultPath: String = ProcessCommandRunner.defaultToolPath,
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        delay: @escaping Delay = { try await ContinuousClock().sleep(for: $0) },
        schedule: @escaping Schedule = {
            DispatchQueue.global(qos: .userInitiated).async(execute: $0)
        },
        spawn: @escaping Spawn = { try $0.run() },
        readOutput: @escaping ReadOutput = { await $0.readToEnd() }
    ) {
        self.timeout = timeout
        self.defaultPath = defaultPath
        self.homeDirectoryURL = homeDirectoryURL
        self.delay = delay
        self.schedule = schedule
        self.spawn = spawn
        self.readOutput = readOutput
    }

    private func makeExecution(executable: String, args: [String], env: [String: String], cwd: URL?) throws -> ProcessExecution {
        let environment = resolvedEnvironment(env)
        let executableURL = try resolvedExecutableURL(executable: executable, environment: environment)

        let execution = ProcessExecution()
        execution.process.executableURL = executableURL
        execution.process.arguments = args
        execution.process.environment = environment
        if let cwd {
            execution.process.currentDirectoryURL = cwd
        }
        execution.process.standardOutput = execution.stdoutPipe
        execution.process.standardError = execution.stderrPipe
        return execution
    }

    func run(
        executable: String,
        args: [String],
        env: [String: String],
        cwd: URL?
    ) async throws -> CommandResult {
        try Task.checkCancellation()

        let execution = try makeExecution(executable: executable, args: args, env: env, cwd: cwd)

        // Each reader owns its descriptor until EOF or an explicit stop. A
        // descendant can retain a writer even after the direct child exits.
        let readOutput = readOutput
        let stdoutTask = Task { await readOutput(execution.stdoutReader) }
        let stderrTask = Task { await readOutput(execution.stderrReader) }

        let lifecycle = Lifecycle(execution: execution, timeout: timeout, delay: delay)
        let timeoutState = lifecycle.timeoutState
        let cancellationState = lifecycle.cancellationState
        defer {
            timeoutState.finish()
            cancellationState.finish()
        }

        return try await withTaskCancellationHandler {
            do {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    lifecycle.scheduleSpawn(executable, continuation: continuation, schedule: schedule, spawn: spawn)
                }
            } catch {
                execution.stopReading()
                _ = await stdoutTask.value
                _ = await stderrTask.value
                throw error
            }

            let stdout = await stdoutTask.value
            let stderr = await stderrTask.value

            timeoutState.finish()

            // Both the exit callback and the bounded fallback resume returning.
            // Without this check a cancelled run would hand back a CommandResult whose
            // signal-derived non-zero exit is indistinguishable from a present binary
            // that ran and failed — collapsing two of the three failure channels the
            // ADR-0012 keeps separate. Cancellation must throw, not return.
            try Task.checkCancellation()

            if timeoutState.didTimeOut {
                throw CommandRunnerError.timedOut(executable, timeout)
            }

            guard !execution.stdoutReader.isTruncated, !execution.stderrReader.isTruncated,
                stdout.count <= Self.maxOutputBytes, stderr.count <= Self.maxOutputBytes
            else {
                throw CommandRunnerError.outputTruncated(executable, Self.maxOutputBytes)
            }

            return CommandResult(
                exitCode: execution.process.terminationStatus,
                stdout: UnicodeHygiene.repairedUTF8(stdout),
                stderr: UnicodeHygiene.repairedUTF8(stderr)
            )
        } onCancel: {
            // If spawn is still blocked, didSpawn() starts this escalation once
            // there is a child. Starting the grace before then could waste it on
            // no pid and leave a later TERM-ignoring child running forever.
            if cancellationState.cancel() {
                lifecycle.terminateAfterCancellation()
            }
        }
    }

    /// A minimal base environment plus the caller's keys. `PATH` is always
    /// present so the spawned CLI can resolve its own sub-tools; the
    /// caller's explicit keys (e.g. `CODEX_HOME`, an overriding `PATH`) win.
    private func resolvedEnvironment(_ callerEnv: [String: String]) -> [String: String] {
        var environment: [String: String] = ["PATH": defaultPath]
        for (key, value) in callerEnv {
            environment[key] = value
        }
        return environment
    }

    /// Resolve CLI-absent up front: a missing or non-executable target is the
    /// "Unsupported" signal, kept on a different channel from a binary that
    /// spawns and exits non-zero. Checking here also keeps the pipe-drain tasks
    /// from ever blocking on a child that never started.
    private func resolvedExecutableURL(executable: String, environment: [String: String]) throws -> URL {
        guard
            let url = Self.resolveExecutable(
                executable,
                searchPath: environment["PATH"] ?? "",
                homeDirectoryURL: homeDirectoryURL
            )
        else {
            throw CommandRunnerError.executableNotFound(executable)
        }
        return url
    }
}
