import AwesoMuxTestSupport
import Darwin
import Foundation
import Testing
@testable import awesoMux

@Suite("ProcessCommandRunner")
struct ProcessCommandRunnerTests {

    @Test(arguments: [false, true])
    func missingExecutablePreservesRequestedName(bare: Bool) async throws {
        let runner = ProcessCommandRunner(defaultPath: "/no/such/path")
        let missing = bare ? "missing-tool-\(UUID().uuidString)" : "/no/such/binary-\(UUID().uuidString)"
        await #expect(throws: CommandRunnerError.executableNotFound(missing)) {
            try await runner.run(executable: missing, args: [], env: [:], cwd: nil)
        }
    }

    @Test("cancellation while spawn is queued never launches the command")
    func cancellationWhileSpawnIsQueuedDoesNotSpawn() async throws {
        let scheduleGate = ScheduledOperationGate()
        let spawnObservation = SpawnObservation()
        let runner = ProcessCommandRunner(
            schedule: { scheduleGate.schedule($0) },
            spawn: { process in
                spawnObservation.record()
                try process.run()
            }
        )
        let run = Task.detached {
            try await runner.run(executable: "/usr/bin/true", args: [], env: [:], cwd: nil)
        }

        #expect(await waitUntil { scheduleGate.hasOperation })
        run.cancel()
        scheduleGate.run()

        await #expect(throws: CancellationError.self) {
            _ = try await run.value
        }
        #expect(!spawnObservation.wasInvoked)
    }

    enum InterruptedChildCase: String, CaseIterable {
        case timeoutTerminatesChild
        case cancellationThrowsRatherThanReturning
    }

    @Test(arguments: InterruptedChildCase.allCases)
    func interruptedChild(_ scenario: InterruptedChildCase) async throws {
        let cancel = scenario == .cancellationThrowsRatherThanReturning
        let timeout: Duration = cancel ? .seconds(60) : .seconds(1)
        let delays = ProcessDelayGate()
        defer { delays.advanceOneCycle() }
        let ready = Self.temporaryReadyFile()
        defer { try? FileManager.default.removeItem(at: ready) }
        let completed = EventRecorder<Void>()
        let spawnObservation = SpawnObservation()
        defer { spawnObservation.forceKill() }
        let runner = ProcessCommandRunner(
            timeout: timeout,
            delay: { duration in try await delays.wait(for: duration) },
            spawn: { process in try spawnObservation.run(process) }
        )
        let run = Task.detached {
            do {
                let result = try await runner.run(
                    executable: "/bin/sh",
                    args: Self.termIgnoringSleepArguments(ready: ready),
                    env: [:],
                    cwd: nil
                )
                await completed.record(())
                return result
            } catch {
                await completed.record(())
                throw error
            }
        }

        await delays.waitForRequestCount(1)
        #expect(await Self.waitForFile(ready))
        if cancel { run.cancel() } else { delays.advanceOneCycle() }
        await delays.waitForRequestCount(2)
        #expect(delays.requestedDurations == [timeout, .seconds(1)])
        #expect(await completed.values.isEmpty)

        delays.advanceOneCycle()
        let didComplete = await completed.waitForCount(1, deadline: .seconds(10))
        if !didComplete { spawnObservation.forceKill() }
        #expect(didComplete, "SIGKILL escalation did not finish the child")
        if cancel {
            await #expect(throws: CancellationError.self) { _ = try await run.value }
        } else {
            await #expect(throws: CommandRunnerError.timedOut("/bin/sh", timeout)) { _ = try await run.value }
        }
    }

    @Test("inherited pipe writers remain bounded after parent exit", arguments: [false, true], [false, true])
    func inheritedWritersAreBounded(stderr: Bool, cancel: Bool) async throws {
        let fixture = try InheritedWriterFixture()
        defer { fixture.cleanup() }
        let observation = SpawnObservation()
        let delays = ProcessDelayGate()
        defer { delays.advanceOneCycle() }
        let completed = EventRecorder<Void>()
        let runner = inheritedWriterRunner(fixture, delays: delays, observation: observation)
        let run = Task.detached {
            let result: Result<CommandResult, Error>
            do {
                result = .success(
                    try await runner.run(
                        executable: "/bin/sh",
                        args: fixture.arguments(stderr: stderr),
                        env: [:], cwd: nil
                    ))
            } catch {
                result = .failure(error)
            }
            await completed.record(())
            return result
        }
        // Independent of Swift task cancellation and the injected clock: a
        // broken runner cannot keep this fixture's pipe writer alive forever.
        let watchdog = DispatchWorkItem { fixture.cleanup() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: watchdog)
        defer { watchdog.cancel() }

        let exited = await waitUntilEventually { observation.hasExited }
        #expect(exited)
        guard exited else { return }
        #expect(await Self.waitForFile(fixture.readyFile))
        #expect(await completed.values.isEmpty)
        #expect(fixture.writerIsAlive)
        if cancel {
            run.cancel()
        } else {
            #expect(await waitUntil { !delays.requestedDurations.isEmpty })
            delays.advanceOneCycle()
        }
        let finished = await completed.waitForCount(1, deadline: .seconds(2))
        #expect(finished, "run must finish while the inherited writer is still alive")
        #expect(fixture.writerIsAlive)
        guard finished else { return }
        let result = await run.value
        if cancel {
            #expect(throws: CancellationError.self) { try result.get() }
        } else {
            #expect(throws: CommandRunnerError.timedOut("/bin/sh", .seconds(60))) { try result.get() }
        }
        fixture.cleanup()
        fixture.cleanup()
        #expect(await Self.waitForFile(fixture.exitedFile), "fixture cleanup must release its inherited writer through EOF")
    }

    private func inheritedWriterRunner(_ fixture: InheritedWriterFixture, delays: ProcessDelayGate, observation: SpawnObservation)
        -> ProcessCommandRunner
    {
        ProcessCommandRunner(
            timeout: .seconds(60),
            delay: { try await delays.wait(for: $0) },
            spawn: { process in
                fixture.attach(to: process)
                try observation.run(process)
            }
        )
    }

}

extension ProcessCommandRunnerTests {
    @Test("withheld exit notification preserves a drained command's output and status", arguments: [0, 7])
    func withheldExitNotificationPreservesSuccess(exitCode: Int32) async throws {
        let notification = WithheldTerminationNotification()
        let delays = ProcessDelayGate()
        defer {
            notification.deliver()
            delays.advanceOneCycle()
        }
        let drained = EventRecorder<Void>()
        let completed = EventRecorder<Result<CommandResult, Error>>()
        let runner = ProcessCommandRunner(
            timeout: .seconds(1),
            delay: { try await delays.wait(for: $0) },
            spawn: { try notification.spawn($0) },
            readOutput: { reader in
                let output = await reader.readToEnd()
                await drained.record(())
                return output
            }
        )
        let run = Task.detached {
            do {
                let result = try await runner.run(
                    executable: "/bin/sh",
                    args: ["-c", "printf output; printf error >&2; exit \(exitCode)"],
                    env: [:], cwd: nil
                )
                await completed.record(.success(result))
            } catch {
                await completed.record(.failure(error))
            }
        }

        #expect(await waitUntilEventually { notification.hasExited })
        #expect(await drained.waitForCount(2, deadline: .seconds(10)))
        #expect(await waitUntil { !delays.requestedDurations.isEmpty })
        #expect(delays.requestedDurations == [.seconds(1)])
        #expect(await completed.values.isEmpty)
        delays.advanceOneCycle()
        #expect(
            await completed.waitForCount(1, deadline: .seconds(5)),
            "the deadline must release a drained command without its callback"
        )

        // Failure cleanup releases the real callback and joins the task.
        notification.deliver()
        delays.advanceOneCycle()
        await run.value
        let result = try #require(await completed.values.first).get()
        #expect(result.exitCode == exitCode)
        #expect(result.stdout == "output")
        #expect(result.stderr == "error")
    }

    @Test("output arriving after parent exit is collected before the deadline")
    func collectsLateOutput() async throws {
        let runner = ProcessCommandRunner(timeout: .seconds(10))
        let result = try await runner.run(
            executable: "/bin/sh",
            args: ["-c", "( /bin/sleep 0.1; printf late-out; printf late-err >&2 ) & printf early; exit 0"],
            env: [:], cwd: nil
        )
        #expect(result.exitCode == 0)
        #expect(result.stdout == "earlylate-out")
        #expect(result.stderr == "late-err")
    }

    @Test("both streams retain complete output larger than pipe capacity")
    func completeLargeOutput() async throws {
        let runner = ProcessCommandRunner(timeout: .seconds(10))
        let result = try await runner.run(
            executable: "/bin/sh",
            args: ["-c", "i=0; while [ $i -lt 20000 ]; do printf 'stdout line\\n'; printf 'stderr line\\n' >&2; i=$((i+1)); done"],
            env: [:], cwd: nil
        )
        #expect(result.exitCode == 0)
        #expect(result.stdout == String(repeating: "stdout line\n", count: 20000))
        #expect(result.stderr == String(repeating: "stderr line\n", count: 20000))
    }

    enum ExecutableResolutionCase: String, CaseIterable {
        case resolveExecutableFindsBareNameOnPath
        case resolveExecutableMissesBareNameOffPath
        case resolveExecutableExpandsTildeSearchPath
    }

    @Test(arguments: ExecutableResolutionCase.allCases)
    func executableResolution(_ scenario: ExecutableResolutionCase) throws {
        switch scenario {
        case .resolveExecutableFindsBareNameOnPath:
            let directory = FileManager.default.temporaryDirectory
                .appending(path: "awesomux-resolve-\(UUID().uuidString)", directoryHint: .isDirectory)
            defer { try? FileManager.default.removeItem(at: directory) }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let executable = directory.appending(path: "codex")
            try Self.writeExecutable(at: executable, body: "#!/bin/sh\n")

            let resolved = ProcessCommandRunner.resolveExecutable(
                "codex",
                searchPath: directory.path,
                homeDirectoryURL: FileManager.default.homeDirectoryForCurrentUser
            )
            #expect(resolved?.path == executable.path)
        case .resolveExecutableMissesBareNameOffPath:
            let resolved = ProcessCommandRunner.resolveExecutable(
                "codex-\(UUID().uuidString)",
                searchPath: "/no/such/path",
                homeDirectoryURL: FileManager.default.homeDirectoryForCurrentUser
            )
            #expect(resolved == nil)
        case .resolveExecutableExpandsTildeSearchPath:
            let home = FileManager.default.temporaryDirectory
                .appending(path: "awesomux-resolve-home-\(UUID().uuidString)", directoryHint: .isDirectory)
            defer { try? FileManager.default.removeItem(at: home) }
            let localBin = home.appending(path: ".local/bin", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: localBin, withIntermediateDirectories: true)
            let executable = localBin.appending(path: "codex")
            try Self.writeExecutable(at: executable, body: "#!/bin/sh\n")

            let resolved = ProcessCommandRunner.resolveExecutable(
                "codex",
                searchPath: "~/.local/bin",
                homeDirectoryURL: home
            )
            #expect(resolved?.path == executable.path)
        }
    }

    private static func writeExecutable(at url: URL, body: String) throws {
        _ = FileManager.default.createFile(atPath: url.path, contents: Data(body.utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private static func temporaryReadyFile() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "awesomux-command-ready-\(UUID().uuidString)")
    }

    private static func termIgnoringSleepArguments(ready: URL) -> [String] {
        // trap '' TERM sets SIG_IGN, which survives exec and forces SIGKILL escalation.
        ["-c", "trap '' TERM; : > \"$1\"; exec /bin/sleep 300", "sh", ready.path]
    }

    private static func waitForFile(_ url: URL) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        while clock.now < deadline {
            if FileManager.default.fileExists(atPath: url.path) { return true }
            try? await clock.sleep(for: .milliseconds(20))
        }
        return FileManager.default.fileExists(atPath: url.path)
    }
}
