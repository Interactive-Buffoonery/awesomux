import AppKit
import AwesoMuxBridgeProtocol
@testable import AwesoMuxCore
import Testing
@testable import awesoMux

// The SSH fixture can't hold a historical viewport over different active rows
// or control when the foreground observation expires.
@MainActor
@Suite(.serialized)
struct UnmanagedSSHAgentStatusTests {
    @Test("Only active SSH controls drive working and waiting", arguments: [AgentKind.claudeCode, .codex])
    func activeSSHControls(kind: AgentKind) {
        let pane = TerminalPane(
            title: "SSH", workingDirectory: "/tmp", agentKind: kind,
            agentState: kind == .claudeCode ? .thinking : .idle, shellActivity: .busy, executionPlan: .local)
        let session = TerminalSession(
            title: "SSH", workingDirectory: "/tmp", layout: .pane(pane), activePaneID: pane.id)
        let store = SessionStore(
            groups: [SessionGroup(name: "main", sessions: [session])], selectedSessionID: session.id)
        let runtime = GhosttyRuntime(initialCommandBridgeEnabled: true)
        let view = runtime.surfaceView(
            sessionStore: store, session: session, pane: pane,
            enabledAgentRuntimeFileDropSources: [], grokIconEnabled: false)
        let claude = "──────────\n❯ \n──────────\nOpus 5.5 · Max · example\n⏵⏵ auto mode on · PR #123"
        let codex =
            "› Ask Codex to do anything\nGPT-6.3-Astra medium · ~/project · Example\n← for agents · ? for shortcuts    ⚠ 2 warnings · f2 to view"
        let working =
            kind == .claudeCode
            ? "✻ Working… (esc to interrupt · ctrl+t to show todos)\n  ⎿ Tip: Use /help for commands.\n\n" + claude
            : "• Working (40s • esc to interrupt)\n  └ Tip: Use ^x a to open the agent command center.\n\n" + codex
        let waiting =
            kind == .claudeCode
            ? "✻ Baked for 49s · done 6:53 PM\n\n※ recap: Explained how to use esc to interrupt.\n\n" + claude
            : "• Worked for 40s\n\n" + codex
        func sample(_ active: String, history: String, age: TimeInterval = 0) {
            view.terminalEventState.sshForegroundObservation = .init(
                pane: PaneStoreWriteKey(sessionID: session.id, paneID: pane.id), command: "ssh", sampledAt: 100 - age
            )
            view.applyVisibleAgentSample(
                history, agentText: active, now: 100, liveAgentKind: kind,
                foreground: .init(command: "ssh", incarnation: nil))
        }

        if kind == .claudeCode {
            sample(waiting, history: working)
            #expect(store.selectedSession?.agentState == .waiting)
            sample("  ⎿  README.md: Press esc to interrupt the command.\n\n" + claude, history: waiting)
            #expect(store.selectedSession?.agentState == .waiting)
        }
        sample(working, history: waiting)
        #expect(store.selectedSession?.agentState == .thinking)
        sample(waiting, history: working, age: 2)
        #expect(store.selectedSession?.agentState == .thinking)
        store.recordOutputNotification(
            sessionID: session.id, paneID: pane.id, reason: .bell, observedAt: ProcessInfo.processInfo.systemUptime, canNotify: true)
        sample(waiting, history: working)
        #expect(store.selectedSession?.attentionReason == .bell)
        #expect(store.selectedSession?.unreadNotificationCount == 1)
        store.markPaneSeen(sessionID: session.id, paneID: pane.id)
        #expect(store.selectedSession?.agentState == .waiting)
    }
}
