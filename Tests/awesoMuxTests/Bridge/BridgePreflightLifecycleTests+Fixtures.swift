import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPI
import AwesoMuxTestSupport
import Foundation
import Testing
@testable import awesoMux

extension BridgePreflightLifecycleTests {
    func hostInSettledWindow(_ view: GhosttySurfaceNSView) -> NSWindow {
        let frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.frame = frame
        let window = BridgePreflightTestWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = view
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.orderFrontRegardless()

        let settledAt = ContinuousClock.now - .seconds(3)
        view.lifecycleState.windowFrameSettleState.lastFrame = window.frame
        view.lifecycleState.windowFrameSettleState.firstObservedAt = settledAt
        view.lifecycleState.windowFrameSettleState.lastChangeAt = settledAt
        view.lifecycleState.coldStartCreationState.anchorAt = settledAt
        view.lifecycleState.coldStartCreationState.lastObservedWidth = frame.width
        view.lifecycleState.coldStartCreationState.widthStableSince = settledAt
        return window
    }

    func makeFixture() throws -> Fixture {
        let (pane, session) = try bridgeSession()
        let store = SessionStore(
            groups: [SessionGroup(name: "awesoMux", sessions: [session])],
            selectedSessionID: session.id
        )
        let policy = PolicyBox()
        let preflight = SuspendedPreflight()
        let surfaceCommands = SurfaceCommandRecorder()
        let runtime = GhosttyRuntime(initialCommandBridgeEnabled: true)
        runtime.bridgeGenerationRegistry = BridgeGenerationRegistry(
            ledger: runtime.bridgeSocketLedger,
            execChannel: { _ in Data() },
            syncExec: { _ in }
        )
        runtime.configureCommandBridgeEnabledProvider { policy.bridgeEnabled }
        runtime.configureAgentIntegrationsProvider {
            policy.chromeEnabled
                ? AgentIntegrationsConfig(claudeCode: AgentIntegrationSetup(enabled: true))
                : .defaultValue
        }
        runtime.createSurfaceOverride = { _, _, _, command in
            surfaceCommands.record(command)
            return nil
        }
        let view = runtime.surfaceView(
            sessionStore: store,
            session: session,
            pane: pane,
            enabledAgentRuntimeFileDropSources: [],
            grokIconEnabled: false
        )
        view.commandBridgeEnactor.attachCommandProvider = { session, _, _, _ in
            "base-\(session.rawValue)"
        }
        view.lifecycleState.bridgePreflightDependencies = BridgePreflightDependencies(
            resolveRemoteHome: { _, _ in "/Users/alice" },
            helperSupportsBridge: { _, _, _ in true },
            attach: { _, request in await preflight.attach(request) }
        )

        return Fixture(
            runtime: runtime,
            store: store,
            session: session,
            pane: pane,
            view: view,
            policy: policy,
            preflight: preflight,
            surfaceCommands: surfaceCommands
        )
    }

    private func bridgeSession() throws -> (TerminalPane, TerminalSession) {
        let terminalSessionID = try #require(
            TerminalSessionID(
                rawValue: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
            ))
        let remote = try #require(RemoteTarget(user: "alice", host: "box"))
        let pane = TerminalPane(
            terminalSessionID: terminalSessionID,
            title: "bridge",
            workingDirectory: "/tmp/bridge",
            executionPlan: .ssh(SSHExecution(target: remote))
        )
        let session = TerminalSession(
            title: "session",
            workingDirectory: pane.workingDirectory,
            layout: .pane(pane),
            activePaneID: pane.id
        )
        return (pane, session)
    }

    struct Fixture {
        let runtime: GhosttyRuntime
        let store: SessionStore
        let session: TerminalSession
        let pane: TerminalPane
        let view: GhosttySurfaceNSView
        let policy: PolicyBox
        let preflight: SuspendedPreflight
        let surfaceCommands: SurfaceCommandRecorder
    }
}

@MainActor
private final class BridgePreflightTestWindow: NSWindow {
    override var occlusionState: NSWindow.OcclusionState { [.visible] }
}

@MainActor
final class PolicyBox {
    var bridgeEnabled = true
    var chromeEnabled = true
}

final class SurfaceCommandRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var commands: [String?] = []
    private var waiters: [(count: Int, continuation: SignalResumer)] = []

    var values: [String?] {
        lock.withLock { commands }
    }

    func record(_ command: String?) {
        let ready = lock.withLock { () -> [SignalResumer] in
            commands.append(command)
            let ready = waiters.filter { commands.count >= $0.count }.map(\.continuation)
            waiters.removeAll { commands.count >= $0.count }
            return ready
        }
        ready.forEach { $0.resume() }
    }

    func waitForCount(_ count: Int) async {
        await awaitSignal { continuation in
            let shouldResume = lock.withLock {
                if commands.count >= count {
                    return true
                }
                waiters.append((count, continuation))
                return false
            }
            if shouldResume {
                continuation.resume()
            }
        }
    }
}

actor SuspendedPreflight {
    private struct RequestState {
        let continuation: ValueResumer<BridgeAttachPreflight.Outcome>
    }

    private var requests: [RequestState] = []
    var requestCount: Int { requests.count }
    private var requestCountWaiters: [(count: Int, continuation: SignalResumer)] = []
    private var completionCount = 0
    private var completionCountWaiters: [(count: Int, continuation: SignalResumer)] = []

    func attach(_ request: BridgeAttachPreflight.Request) async -> BridgeAttachPreflight.Outcome {
        let outcome = await awaitValue(fallback: .cancelled) {
            requests.append(RequestState(continuation: $0))
            resumeRequestCountWaiters()
        }
        completionCount += 1
        resumeCompletionCountWaiters()
        return outcome
    }

    func waitForRequestCount(_ count: Int) async {
        guard requests.count < count else { return }
        await awaitSignal {
            requestCountWaiters.append((count, $0))
        }
    }

    func resumeRequest(_ index: Int, returning outcome: BridgeAttachPreflight.Outcome) {
        guard requests.indices.contains(index) else {
            Issue.record("Preflight request did not arrive before its deadline")
            return
        }
        requests[index].continuation.resume(returning: outcome)
    }

    func waitForCompletionCount(_ count: Int) async {
        guard completionCount < count else { return }
        await awaitSignal {
            completionCountWaiters.append((count, $0))
        }
    }

    private func resumeRequestCountWaiters() {
        let ready = requestCountWaiters.filter { requests.count >= $0.count }
        requestCountWaiters.removeAll { requests.count >= $0.count }
        ready.forEach { $0.continuation.resume() }
    }

    private func resumeCompletionCountWaiters() {
        let ready = completionCountWaiters.filter { completionCount >= $0.count }
        completionCountWaiters.removeAll { completionCount >= $0.count }
        ready.forEach { $0.continuation.resume() }
    }
}

actor SuspendedStage<Value: Sendable> {
    let fallback: Value

    init(fallback: Value) { self.fallback = fallback }
    private var continuation: ValueResumer<Value>?
    private var suspensionWaiters: [SignalResumer] = []
    private var completed = false
    private var completionWaiters: [SignalResumer] = []

    func wait() async -> Value {
        let value = await awaitValue(fallback: fallback) { continuation in
            self.continuation = continuation
            suspensionWaiters.forEach { $0.resume() }
            suspensionWaiters.removeAll()
        }
        completed = true
        completionWaiters.forEach { $0.resume() }
        completionWaiters.removeAll()
        return value
    }

    func waitUntilSuspended() async {
        guard continuation == nil else { return }
        await awaitSignal { suspensionWaiters.append($0) }
    }

    func resume(returning value: Value) {
        continuation?.resume(returning: value)
        continuation = nil
    }

    func waitUntilCompleted() async {
        guard !completed else { return }
        await awaitSignal { completionWaiters.append($0) }
    }
}

actor BridgePreflightTeardownSignal {
    private var signalled = false
    private var waiters: [SignalResumer] = []

    var wasSignalled: Bool { signalled }

    func signal() {
        signalled = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }

    func wait() async {
        guard !signalled else { return }
        await awaitSignal { waiters.append($0) }
    }
}
