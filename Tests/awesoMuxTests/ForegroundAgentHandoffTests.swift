import AwesoMuxBridgeProtocol
@testable import AwesoMuxCore
import Testing
@testable import awesoMux

@MainActor
struct ForegroundAgentHandoffTests {
    @Test(arguments: [
        ("agy", AgentKind.antigravity), ("codex", .codex), ("opencode", .openCode),
        ("grok", .grok), ("hermes", .hermes), ("gemini", .generic), ("pi", .piAgent), ("claude", .claudeCode),
    ])
    func recognizesReplacementAgent(command: String, expected: AgentKind) throws {
        let source: AgentRuntimeSource = expected == .claudeCode ? .piAgent : .claudeCode
        let pane = TerminalPane(title: "Shell", workingDirectory: "/tmp", executionPlan: .local)
        let session = TerminalSession(
            title: "Shell", workingDirectory: "/tmp", layout: .pane(pane), activePaneID: pane.id
        )
        let store = SessionStore(
            groups: [SessionGroup(name: "main", sessions: [session])], selectedSessionID: session.id
        )
        let runtime = GhosttyRuntime(initialCommandBridgeEnabled: true)
        let view = runtime.surfaceView(
            sessionStore: store, session: session, pane: pane,
            enabledAgentRuntimeFileDropSources: expected == .openCode ? [.piAgent, .openCode] : [.piAgent],
            grokIconEnabled: expected == .grok
        )
        view.applyAgentRuntimeEvent(
            AgentRuntimeEvent(source: source, kind: source.inferredAgentKind, executionState: .idle, phase: .sessionStart))
        view.applyAgentRuntimeEvent(
            AgentRuntimeEvent(source: source, kind: source.inferredAgentKind, executionState: .idle, phase: .sessionEnd))
        view.applyDetectedAgentOutput(AgentOutputDetection(state: .thinking, agentKind: expected))
        view.applyDetectedAgentOutput(
            AgentOutputDetection(state: .waiting, agentKind: source.inferredAgentKind, agentKindIsAuthoritative: true))
        if expected == .antigravity {
            for disabled in [AgentKind.grok, .openCode] {
                view.applyDetectedAgentOutput(
                    AgentOutputDetection(state: .waiting, agentKind: disabled, agentKindIsAuthoritative: true))
            }
        }
        #expect(store.selectedSession?.activePane?.agentKind == .shell)

        let kind = try #require(AgentProcessRecognition.agentKind(forCommand: command))
        view.applyDetectedAgentOutput(AgentOutputDetection(state: .waiting, agentKind: kind, agentKindIsAuthoritative: true))
        view.applyDetectedAgentState(.thinking)
        #expect(store.selectedSession?.activePane?.agentKind == expected)
        #expect(store.selectedSession?.activePane?.agentState == .thinking)
    }
}
