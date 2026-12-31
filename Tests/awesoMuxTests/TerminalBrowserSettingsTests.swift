import AwesoMuxConfig
import AwesoMuxCore
import Darwin
import Foundation
import Testing
import UnicodeHygiene
@testable import awesoMux

@MainActor
@Suite
struct TerminalBrowserSettingsTests {
    @Test("setup stays metadata-only and disabling revokes live connections")
    func metadataOnlyAndLiveDisable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("ran")
        let script = directory.appendingPathComponent("terminal-browser")
        try "#!/bin/sh\n/usr/bin/touch '\(marker.path)'\n".write(to: script, atomically: true, encoding: .utf8)
        try #require(chmod(script.path, 0o700) == 0)
        let config = directory.appendingPathComponent("config.toml")
        let settings = AppSettingsStore(fileStore: ConfigFileStore(configURL: config), legacySnapshotProvider: { nil })
        settings.bootstrap()
        let original = try Data(contentsOf: config)
        let model = TerminalBrowserSettingsModel(settings: settings, discoveryPaths: [script.path])

        let runtime = GhosttyRuntime()
        let store = SessionStore()
        model.attach(runtime: runtime, store: store)
        defer { model.stop() }
        await model.refresh()
        #expect(model.status == .detected)
        await model.chooseExecutable(script.path)
        await model.chooseExecutable(nil)
        #expect(model.path == script.path)
        try #require(chmod(script.path, 0o600) == 0)
        await model.enable()
        #expect(model.issue != nil)
        #expect(try Data(contentsOf: config) == original)
        #expect(!FileManager.default.fileExists(atPath: marker.path))

        try #require(chmod(script.path, 0o700) == 0)
        await model.enable()
        try #require(model.status == .enabled)
        let bridge = try #require(model.activeBridge)
        defer { withExtendedLifetime(bridge) {} }
        let socketPath = bridge.socketPath
        let hello = try Self.connect(socketPath)
        let before = await Task.detached { Self.hello(hello) }.value
        #expect(before.contains("\"result\""))

        let relaunched = TerminalBrowserSettingsModel(settings: settings, discoveryPaths: [])
        relaunched.attach(runtime: GhosttyRuntime(), store: store)
        #expect(relaunched.activeBridge != nil, "restored shells start before an async check could finish")
        relaunched.stop()

        let alreadyConnected = try Self.connect(socketPath)
        await model.disable()
        let after = await Task.detached { Self.hello(alreadyConnected) }.value
        #expect(after.isEmpty || after.contains("\"error\""))
        #expect(!FileManager.default.fileExists(atPath: socketPath))
        #expect(model.status == .disabled)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func setupOpenConsumesRequestAndRejectsClosedSource() throws {
        let store = SessionStore()
        let workspaceID = store.addSession()
        let paneID = try #require(store.session(id: workspaceID)?.activePaneID)
        let model = TerminalBrowserSettingsModel(settings: AppSettingsStore(), discoveryPaths: [])
        let first = TerminalBrowserSettingsModel.SetupRequest(
            workspaceID: workspaceID, paneID: paneID, selectionRevision: store.selectionRevision, reopening: false)
        model.setupRequest = first
        #expect(model.takeSetupRequest(id: first.id, store: store) == first)
        #expect(model.takeSetupRequest(id: first.id, store: store) == nil)

        let second = TerminalBrowserSettingsModel.SetupRequest(
            workspaceID: workspaceID, paneID: paneID, selectionRevision: store.selectionRevision, reopening: false)
        model.setupRequest = second
        #expect(model.takeSetupRequest(id: first.id, store: store) == nil)
        #expect(model.setupRequest == second)
        _ = store.closePane(id: paneID, in: workspaceID)
        #expect(model.takeSetupRequest(id: second.id, store: store) == nil)
        #expect(model.setupRequest == nil)
    }

    @Test(arguments: [
        ("http://localhost:8080/path?token=example", true),
        ("https://127.0.0.1", true),
        ("http://[::1]:8000", true),
        ("http://localhost.example.com", false),
        ("http://foo.localhost", false),
        ("http://0.0.0.0", false),
        ("ftp://localhost", false),
        ("https://user:pass@localhost", false),
    ])
    func localLinkRouting(value: String, eligible: Bool) throws {
        let url = try #require(URL(string: value))
        #expect(TerminalPRLinks.isLocalWebLink(url) == eligible)

        let local = TerminalPane(title: "Shell", workingDirectory: "/", executionPlan: .local)
        var connected = local
        connected.remoteHost = "example.com"
        var connecting = local
        connecting.pendingRemoteSSHTarget = "example.com"
        #expect(local.isLocalBrowserSource)
        #expect(!connected.isLocalBrowserSource)
        #expect(!connecting.isLocalBrowserSource)
        let target = try #require(RemoteTarget(user: "dev", host: "example.com"))
        var managed = local
        managed.executionPlan = .ssh(SSHExecution(target: target))
        #expect(!managed.isLocalBrowserSource)
    }

    @Test func exactBrowserDeviceMatch() throws {
        let device = try #require(TerminalBrowserBridge.terminalDevice("/dev/tty"))
        let match = #"{"key":"browser-a","tty":"/dev/tty","pid":123}"#
        let other = #"{"key":"browser-b","tty":null,"pid":456}"#
        let duplicate = #"{"key":"browser-c","tty":"/dev/tty","pid":789}"#
        for (entries, expected) in [([other, match], "browser-a"), ([other], nil), ([match, duplicate], nil)] {
            let listing = Data("{\"browsers\":[\(entries.joined(separator: ","))]}".utf8)
            #expect(TerminalBrowserBridge.browserKey(in: listing, on: device) == expected)
        }
    }

    private nonisolated static func connect(_ path: String) throws -> Int32 {
        let socketDescriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(socketDescriptor >= 0)
        var connected = false
        defer { if !connected { close(socketDescriptor) } }

        var noSignal: Int32 = 1
        var timeout = timeval(tv_sec: 4, tv_usec: 0)
        try #require(setsockopt(socketDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0)
        try #require(setsockopt(socketDescriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = path.utf8CString
        try #require(bytes.count <= MemoryLayout.size(ofValue: address.sun_path))
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            bytes.withUnsafeBytes { destination.copyBytes(from: $0) }
        }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(socketDescriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(result == 0)
        connected = true
        return socketDescriptor
    }

    private nonisolated static func hello(_ socketDescriptor: Int32) -> String {
        defer { close(socketDescriptor) }
        let frame =
            Data(
                """
                {"id":"hello","method":"hello","params":{"protocol":1},"caller":{"pid":\(getpid()),"cwd":"/tmp"}}
                """.utf8) + Data([10])
        let sent = frame.withUnsafeBytes { send(socketDescriptor, $0.baseAddress, $0.count, 0) }
        guard sent == frame.count else { return "" }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 256)
        while !data.contains(10) {
            let count = buffer.withUnsafeMutableBytes { recv(socketDescriptor, $0.baseAddress, $0.count, 0) }
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return UnicodeHygiene.repairedUTF8(data)
    }
}
