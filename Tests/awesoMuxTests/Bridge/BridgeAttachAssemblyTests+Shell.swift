import AwesoMuxTestSupport
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Foundation
import Testing
@testable import awesoMux

extension BridgeAttachAssemblyTests {
    struct StatDialect {
        let name: String
        let script: String
    }

    static let statDialects = [
        StatDialect(
            name: "GNU",
            script: """
                #!/bin/sh
                [ "$1" = "-c" ] || { echo "stat: invalid option" >&2; exit 1; }
                case "$2" in
                %u) printf '%s\\n' "$FAKE_STAT_OWNER" ;;
                %a) printf '%s\\n' "$FAKE_STAT_MODE" ;;
                *) exit 1 ;;
                esac
                """
        ),
        StatDialect(
            name: "BSD",
            script: """
                #!/bin/sh
                [ "$1" = "-f" ] || { echo "stat: illegal option" >&2; exit 1; }
                case "$2" in
                %u) printf '%s\\n' "$FAKE_STAT_OWNER" ;;
                %Lp) printf '%s\\n' "$FAKE_STAT_MODE" ;;
                *) exit 1 ;;
                esac
                """
        ),
    ]

    /// Runs the real remote script with `stat` shimmed to one dialect, and
    /// reports whether the state file actually landed.
    static func publishesUnderStatGate(
        dialect: StatDialect,
        owner: String,
        mode: String
    ) throws -> Bool {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("awesomux-stat-gate-\(UUID().uuidString)", isDirectory: true)
        let bridgeDirectory = root.appendingPathComponent("bridge", isDirectory: true)
        let shimDirectory = root.appendingPathComponent("bin", isDirectory: true)
        try fileManager.createDirectory(
            at: bridgeDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try fileManager.createDirectory(at: shimDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: root) }

        let shim = shimDirectory.appendingPathComponent("stat")
        try Data(dialect.script.utf8).write(to: shim)
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shim.path)

        let stateURL = bridgeDirectory.appendingPathComponent("abc123-bridge.json")
        let channel = BridgeChannel(
            token: "stat-gate-token",
            gen: 1,
            localSocketPath: "/tmp/local.sock",
            remoteSocketPath: "/tmp/awesomux-bridge-statgate.sock",
            stateFilePath: stateURL.path,
            session: Self.sessionID
        )
        guard
            let write = AmxBackend.bridgeStateFileWriteCommand(
                controlPath: "/tmp/ctl/%C", remote: Self.remote, channel: channel
            ),
            let remoteScript = AmxBackend.bridgeStateFileWriteRemoteScript(channel: channel)
        else {
            throw ShellRaceError.failed(-1)
        }
        let process = try startShell(
            remoteScript,
            stdin: write.stdinData,
            environment: [
                "PATH": shimDirectory.path + ":/usr/bin:/bin",
                "FAKE_STAT_OWNER": owner,
                "FAKE_STAT_MODE": mode,
            ]
        )
        try process.waitUntilExitEventually()
        return process.terminationStatus == 0 && fileManager.fileExists(atPath: stateURL.path)
    }

    static func runShell(_ script: String, stdin: Data? = nil) async throws {
        let process = try startShell(script, stdin: stdin)
        try await process.waitUntilExitEventually()
        guard process.terminationStatus == 0 else {
            throw ShellRaceError.failed(process.terminationStatus)
        }
    }

    static func startShell(
        _ script: String,
        stdin: Data? = nil,
        environment: [String: String]? = nil,
        completion: EventRecorder<Void>? = nil,
    ) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        if let environment {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        }
        if let completion {
            process.terminationHandler = { _ in
                Task { await completion.record(()) }
            }
        }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        if let stdin {
            let pipe = Pipe()
            process.standardInput = pipe
            try process.run()
            try pipe.fileHandleForWriting.write(contentsOf: stdin)
            try pipe.fileHandleForWriting.close()
        } else {
            process.standardInput = FileHandle.nullDevice
            try process.run()
        }
        return process
    }

    static func waitForFile(_ url: URL) async -> Bool {
        for _ in 0..<200 {
            if FileManager.default.fileExists(atPath: url.path) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return FileManager.default.fileExists(atPath: url.path)
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

}

private enum ShellRaceError: Error {
    case failed(Int32)
}
