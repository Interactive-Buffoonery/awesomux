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

@Suite("Remote browser real SSH E2E", .serialized)
struct RemoteBrowserE2ETests {
    @Test(
        .enabled(
            if: ProcessInfo.processInfo.environment["AWESOMUX_BROWSER_E2E"] == "1",
            "Set AWESOMUX_BROWSER_E2E=1 and the documented fixture paths to run the real SSH E2E."
        )
    )
    @MainActor
    func realHelperSSHBridgeAndPromptJourney() async throws {
        let environment = ProcessInfo.processInfo.environment
        let sshConfig = try #require(environment["AWESOMUX_BROWSER_E2E_SSH_CONFIG"])
        let helper = try #require(environment["AWESOMUX_BROWSER_E2E_HELPER"])
        let artifactPath = try #require(environment["AWESOMUX_BROWSER_E2E_ARTIFACT_DIR"])
        let artifact = URL(fileURLWithPath: artifactPath, isDirectory: true)
        try FileManager.default.createDirectory(at: artifact, withIntermediateDirectories: true)

        let fixture = try BrowserSSHFixture(sshConfig: sshConfig, helper: helper, artifact: artifact)
        defer { fixture.stop() }

        let frames = EventRecorder<BridgeEnvelope>()
        let sink = BrowserE2ESink()
        let supervisor = try makeSupervisor(fixture: fixture, frames: frames, sink: sink)
        try await runBrowserPrompts(fixture: fixture, frames: frames, sink: sink, supervisor: supervisor)
    }

    @MainActor
    private func makeSupervisor(
        fixture: BrowserSSHFixture, frames: EventRecorder<BridgeEnvelope>, sink: BrowserE2ESink
    ) throws -> BridgeConnectionSupervisor {
        let actor = try BridgeConnectionActor(
            expectedToken: fixture.token,
            expectedSession: fixture.session,
            socketName: "browser-e2e.sock"
        )
        fixture.localSocket = actor.socketPath
        try fixture.restartForward()

        return BridgeConnectionSupervisor(
            connectionActor: actor,
            expectedToken: fixture.token,
            expectedSession: fixture.session,
            frameSink: { envelope, _ in await frames.record(envelope) },
            connectionLostSink: { _ in },
            browserRequestSink: { envelope, generation in
                await sink.receive(envelope, generation: generation)
            },
            browserConnectionLostSink: { generation in
                await sink.connectionLost(generation)
            }
        )
    }

    @MainActor
    private func runBrowserPrompts(
        fixture: BrowserSSHFixture, frames: EventRecorder<BridgeEnvelope>, sink: BrowserE2ESink, supervisor: BridgeConnectionSupervisor
    ) async throws {
        let artifact = fixture.artifact
        let settings = AppSettingsStore(
            fileStore: ConfigFileStore(configURL: artifact.appending(path: "config.toml")),
            legacySnapshotProvider: { nil }
        )
        // SwiftUI creates its accessibility tree on demand, as in the agent disclosure fixture.
        let app = NSApplication.shared
        let enhancedUI = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let wasEnhanced = app.accessibilityAttributeValue(enhancedUI) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhancedUI)
        defer { app.accessibilitySetValue(wasEnhanced, forAttribute: enhancedUI) }
        let window = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 720, height: 460),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.title = "awesoMux remote browser E2E"
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let coordinator = RemoteBrowserCoordinator(
            token: fixture.token,
            session: fixture.session,
            settings: settings,
            pasteboard: pasteboard,
            destination: { fixture.destination },
            window: { window },
            isConnected: { generation in await sink.isActive(generation) },
            reply: { envelope, generation in await sink.reply(envelope, generation: generation) }
        )
        sink.configure(supervisor: supervisor, coordinator: coordinator)
        await supervisor.start()
        defer { Task { await supervisor.shutdown() } }

        let context = PromptContext(
            fixture: fixture, frames: frames, sink: sink, settings: settings, window: window, pasteboard: pasteboard)
        try await checkPromptJourney(context)
    }

    private struct PromptContext {
        let fixture: BrowserSSHFixture
        let frames: EventRecorder<BridgeEnvelope>
        let sink: BrowserE2ESink
        let settings: AppSettingsStore
        let window: NSWindow
        let pasteboard: NSPasteboard
    }

    @MainActor
    private func checkPromptJourney(_ context: PromptContext) async throws {
        let fixture = context.fixture
        let artifact = fixture.artifact
        let frames = context.frames
        let sink = context.sink
        let settings = context.settings
        let window = context.window
        let pasteboard = context.pasteboard
        var report: [String] = []
        var completed = false
        defer {
            if !completed { report.append("FAIL journey stopped before completion") }
            try? (report.joined(separator: "\n") + "\n").write(
                to: artifact.appending(path: "browser-e2e-report.txt"), atomically: true, encoding: .utf8
            )
        }
        func record(_ value: String) { report.append(value) }

        try await checkAvailability(fixture: fixture, settings: settings, record: record)
        try await checkPendingPrompt(fixture: fixture, window: window, artifact: artifact, frames: frames, record: record)
        try await checkCopy(fixture: fixture, window: window, pasteboard: pasteboard, record: record)
        let receiver = try BrowserHitReceiver(artifact: artifact)
        defer { receiver.stop() }
        try await checkRememberedOrigin(fixture: fixture, window: window, settings: settings, receiver: receiver, record: record)
        try await checkPromptLifetime(fixture: fixture, window: window, record: record)
        try await checkCancelledCopy(fixture: fixture, window: window, pasteboard: pasteboard, sink: sink, record: record)
        try await checkSkewedClock(fixture: fixture, window: window, record: record)
        try await checkActorExpiry(fixture: fixture, sink: sink, record: record)

        try saveEnlargedTextPrompt(
            source: fixture.destination,
            url: try #require(URL(string: "https://example.invalid/a/long/path?with=query#fragment")),
            to: artifact.appending(path: "browser-prompt-enlarged-text.png")
        )
        record("PASS the prompt view rendered at 135 percent interface text scale")
        completed = true

    }

}

extension RemoteBrowserE2ETests {
    @MainActor
    private func checkAvailability(fixture: BrowserSSHFixture, settings: AppSettingsStore, record: (String) -> Void) async throws {
        let helperCopy = fixture.stateFile.deletingLastPathComponent().appending(path: "helper")
        try FileManager.default.copyItem(atPath: fixture.helper, toPath: helperCopy.path)
        let wrapperCapability = try await RemoteHelperInstaller.additionalSSHCapability(
            remote: try #require(RemoteTarget(parsing: fixture.destination)),
            controlPath: "/tmp/awesomux-browser-e2e-unused.sock",
            helperPath: helperCopy.path,
            includeBrowser: true,
            execChannel: { command, stdin in
                let probe = command.dropFirst(4)
                    .replacingOccurrences(of: "ControlMaster=auto", with: "ControlMaster=no")
                    .replacingOccurrences(of: "ControlPersist=60", with: "ControlPersist=no")
                let configured = "ssh -F " + BrowserSSHFixture.shellQuote(fixture.sshConfig) + " " + probe
                return try await BridgeExecChannel.run(command: configured, stdin: stdin)
            }
        )
        try #require(wrapperCapability == .incompatible)
        record("Missing browser wrapper capability: \(wrapperCapability)")

        let invalid = try await fixture.runBrowser(url: "file:///tmp/not-web", timeout: 5)
        try #require(invalid.status == 1 && invalid.stderr.contains("browser open invalid"))
        record("PASS non-web scheme rejected")

        settings.workspaces.update { $0.remoteBrowserEnabled = false }
        let disabled = try await fixture.runBrowser(url: "https://example.invalid/disabled", timeout: 5)
        try #require(disabled.status == 1 && disabled.stderr.contains("browser open disabled"))
        settings.workspaces.update { $0.remoteBrowserEnabled = true }
        record("PASS disabled setting rejects a new request")
    }

    @MainActor
    private func checkPendingPrompt(
        fixture: BrowserSSHFixture, window: NSWindow, artifact: URL, frames: EventRecorder<BridgeEnvelope>, record: (String) -> Void
    ) async throws {
        let pending = fixture.runBrowserTask(url: "https://example.invalid/pending", timeout: 20)
        let sheet = try await requireSheet(on: window)
        try assertPromptButtonsAreInsideSheet(in: sheet)
        try saveScreenshot(of: sheet, to: artifact.appending(path: "browser-prompt.png"))

        let busy = try await fixture.runBrowser(url: "https://example.invalid/busy", timeout: 5)
        try #require(busy.status == 1 && busy.stderr.contains("browser open busy"))
        record("PASS second browser lane receives busy while a prompt is pending")

        try fixture.writeStatusFixture()
        let status = try await fixture.runStatusFixture()
        try #require(status.status == 0)
        try #require(await frames.waitForCount(1, deadline: .seconds(5)))
        try #require(
            await frames.values.contains { envelope in
                if case .agentStatus(let value) = envelope.message { return value.eventID == "browser-e2e-status" }
                return false
            })
        record("PASS legacy status hook is delivered while browser prompt is pending")

        try clickButton("Cancel", in: sheet)
        let cancelled = try await pending.value
        try #require(cancelled.status == 1 && cancelled.stderr.contains("browser open cancelled"))
        try await requireSheetDismissal(sheet, on: window)
        record("PASS Cancel returns cancelled")
    }

    @MainActor
    private func checkCopy(fixture: BrowserSSHFixture, window: NSWindow, pasteboard: NSPasteboard, record: (String) -> Void) async throws {
        let copyURL = "https://example.invalid/copy%20path?q=one%26two#fragment"
        let copy = fixture.runBrowserTask(url: copyURL, timeout: 20)
        let copySheet = try await requireSheet(on: window)
        try clickButton("Copy Link", in: copySheet)
        let copied = try await copy.value
        try #require(
            copied.status == 1
                && copied.stderr.contains("browser open copied")
                && copied.stderr.contains(copyURL)
        )
        try #require(pasteboard.string(forType: .string) == copyURL)
        try await requireSheetDismissal(copySheet, on: window)
        record("PASS Copy Link copies the exact URL and returns copied")
    }

    @MainActor
    private func checkRememberedOrigin(
        fixture: BrowserSSHFixture, window: NSWindow, settings: AppSettingsStore, receiver: BrowserHitReceiver, record: (String) -> Void
    ) async throws {
        let openURL = "http://127.0.0.1:\(try await receiver.port())/opened?source=ssh"
        let open = fixture.runBrowserTask(url: openURL, timeout: 30)
        let openSheet = try await requireSheet(on: window)
        try clickButton("Open Link", in: openSheet)
        let opened = try await open.value
        try #require(opened.status == 0)
        try #require(try await receiver.waitForHit(expected: "/opened?source=ssh"))
        try await requireSheetDismissal(openSheet, on: window)
        let openOrigin = "http://127.0.0.1:\(receiver.resolvedPort)"
        settings.workspaces.update {
            $0.remoteBrowserAllowedOrigins[fixture.destination] = [openOrigin]
        }
        try #require(
            settings.workspaces.value.remoteBrowserAllowedOrigins[fixture.destination]?.contains(
                openOrigin) == true)
        record("PASS Open Link reaches the local browser receiver")

        let remembered = try await fixture.runBrowser(url: openURL, timeout: 30)
        try #require(remembered.status == 0)
        record("PASS an origin saved through the real settings store opens without a second prompt")

        settings.workspaces.update { $0.remoteBrowserAllowedOrigins.removeAll() }
        let revoked = fixture.runBrowserTask(url: openURL, timeout: 20)
        let revokedSheet = try await requireSheet(on: window)
        try clickButton("Cancel", in: revokedSheet)
        let revokedResult = try await revoked.value
        try #require(revokedResult.stderr.contains("browser open cancelled"))
        try await requireSheetDismissal(revokedSheet, on: window)
        record("PASS revoking the remembered origin restores the prompt")
    }

    @MainActor
    private func checkPromptLifetime(fixture: BrowserSSHFixture, window: NSWindow, record: (String) -> Void) async throws {
        let expiring = fixture.runBrowserTask(url: "https://example.invalid/expiry", timeout: 1)
        let expiringSheet = try await requireSheet(on: window)
        let expired = try await expiring.value
        try #require(expired.status == 1 && expired.stderr.contains("browser open expired"))
        try await requireSheetDismissal(expiringSheet, on: window)
        record("PASS request expiry closes the prompt and returns expired")

        let disconnecting = fixture.runBrowserTask(url: "https://example.invalid/disconnect", timeout: 20)
        let disconnectingSheet = try await requireSheet(on: window)
        fixture.stopForward()
        let disconnected = try await disconnecting.value
        try #require(disconnected.status == 1 && disconnected.stderr.contains("browser open disconnected"))
        try await requireSheetDismissal(disconnectingSheet, on: window)
        record("PASS tunnel loss closes the prompt and returns disconnected")

        try fixture.startForward()
        let reconnected = fixture.runBrowserTask(url: "https://example.invalid/reconnected", timeout: 20)
        let reconnectedSheet = try await requireSheet(on: window, excluding: disconnectingSheet)
        try clickButton("Cancel", in: reconnectedSheet)
        let reconnectedResult = try await reconnected.value
        try #require(reconnectedResult.stderr.contains("browser open cancelled"))
        record("PASS a fresh tunnel reconnect serves a new browser request")
    }

    @MainActor
    private func checkCancelledCopy(
        fixture: BrowserSSHFixture, window: NSWindow, pasteboard: NSPasteboard, sink: BrowserE2ESink, record: (String) -> Void
    ) async throws {
        let cancelledCopyURL = "https://example.invalid/cancelled-during-connection-check"
        pasteboard.clearContents()
        pasteboard.setString("browser-e2e-cancellation-sentinel", forType: .string)
        let cancelledCopy = fixture.runBrowserTask(url: cancelledCopyURL, timeout: 2)
        let cancelledCopySheet = try await requireSheet(on: window)
        sink.cancelAfterNextConnectionCheck = true
        try clickButton("Copy Link", in: cancelledCopySheet)
        _ = try await cancelledCopy.value
        try await requireSheetDismissal(cancelledCopySheet, on: window)
        try #require(pasteboard.string(forType: .string) == "browser-e2e-cancellation-sentinel")
        record("Clipboard after cancellation: \(pasteboard.string(forType: .string) ?? "empty")")
    }

    @MainActor
    private func checkSkewedClock(fixture: BrowserSSHFixture, window: NSWindow, record: (String) -> Void) async throws {
        let skewed = Task.detached {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(15))
            while true {
                var errors: [String] = []
                let status = BridgeHelperCommand.run(
                    arguments: ["browser-open", "https://example.invalid/clock-skew", "--timeout", "5"],
                    environment: [
                        "AWESOMUX_BRIDGE_STATE": fixture.stateFile.path,
                        "AWESOMUX_BRIDGE_SESSION": fixture.session,
                    ],
                    now: { Date().addingTimeInterval(-300) },
                    errorOutput: { errors.append($0) }
                )
                guard errors.contains(where: { $0.contains("browser open rate-limited") }), clock.now < deadline else {
                    return status
                }
                try await clock.sleep(for: .milliseconds(100))
            }
        }
        let skewedPromptAppeared = await waitUntilEventually(deadline: .seconds(18)) {
            self.findButton("Cancel", in: window.attachedSheet) != nil
        }
        try #require(skewedPromptAppeared)
        if let skewedSheet = window.attachedSheet {
            try clickButton("Cancel", in: skewedSheet)
            try await requireSheetDismissal(skewedSheet, on: window)
        }
        let skewedResult = try await skewed.value
        try #require(skewedResult == 1)
        record("Prompt with remote clock five minutes behind: \(skewedPromptAppeared)")
    }

    @MainActor
    private func checkActorExpiry(fixture: BrowserSSHFixture, sink: BrowserE2ESink, record: (String) -> Void) async throws {
        sink.ignoreNextRequest = true
        let expiryWithoutCoordinator = Task.detached { () throws -> BrowserOpenOutcome in
            let connection = try HelperConnection.connect(
                state: BridgeStateFile(proto: "awesomux-bridge-v1", gen: 1, socket: fixture.remoteSocket, token: fixture.token),
                session: fixture.session
            )
            let macTime = try connection.handshake(proto: "awesomux-browser-v1", helper: "e2e")
            let requestID = UUID().uuidString
            try connection.send(
                BridgeEnvelope(
                    token: fixture.token, session: fixture.session, id: requestID,
                    ts: Date().timeIntervalSince1970,
                    message: .browserOpenRequest(
                        BrowserOpenRequest(
                            url: "https://example.invalid/actor-expiry", expiresAt: macTime.addingTimeInterval(0.2).timeIntervalSince1970
                        ))
                ))
            let result = try connection.readBrowserResult(requestID: requestID, deadline: MonotonicClock.now().addingTimeInterval(3))
            guard case .browserOpenResult(let response) = result.message else { throw BrowserE2EError.promptMissing }
            return response.outcome
        }
        let actorExpiry = try await expiryWithoutCoordinator.value
        try #require(actorExpiry == .expired)
        record("PASS actor returns correlated expiry when the UI consumer cannot reply")
    }
}

extension RemoteBrowserE2ETests {
    @MainActor
    private func requireSheet(on window: NSWindow, excluding oldSheet: NSWindow? = nil) async throws -> NSWindow {
        let appeared = await waitUntilEventually(deadline: .seconds(8)) {
            guard let sheet = window.attachedSheet else { return false }
            return oldSheet.map { sheet !== $0 } ?? true
        }
        guard appeared, let sheet = window.attachedSheet,
            oldSheet.map({ sheet !== $0 }) ?? true
        else {
            Issue.record("browser prompt did not appear")
            throw BrowserE2EError.promptMissing
        }
        // The sheet attaches before SwiftUI lays out its accessibility elements.
        let ready = await waitUntilEventually(deadline: .seconds(3)) {
            sheet.contentView?.layoutSubtreeIfNeeded()
            sheet.contentView?.displayIfNeeded()
            return self.findButton("Cancel", in: sheet) != nil
        }
        try #require(ready, "Browser prompt did not expose its controls")
        return sheet
    }

    @MainActor
    private func requireSheetDismissal(_ sheet: NSWindow, on window: NSWindow) async throws {
        let dismissed = await waitUntilEventually(deadline: .seconds(5)) {
            window.attachedSheet !== sheet
        }
        guard dismissed else {
            Issue.record("browser prompt did not finish dismissing")
            throw BrowserE2EError.promptDidNotDismiss
        }
    }

    @MainActor
    private func clickButton(_ title: String, in sheet: NSWindow) throws {
        let button = try #require(findButton(title, in: sheet))
        let pressed = (button as AnyObject).accessibilityPerformPress?()
        try #require(pressed == true)
    }

    @MainActor
    private func assertPromptButtonsAreInsideSheet(in sheet: NSWindow) throws {
        for title in ["Cancel", "Open Link", "Copy Link"] {
            let button = try #require(findButton(title, in: sheet))
            let frame = try #require(attribute(button, "accessibilityFrame") as? NSValue).rectValue
            let enabled = attribute(button, "isAccessibilityEnabled") as? Bool
            try #require(enabled == true && !frame.isEmpty && sheet.frame.contains(frame))
        }
    }

    @MainActor
    private func findButton(_ title: String, in element: Any?) -> NSObject? {
        guard let node = element as? NSObject else { return nil }
        if attribute(node, "accessibilityRole") as? String == NSAccessibility.Role.button.rawValue,
            attribute(node, "accessibilityLabel") as? String == title || attribute(node, "accessibilityTitle") as? String == title
        {
            return node
        }
        for child in attribute(node, "accessibilityChildren") as? [Any] ?? [] {
            if let match = findButton(title, in: child) { return match }
        }
        return nil
    }

    // SwiftUI nodes implement the selectors without declaring NSAccessibilityProtocol conformance.
    @MainActor
    private func attribute(_ node: NSObject, _ key: String) -> Any? {
        guard node.responds(to: NSSelectorFromString(key)) else { return nil }
        return node.value(forKey: key)
    }

    @MainActor
    private func saveScreenshot(of window: NSWindow, to url: URL) throws {
        guard let view = window.contentView else { throw BrowserE2EError.screenshotFailed }
        try saveScreenshot(of: view, to: url)
    }

    @MainActor
    private func saveScreenshot(of view: NSView, to url: URL) throws {
        guard let representation = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        else { throw BrowserE2EError.screenshotFailed }
        view.cacheDisplay(in: view.bounds, to: representation)
        guard let data = representation.representation(using: .png, properties: [:]) else {
            throw BrowserE2EError.screenshotFailed
        }
        try data.write(to: url, options: .atomic)
    }

    @MainActor
    private func saveEnlargedTextPrompt(source: String, url: URL, to artifact: URL) throws {
        let view = NSHostingView(
            rootView: RemoteBrowserPromptView(
                source: source,
                url: url,
                warning: nil,
                choice: RemoteBrowserPromptChoice(),
                canRemember: true
            )
            .environment(\.dynamicTypeSize, .accessibility3)
            .awTextScale(1.35)
        )
        view.frame = NSRect(x: 0, y: 0, width: 420, height: 360)
        let window = NSWindow(
            contentRect: view.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = view
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        view.layoutSubtreeIfNeeded()
        try saveScreenshot(of: view, to: artifact)
    }
}

private enum BrowserE2EError: Error {
    case forwardFailed(String)
    case promptDidNotDismiss
    case promptMissing
    case receiverFailed
    case screenshotFailed
}

@MainActor
private final class BrowserE2ESink {
    private var supervisor: BridgeConnectionSupervisor?
    private var coordinator: RemoteBrowserCoordinator?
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

private final class BrowserSSHFixture: @unchecked Sendable {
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

private final class BrowserHitReceiver: @unchecked Sendable {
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
