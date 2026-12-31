import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxTestSupport
import Foundation
import Observation
import Synchronization
import Testing
@testable import awesoMux

extension CommandBridgeEnactorTests {
    // MARK: - Drivers

    /// Drain any `DispatchQueue.main.async` blocks the enactor deferred (the
    /// `.remoteUnavailable` error chrome hops one runloop tick to escape the
    /// layout pass). Suspending the MainActor via `Task.sleep` hands control
    /// back to the main run loop so those blocks execute before we assert.
    func pumpMainQueue() async {
        await awaitSignal { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    func waitForLegacyProbeToSettle(_ enactor: CommandBridgeEnactor) async {
        for _ in 0..<1_000 where enactor.exitProbeInFlight {
            await Task.yield()
        }
        #expect(!enactor.exitProbeInFlight)
    }

    /// Arm a fresh status channel, feed one `session-end`, and let the enactor
    /// decide. Mirrors the view suite's driver but pokes the enactor directly.
    func driveSessionEnd(
        fixture: Fixture,
        reason: SessionEndReason,
        code: Int = 0
    ) throws {
        let channel = try #require(AmxBackend.makeStatusChannel(for: fixture.sessionID))
        defer { try? FileManager.default.removeItem(at: channel.fileURL) }

        let enactor = fixture.view.commandBridgeEnactor
        enactor.sessionID = fixture.sessionID
        enactor.beginStatusWatch(channel: channel)
        #expect(enactor.statusWatcher?.isArmed == true)

        let event = try #require(
            Self.sessionEndEvent(
                token: channel.token,
                terminalSessionID: fixture.sessionID,
                reason: reason,
                code: code
            ))
        enactor.handleStatusEvents([event])
    }

    func attachedEvent(
        pid: Int,
        createdAt: Int,
        sessionID: TerminalSessionID,
        created: Bool = true
    ) throws -> AmxStatusEvent {
        try #require(
            Self.attachedStatusEvent(
                pid: pid,
                createdAt: createdAt,
                session: sessionID.rawValue,
                created: created
            )
        )
    }

    // MARK: - Event construction (matches AmxStatusChannel JSONL shape)

    static func sessionEndEvent(
        token: String,
        terminalSessionID: TerminalSessionID,
        reason: SessionEndReason,
        code: Int = 0
    ) -> AmxStatusEvent? {
        let line = """
            {"event":"session-end","token":"\(token)","reason":"\(statusReason(reason))","code":\(code),"session":"\(terminalSessionID.rawValue)","ts":1700000001}
            """
        return AmxStatusEvent.parseLines(line + "\n", expectedToken: token).first
    }

    static func attachedStatusEvent(
        pid: Int,
        createdAt: Int,
        session: String = "00000000-0000-4000-8000-000000000001",
        created: Bool = true
    ) -> AmxStatusEvent? {
        let token = "tok"
        let line = """
            {"event":"attached","token":"\(token)","created":\(created),"daemon_pid":\(pid),"daemon_created_at":\(createdAt),"session":"\(session)","ts":1700000001}
            """
        return AmxStatusEvent.parseLines(line + "\n", expectedToken: token).first
    }

    private static func statusReason(_ reason: SessionEndReason) -> String {
        switch reason {
        case .daemonDied: "daemon-died"
        case .detached: "detached"
        case .shellExit: "shell-exit"
        case .unknown: "unknown"
        }
    }

    // MARK: - Fixtures

    func makeFixture() throws -> Fixture {
        let sessionID = try #require(
            TerminalSessionID(
                rawValue: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
            ))
        let pane = TerminalPane(
            terminalSessionID: sessionID,
            terminalBackendMetadata: establishedMetadata,
            title: "bridge",
            workingDirectory: "/tmp/bridge", executionPlan: .local)
        return try makeFixture(sessionID: sessionID, pane: pane)
    }

    func makeAgentFixture() throws -> Fixture {
        let sessionID = try #require(
            TerminalSessionID(
                rawValue: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
            ))
        let pane = TerminalPane(
            terminalSessionID: sessionID,
            terminalBackendMetadata: establishedMetadata,
            title: "codex",
            workingDirectory: "/tmp/agent",
            agentKind: .codex,
            agentExecutionState: .thinking,
            attentionReason: .permissionPrompt, executionPlan: .local)
        return try makeFixture(sessionID: sessionID, pane: pane)
    }

    /// A pane in a remote-tagged workgroup, never yet attached. `amx` being
    /// missing beside the test binary is what makes `attachCommandAvailable`
    /// false in `prepareAttach` — the real-world condition this guards, not a
    /// contrived one. `bridgeEnabled: false` models the global command-bridge
    /// toggle being off, which must still error rather than spawn a local shell.
    func makeRemoteFixture(bridgeEnabled: Bool = true) throws -> Fixture {
        let sessionID = try #require(
            TerminalSessionID(
                rawValue: "cccccccc-cccc-4ccc-8ccc-cccccccccccc"
            ))
        let pane = TerminalPane(
            terminalSessionID: sessionID,
            title: "remote",
            workingDirectory: "/tmp",
            executionPlan: .ssh(
                SSHExecution(
                    target: RemoteTarget(user: "ed", host: "example.invalid")!
                )))
        let session = TerminalSession(
            title: "remote session",
            workingDirectory: pane.workingDirectory,
            layout: .pane(pane),
            activePaneID: pane.id
        )
        let store = SessionStore(
            groups: [
                SessionGroup(
                    name: "remote group",
                    remote: RemoteTarget(user: "ed", host: "example.invalid")!,
                    sessions: [session]
                )
            ],
            selectedSessionID: session.id
        )
        let runtime = GhosttyRuntime(initialCommandBridgeEnabled: bridgeEnabled)
        let view = runtime.surfaceView(
            sessionStore: store,
            session: session,
            pane: pane,
            enabledAgentRuntimeFileDropSources: [],
            grokIconEnabled: false
        )
        return Fixture(
            sessionID: sessionID,
            hostSessionID: session.id,
            paneID: pane.id,
            session: session,
            store: store,
            runtime: runtime,
            view: view
        )
    }

    /// A pane whose persistence the REMOTE host owns (`.remoteZmx`): the far
    /// side's zmx holds the session, so there is no local daemon, no status
    /// side channel, and nothing for the command bridge to wrap.
    func makeRemoteOwnedFixture(
        bridgeEnabled: Bool = true,
        agentKind: AgentKind = .shell
    ) throws -> Fixture {
        let sessionID = try #require(
            TerminalSessionID(
                rawValue: "dddddddd-dddd-4ddd-8ddd-dddddddddddd"
            ))
        let remote = try remoteOwnedTarget()
        let execution = try #require(
            SSHExecution(
                target: remote,
                persistenceOwner: .remoteZmx,
                sessionName: RemoteSessionName(rawValue: "work")
            ))
        let pane = TerminalPane(
            terminalSessionID: sessionID,
            title: "remote-owned",
            workingDirectory: "/tmp",
            agentKind: agentKind,
            executionPlan: .ssh(execution)
        )
        let session = TerminalSession(
            title: "remote-owned session",
            workingDirectory: pane.workingDirectory,
            layout: .pane(pane),
            activePaneID: pane.id
        )
        let store = SessionStore(
            groups: [
                SessionGroup(name: "remote group", remote: remote, sessions: [session])
            ],
            selectedSessionID: session.id
        )
        let runtime = GhosttyRuntime(initialCommandBridgeEnabled: bridgeEnabled)
        let view = runtime.surfaceView(
            sessionStore: store,
            session: session,
            pane: pane,
            enabledAgentRuntimeFileDropSources: [],
            grokIconEnabled: false
        )
        view.commandBridgeEnactor.remoteOwnedCarrierCommandProvider = { _, _, _, _ in nil }
        return Fixture(
            sessionID: sessionID,
            hostSessionID: session.id,
            paneID: pane.id,
            session: session,
            store: store,
            runtime: runtime,
            view: view
        )
    }

    /// Stands in for the `/bin/sh` wrapper having written (or not written) a
    /// status, without touching the filesystem.
    func stubRemoteOwnedExitStatus(_ status: Int16?, on enactor: CommandBridgeEnactor) {
        enactor.remoteOwnedExitStatusFile = URL(fileURLWithPath: "/tmp/unused.exit")
        enactor.remoteOwnedExitStatusConsumer = { _ in status }
    }

    func remoteOwnedTarget() throws -> RemoteTarget {
        try #require(RemoteTarget(user: "ed", host: "example.invalid"))
    }

    /// Status files are named `<session>-<token prefix>.status.jsonl`, so a
    /// session-prefixed listing of the socket directory is how "no channel was
    /// ever minted" is proven — `statusChannel == nil` alone would also hold for
    /// a channel that was minted and then deleted.
    ///
    /// The suffix is part of the filter, not decoration: a remote-owned attach
    /// legitimately mints a `<session>.exit` file in the same directory, and a
    /// prefix-only match would count that as a status channel.
    func statusFileNames(for sessionID: TerminalSessionID) -> [String] {
        let directory = AmxBackend.sessionSocketDirectory()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        return names.filter {
            $0.hasPrefix(sessionID.rawValue) && $0.hasSuffix(".status.jsonl")
        }
    }

    func makeFixture(sessionID: TerminalSessionID, pane: TerminalPane) throws -> Fixture {
        let session = TerminalSession(
            title: "session",
            workingDirectory: pane.workingDirectory,
            layout: .pane(pane),
            activePaneID: pane.id
        )
        let store = SessionStore(
            groups: [SessionGroup(name: "awesoMux", sessions: [session])],
            selectedSessionID: session.id
        )
        let runtime = GhosttyRuntime(initialCommandBridgeEnabled: true)
        let view = runtime.surfaceView(
            sessionStore: store,
            session: session,
            pane: pane,
            enabledAgentRuntimeFileDropSources: [],
            grokIconEnabled: false
        )
        return Fixture(
            sessionID: sessionID,
            hostSessionID: session.id,
            paneID: pane.id,
            session: session,
            store: store,
            runtime: runtime,
            view: view
        )
    }

    struct Fixture {
        /// The bridge terminal-session identity (`amx` session id).
        let sessionID: TerminalSessionID
        /// The owning `TerminalSession.ID` used to key the store.
        let hostSessionID: TerminalSession.ID
        let paneID: TerminalPane.ID
        let session: TerminalSession
        let store: SessionStore
        let runtime: GhosttyRuntime
        let view: GhosttySurfaceNSView

        @MainActor var livePane: TerminalPane? {
            store.session(id: hostSessionID)?.layout.pane(id: paneID)
        }
    }

    final class TestHost: CommandBridgeEnactorHost {
        let runtime: GhosttyRuntime
        let sessionStore: SessionStore
        let sessionID: TerminalSession.ID
        var paneID: TerminalPane.ID
        var pane: TerminalPane
        var terminalIsFocused = false
        var hasNativeSurface = false
        var terminalText: String?
        private(set) var exitEvents: [String] = []
        private(set) var disposeCount = 0
        var commandExitCache = CommandExitCache()
        var shellCommandFinishedIdleLatched = false

        init(fixture: Fixture) {
            runtime = fixture.runtime
            sessionStore = fixture.store
            sessionID = fixture.hostSessionID
            paneID = fixture.paneID
            pane = fixture.view.pane
        }

        private(set) var closeAfterProcessExitCount = 0
        private(set) var scheduleSurfaceCreationCount = 0

        func visibleTerminalText() -> String? {
            exitEvents.append("read")
            return terminalText
        }
        func disposeNativeSurface(resetHostedLayer: Bool) {
            exitEvents.append("dispose")
            disposeCount += 1
            hasNativeSurface = false
            terminalText = nil
        }
        func remountFreshSurfaceAfterCommandBridgeHeal(
            _ recovery: SessionStore.CommandBridgePaneHealResult
        ) {}
        func closeAfterProcessExit(processAlive: Bool) {
            closeAfterProcessExitCount += 1
        }
        func scheduleSurfaceCreationIfNeeded() {
            scheduleSurfaceCreationCount += 1
        }
    }

    /// Records what `runtime.createSurface` was actually asked to spawn. The
    /// override returns nil (a fabricated `ghostty_surface_t` would be freed for
    /// real on view teardown), so this proves the command, not the surface.
    final class SpawnedCommandBox {
        private(set) var commands: [String?] = []

        func record(_ command: String?) {
            commands.append(command)
        }
    }
}
