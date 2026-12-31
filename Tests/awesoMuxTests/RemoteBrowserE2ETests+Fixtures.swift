import AppKit
import AwesoMuxBridgeHelperSupport
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxTestSupport
import DesignSystem
import Foundation
import SwiftUI
import Testing
@testable import awesoMux

enum BrowserE2EError: Error {
    case forwardFailed(String)
    case promptDidNotDismiss
    case promptMissing
    case receiverFailed
    case screenshotFailed
}

@MainActor
final class BrowserE2ESink {
    var supervisor: BridgeConnectionSupervisor?
    var coordinator: RemoteBrowserCoordinator?
    var cancelAfterNextConnectionCheck = false
    var ignoreNextRequest = false

    func configure(supervisor: BridgeConnectionSupervisor, coordinator: RemoteBrowserCoordinator) {
        self.supervisor = supervisor
        self.coordinator = coordinator
    }

    func receive(_ envelope: BridgeEnvelope, generation: BridgeConnectionActor.Generation) {
        if ignoreNextRequest {
            ignoreNextRequest = false
            return
        }
        coordinator?.receive(envelope, generation: generation)
    }

    func connectionLost(_ generation: BridgeConnectionActor.Generation) {
        coordinator?.connectionLost(generation)
    }

    func isActive(_ generation: BridgeConnectionActor.Generation) async -> Bool {
        let active = await supervisor?.isBrowserGenerationActive(generation) ?? false
        if cancelAfterNextConnectionCheck {
            cancelAfterNextConnectionCheck = false
            coordinator?.teardown()
        }
        return active
    }

    func reply(_ envelope: BridgeEnvelope, generation: BridgeConnectionActor.Generation) async {
        _ = await supervisor?.sendBrowserResult(envelope: envelope, generation: generation)
    }
}

final class BrowserSSHFixture: @unchecked Sendable {
    struct Result: Sendable {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    let sshConfig: String
    let helper: String
    let artifact: URL
    let destination = "awesomux-browser-e2e"
    let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    let session = UUID().uuidString.lowercased()
    let remoteSocket: String
    let stateFile: URL
    let statusFixture: URL
    var localSocket = ""
    private var forward: Process?
    private var forwardOutput: FileHandle?
    private let resultLogLock = NSLock()

    init(sshConfig: String, helper: String, artifact: URL) throws {
        self.sshConfig = sshConfig
        self.helper = helper
        self.artifact = artifact
        let suffix = String(UUID().uuidString.lowercased().prefix(8))
        remoteSocket = "/tmp/amx-browser-\(suffix).sock"
        let stateDirectory = URL(fileURLWithPath: "/tmp/amx-browser-\(suffix)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: stateDirectory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        stateFile = stateDirectory.appending(path: "state.json")
        statusFixture = stateDirectory.appending(path: "status.jsonl")
    }

    deinit { stop() }

    func startForward() throws {
        guard !localSocket.isEmpty else { return }
        try? FileManager.default.removeItem(atPath: remoteSocket)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = [
            "-F", sshConfig, "-N", "-T", "-o", "ExitOnForwardFailure=yes",
            "-R", "\(remoteSocket):\(localSocket)", destination,
        ]
        let logURL = artifact.appending(path: "ssh-forward.log")
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: logURL)
        try handle.seekToEnd()
        process.standardOutput = handle
        process.standardError = handle
        try process.run()
        forward = process
        forwardOutput = handle
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: remoteSocket), process.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        guard process.isRunning, FileManager.default.fileExists(atPath: remoteSocket) else {
            throw BrowserE2EError.forwardFailed("reverse Unix socket did not appear")
        }
        try writeState()
    }

    func restartForward() throws {
        stopForward()
        try startForward()
    }

    func stopForward() {
        if let forward, forward.isRunning { forward.terminate() }
        if let forward { try? forward.waitUntilExitEventually(deadline: .seconds(5)) }
        forward = nil
        try? forwardOutput?.close()
        forwardOutput = nil
        try? FileManager.default.removeItem(atPath: remoteSocket)
    }

    func stop() {
        stopForward()
        try? FileManager.default.removeItem(at: stateFile.deletingLastPathComponent())
    }

    func runBrowserTask(url: String, timeout: Int) -> Task<Result, Error> {
        Task.detached {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(15))
            while true {
                let result = try self.runRemote(["browser-open", url, "--timeout", String(timeout)])
                guard result.status == 1, result.stderr.contains("browser open rate-limited"), clock.now < deadline else {
                    return result
                }
                try await clock.sleep(for: .milliseconds(100))
            }
        }
    }

    func runBrowser(url: String, timeout: Int) async throws -> Result {
        try await runBrowserTask(url: url, timeout: timeout).value
    }

    func writeStatusFixture() throws {
        try "{\"type\":\"agent-status\",\"source\":\"codex\",\"execution\":\"thinking\",\"eventID\":\"browser-e2e-status\"}\n"
            .write(to: statusFixture, atomically: true, encoding: .utf8)
    }

    func runStatusFixture() async throws -> Result {
        try await Task.detached { try self.runRemote(["--emit", self.statusFixture.path]) }.value
    }

    private func writeState() throws {
        let state = BridgeStateFile(proto: "awesomux-bridge-v1", gen: 1, socket: remoteSocket, token: token)
        try JSONEncoder().encode(state).write(to: stateFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateFile.path)
    }

    private func runRemote(_ helperArguments: [String]) throws -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        let remoteCommand =
            ([
                "env",
                "AWESOMUX_BRIDGE_STATE=\(stateFile.path)",
                "AWESOMUX_BRIDGE_SESSION=\(session)", helper,
            ] + helperArguments).map(Self.shellQuote).joined(separator: " ")
        process.arguments = ["-F", sshConfig, destination, remoteCommand]
        let capture = try captureOutput(of: process, deadline: .seconds(40))
        let result = Result(status: process.terminationStatus, stdout: capture.stdout, stderr: capture.stderr)
        resultLogLock.lock()
        defer { resultLogLock.unlock() }
        let line =
            "args=\(helperArguments) status=\(result.status) stdout=\(result.stdout.debugDescription) stderr=\(result.stderr.debugDescription)\n"
        let log = artifact.appending(path: "helper-results.log")
        if !FileManager.default.fileExists(atPath: log.path) {
            FileManager.default.createFile(atPath: log.path, contents: nil)
        }
        if let handle = try? FileHandle(forWritingTo: log) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
            try? handle.close()
        }
        return result
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}

final class BrowserHitReceiver: @unchecked Sendable {
    private let process: Process
    private let portFile: URL
    private let hitFile: URL
    private let logHandle: FileHandle
    private(set) var resolvedPort = 0

    init(artifact: URL) throws {
        portFile = artifact.appending(path: "browser-receiver-port")
        hitFile = artifact.appending(path: "browser-hit.txt")
        try? FileManager.default.removeItem(at: portFile)
        try? FileManager.default.removeItem(at: hitFile)
        let log = artifact.appending(path: "browser-receiver.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        logHandle = try FileHandle(forWritingTo: log)
        process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [
            "-u", "-c",
            """
            import http.server, pathlib, sys
            port_file, hit_file = map(pathlib.Path, sys.argv[1:3])
            class Handler(http.server.BaseHTTPRequestHandler):
                def do_GET(self):
                    with hit_file.open('a') as hits:
                        hits.write(self.path + '\\n')
                    self.send_response(200); self.end_headers(); self.wfile.write(b'awesoMux browser E2E')
                def log_message(self, fmt, *args):
                    print(fmt % args, flush=True)
            server = http.server.HTTPServer(('127.0.0.1', 0), Handler)
            port_file.write_text(str(server.server_port))
            server.serve_forever()
            """,
            portFile.path, hitFile.path,
        ]
        process.standardOutput = logHandle
        process.standardError = logHandle
        try process.run()
    }

    deinit { stop() }

    func port() async throws -> Int {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            if let text = try? String(contentsOf: portFile, encoding: .utf8), let port = Int(text) {
                resolvedPort = port
                return port
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        throw BrowserE2EError.receiverFailed
    }

    func waitForHit(expected: String) async throws -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while ContinuousClock.now < deadline {
            if let hits = try? String(contentsOf: hitFile, encoding: .utf8),
                hits.split(separator: "\n").contains(Substring(expected))
            {
                return true
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    func stop() {
        if process.isRunning { process.terminate() }
        try? process.waitUntilExitEventually(deadline: .seconds(5))
        try? logHandle.close()
    }
}
