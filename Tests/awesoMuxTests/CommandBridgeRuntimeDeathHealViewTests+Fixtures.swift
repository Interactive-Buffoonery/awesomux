import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Foundation
import Testing
@testable import awesoMux

extension CommandBridgeRuntimeDeathHealViewTests {
    func driveDaemonDeathHeal(
        on view: GhosttySurfaceNSView,
        terminalSessionID: TerminalSessionID
    ) throws {
        let healed = try driveSessionEnd(
            on: view,
            terminalSessionID: terminalSessionID,
            reason: .daemonDied
        )
        #expect(healed)
    }

    @discardableResult
    func driveSessionEnd(
        on view: GhosttySurfaceNSView,
        terminalSessionID: TerminalSessionID,
        reason: SessionEndReason
    ) throws -> Bool {
        let channel = try #require(AmxBackend.makeStatusChannel(for: terminalSessionID))
        defer { try? FileManager.default.removeItem(at: channel.fileURL) }

        view.commandBridgeSessionID = terminalSessionID
        view.beginCommandBridgeStatusWatch(channel: channel)
        #expect(view.commandBridgeStatusWatcher?.isArmed == true)

        let event = try #require(
            Self.sessionEndEvent(
                token: channel.token,
                terminalSessionID: terminalSessionID,
                reason: reason
            ))
        view.handleCommandBridgeStatusEvents([event])
        return view.ignoresProcessExitAfterCommandBridgeHeal
    }

    static func sessionEndEvent(
        token: String,
        terminalSessionID: TerminalSessionID,
        reason: SessionEndReason
    ) -> AmxStatusEvent? {
        let line = """
            {"event":"session-end","token":"\(token)","reason":"\(statusReason(reason))","code":0,"session":"\(terminalSessionID.rawValue)","ts":1700000001}
            """
        return AmxStatusEvent.parseLines(line + "\n", expectedToken: token).first
    }

    static func attachedEvent(
        token: String,
        terminalSessionID: TerminalSessionID,
        created: Bool = true,
        daemonPid: Int,
        daemonCreatedAt: Int
    ) -> AmxStatusEvent? {
        let line = """
            {"event":"attached","token":"\(token)","created":\(created),"daemon_pid":\(daemonPid),"daemon_created_at":\(daemonCreatedAt),"session":"\(terminalSessionID.rawValue)","ts":1700000001}
            """
        return AmxStatusEvent.parseLines(line + "\n", expectedToken: token).first
    }

    func writeSessionEndLine(
        to channel: AmxStatusChannel,
        terminalSessionID: TerminalSessionID,
        reason: SessionEndReason
    ) throws {
        let line = """
            {"event":"session-end","token":"\(channel.token)","reason":"\(Self.statusReason(reason))","code":0,"session":"\(terminalSessionID.rawValue)","ts":1700000001}
            """
        try (line + "\n").write(to: channel.fileURL, atomically: false, encoding: .utf8)
    }

    static func statusReason(_ reason: SessionEndReason) -> String {
        switch reason {
        case .daemonDied: "daemon-died"
        case .detached: "detached"
        case .shellExit: "shell-exit"
        case .unknown: "unknown"
        }
    }

    func makeSplitFixture() throws -> SplitFixture {
        let deadSessionID = try #require(
            TerminalSessionID(
                rawValue: "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee"
            ))
        let siblingSessionID = try #require(
            TerminalSessionID(
                rawValue: "ffffffff-ffff-4fff-8fff-ffffffffffff"
            ))
        let deadPane = TerminalPane(
            terminalSessionID: deadSessionID,
            terminalBackendMetadata: establishedMetadata,
            title: "dead daemon",
            workingDirectory: "/tmp/dead",
            executionPlan: .local
        )
        let siblingPane = TerminalPane(
            terminalSessionID: siblingSessionID,
            terminalBackendMetadata: establishedMetadata,
            title: "sibling",
            workingDirectory: "/tmp/sibling",
            executionPlan: .local
        )
        let layout = TerminalPaneLayout.split(
            TerminalSplit(
                orientation: .vertical,
                first: .pane(deadPane),
                second: .pane(siblingPane),
                firstFraction: 0.37
            ))
        let session = TerminalSession(
            title: "split",
            workingDirectory: "/tmp/dead",
            layout: layout,
            activePaneID: deadPane.id
        )
        let store = SessionStore(
            groups: [SessionGroup(name: "awesoMux", sessions: [session])],
            selectedSessionID: session.id
        )
        return SplitFixture(
            deadSessionID: deadSessionID,
            session: session,
            layout: layout,
            deadPane: deadPane,
            siblingPane: siblingPane,
            store: store
        )
    }

    func makeAgentFixture() throws -> AgentFixture {
        let agentSessionID = try #require(
            TerminalSessionID(
                rawValue: "11111111-1111-4111-8111-111111111111"
            ))
        let agentPane = TerminalPane(
            terminalSessionID: agentSessionID,
            terminalBackendMetadata: establishedMetadata,
            title: "codex",
            workingDirectory: "/tmp/agent",
            agentKind: .codex,
            agentExecutionState: .thinking,
            attentionReason: .permissionPrompt,
            executionPlan: .local
        )
        let session = TerminalSession(
            title: "agent",
            workingDirectory: "/tmp/agent",
            layout: .pane(agentPane),
            activePaneID: agentPane.id
        )
        let store = SessionStore(
            groups: [SessionGroup(name: "awesoMux", sessions: [session])],
            selectedSessionID: session.id
        )
        return AgentFixture(
            agentSessionID: agentSessionID,
            session: session,
            agentPane: agentPane,
            store: store
        )
    }

    struct SplitFixture {
        let deadSessionID: TerminalSessionID
        let session: TerminalSession
        let layout: TerminalPaneLayout
        let deadPane: TerminalPane
        let siblingPane: TerminalPane
        let store: SessionStore
    }

    struct AgentFixture {
        let agentSessionID: TerminalSessionID
        let session: TerminalSession
        let agentPane: TerminalPane
        let store: SessionStore
    }
}
