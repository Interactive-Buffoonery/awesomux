import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxTestSupport
import Darwin
import Foundation
import Testing
@testable import awesoMux

extension RemoteHandoffTests {
    @Test("transfer streams source bytes on stdin without exposing the source path")
    func transferStreamsSourceBytes() async throws {
        let directory = try TemporaryDirectory(prefix: "handoff-transfer")
        let sourceURL = directory.url.appendingPathComponent("private-notes.md")
        let capturedInput = directory.url.appendingPathComponent("captured-input")
        let capturedArguments = directory.url.appendingPathComponent("captured-arguments")
        let payload = Data("secret contents".utf8)
        try payload.write(to: sourceURL)
        let source = try await RemoteHandoff.prepare(.markdown(sourceURL))
        let executable = try shellScript(
            in: directory,
            body: """
                cat > \(shellQuote(capturedInput.path))
                printf '%s\\n' "$@" > \(shellQuote(capturedArguments.path))
                printf '%s' '{"path":"/home/me/.awesomux/handoffs/session-1/notes.md","bytes":15}'
                """
        )
        let remote = try #require(RemoteTarget(parsing: "me@example"))
        let sessionID = try #require(TerminalSessionID(rawValue: "session-1"))

        let receipt = try await RemoteHandoff.transfer(
            source: source,
            remote: remote,
            controlPath: "/tmp/control/%C",
            helperPath: "/home/me/.awesomux/bin/awesomux-bridge-helper",
            sessionID: sessionID,
            executableURL: executable,
            timeout: realSpawnTimeout
        )

        #expect(try Data(contentsOf: capturedInput) == payload)
        #expect(!(try String(contentsOf: capturedArguments, encoding: .utf8)).contains(sourceURL.path))
        #expect(
            RemoteHandoff.validatedReceiptPath(
                receipt,
                remoteHome: "/home/me",
                sessionID: sessionID,
                expectedBytes: payload.count
            ) != nil)
    }

    @Test(
        "transfer rejects nonzero exit and oversized stdout",
        arguments: [
            "cat >/dev/null; exit 7",
            "cat >/dev/null; head -c 5000 /dev/zero",
        ])
    func transferRejectsProcessFailures(body: String) async throws {
        let harness = try await transferHarness(scriptBody: body)
        await #expect(throws: RemoteHandoff.Failure.transferFailed) {
            try await RemoteHandoff.transfer(
                source: harness.source,
                remote: harness.remote,
                controlPath: "/tmp/control/%C",
                helperPath: "/remote/helper",
                sessionID: harness.sessionID,
                executableURL: harness.executable,
                timeout: realSpawnTimeout
            )
        }
    }

    @Test("transfer enforces its whole-operation timeout")
    func transferTimesOut() async throws {
        let harness = try await transferHarness(scriptBody: "exec sleep 5")
        await #expect(throws: RemoteHandoff.Failure.transferFailed) {
            try await RemoteHandoff.transfer(
                source: harness.source,
                remote: harness.remote,
                controlPath: "/tmp/control/%C",
                helperPath: "/remote/helper",
                sessionID: harness.sessionID,
                executableURL: harness.executable,
                timeout: .milliseconds(50)
            )
        }
    }

    @Test("transfer terminates on task cancellation")
    func transferCancellation() async throws {
        // Handshake on a started-marker instead of a blind fixed sleep: under
        // full-suite contention a fixed delay can fire before the child has
        // spawned, so cancellation would race the launch instead of a running
        // transfer.
        let directory = try TemporaryDirectory(prefix: "handoff-cancel")
        // TemporaryDirectory deletes its contents (the fake-ssh script) on deinit;
        // keep it alive until the spawned child has been torn down below.
        defer { withExtendedLifetime(directory) {} }
        let startedMarker = directory.url.appendingPathComponent("started")
        let harness = try await transferHarness(
            directory: directory,
            scriptBody: "touch \(shellQuote(startedMarker.path)); exec sleep 5"
        )
        let transfer = Task {
            try await RemoteHandoff.transfer(
                source: harness.source,
                remote: harness.remote,
                controlPath: "/tmp/control/%C",
                helperPath: "/remote/helper",
                sessionID: harness.sessionID,
                executableURL: harness.executable,
                timeout: realSpawnTimeout
            )
        }
        // Gate on the child having spawned (marker touched) before cancelling, so
        // cancellation targets a running transfer rather than racing the launch.
        let started = await waitUntilEventually {
            FileManager.default.fileExists(atPath: startedMarker.path)
        }
        #expect(started, "child did not signal start before cancellation")
        transfer.cancel()
        // Await the task on every path: cancellation is cooperative and does not
        // wait, so draining it here terminates the child before the defer releases
        // the temp directory holding its script.
        await #expect(throws: CancellationError.self) {
            try await transfer.value
        }
    }

    func pasteboard(urls: [URL], text: String? = nil) -> NSPasteboard {
        let pasteboard = NSPasteboard(name: .init("handoff-\(UUID())"))
        pasteboard.clearContents()
        pasteboard.writeObjects(urls.map { $0 as NSURL })
        if let text { pasteboard.setString(text, forType: .string) }
        return pasteboard
    }

    func receipt(
        path: String,
        bytes: Int,
        sessionID: TerminalSessionID
    ) -> String? {
        let data = try? JSONSerialization.data(withJSONObject: ["path": path, "bytes": bytes])
        return data.flatMap {
            RemoteHandoff.validatedReceiptPath(
                $0, remoteHome: "/home/me", sessionID: sessionID, expectedBytes: 3
            )
        }
    }

    private struct TransferHarness {
        let directory: TemporaryDirectory
        let source: RemoteHandoff.PreparedSource
        let executable: URL
        let remote: RemoteTarget
        let sessionID: TerminalSessionID
    }

    private func transferHarness(
        directory: TemporaryDirectory? = nil,
        scriptBody: String
    ) async throws -> TransferHarness {
        let directory = try directory ?? TemporaryDirectory(prefix: "handoff-transfer")
        let sourceURL = directory.url.appendingPathComponent("notes.md")
        try Data("abc".utf8).write(to: sourceURL)
        return TransferHarness(
            directory: directory,
            source: try await RemoteHandoff.prepare(.markdown(sourceURL)),
            executable: try shellScript(in: directory, body: scriptBody),
            remote: try #require(RemoteTarget(parsing: "me@example")),
            sessionID: try #require(TerminalSessionID(rawValue: "session-1"))
        )
    }

    @Test("transfer uses an immutable snapshot when the source inode changes in place")
    func transferSnapshotsSourceBytes() async throws {
        let directory = try TemporaryDirectory(prefix: "handoff-transfer-snapshot")
        let sourceURL = directory.url.appendingPathComponent("private-notes.md")
        let capturedInput = directory.url.appendingPathComponent("captured-input")
        let startedMarker = directory.url.appendingPathComponent("started")
        let original = Data(repeating: 0x41, count: 256 * 1024)
        let replacement = Data(repeating: 0x42, count: original.count)
        try original.write(to: sourceURL)
        let source = try await RemoteHandoff.prepare(.markdown(sourceURL))
        let executable = try shellScript(
            in: directory,
            body: """
                touch \(shellQuote(startedMarker.path))
                sleep 0.2
                cat > \(shellQuote(capturedInput.path))
                printf '%s' '{"path":"/home/me/.awesomux/handoffs/session-1/notes.md","bytes":\(original.count)}'
                """
        )
        let remote = try #require(RemoteTarget(parsing: "me@example"))
        let sessionID = try #require(TerminalSessionID(rawValue: "session-1"))

        let transfer = Task {
            try await RemoteHandoff.transfer(
                source: source,
                remote: remote,
                controlPath: "/tmp/control/%C",
                helperPath: "/home/me/.awesomux/bin/awesomux-bridge-helper",
                sessionID: sessionID,
                executableURL: executable,
                timeout: realSpawnTimeout
            )
        }
        defer { transfer.cancel() }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: startedMarker.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(FileManager.default.fileExists(atPath: startedMarker.path))

        let handle = try FileHandle(forWritingTo: sourceURL)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: replacement)
        try handle.synchronize()
        try handle.close()

        _ = try await transfer.value
        #expect(try Data(contentsOf: capturedInput) == original)
    }

    private func shellScript(in directory: TemporaryDirectory, body: String) throws -> URL {
        let url = directory.url.appendingPathComponent("fake-ssh.sh")
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        guard chmod(url.path, 0o700) == 0 else { throw CocoaError(.fileWriteUnknown) }
        return url
    }

    private func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
