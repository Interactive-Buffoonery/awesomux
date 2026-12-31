import AwesoMuxBridgeProtocol
import Testing

@testable import AwesoMuxCore

@Suite("Agent prompt gate")
struct AgentPromptGateTests {
    private static let defaultGeneration = AgentForegroundIncarnation(pid: 4242, startedAt: 1_000)

    private func verdict(
        kind: AgentKind,
        state: AgentState = .waiting,
        enabled: Bool = true,
        comm: String? = nil,
        verifiedGeneration: AgentForegroundIncarnation? = defaultGeneration,
        observedGeneration: AgentForegroundIncarnation? = defaultGeneration
    ) -> AgentPromptGate.Verdict {
        AgentPromptGate.verdict(
            agentKind: kind,
            agentState: state,
            isIntegrationEnabled: { _ in enabled },
            observedForegroundCommand: comm,
            verifiedWaitingForegroundGeneration: verifiedGeneration,
            observedForegroundGeneration: observedGeneration
        )
    }

    @Test(
        "consent-gated providers decline when their integration is disabled",
        arguments: [AgentKind.piAgent, .openCode]
    )
    func disabledConsentProvidersDecline(kind: AgentKind) {
        #expect(
            verdict(kind: kind, enabled: false, comm: "pi")
                == .unavailable(.agentIntegrationDisabled(kind))
        )
    }

    @Test(
        "every non-waiting state declines",
        arguments: AgentState.allCases.filter { $0 != .waiting }
    )
    func nonWaitingStatesDecline(state: AgentState) {
        #expect(
            verdict(kind: .claudeCode, state: state, comm: "claude")
                == .unavailable(.agentNotReceptive(.claudeCode))
        )
    }

    @Test(arguments: [
        (AgentKind.claudeCode, "claude"),
        (AgentKind.codex, "codex"),
        (AgentKind.piAgent, "pi"),
        (AgentKind.openCode, "opencode"),
        (AgentKind.antigravity, "agy"),
        (AgentKind.antigravity, "antigravity"),
        (AgentKind.claudeCode, "2.1.214"),
        (AgentKind.claudeCode, "claude.exe"),
        (AgentKind.codex, "codex.exe"),
        (AgentKind.piAgent, "pi.exe"),
        (AgentKind.openCode, "opencode.exe"),
        (AgentKind.antigravity, "agy.exe"),
    ])
    func verifiedProviders(kind: AgentKind, comm: String) {
        #expect(verdict(kind: kind, comm: comm) == .verified(kind))
    }

    @Test(arguments: [
        (AgentKind.shell, "claude"), (.grok, "claude"), (.hermes, "claude"), (.generic, "muse"),
    ])
    func unsupportedKindsDecline(kind: AgentKind, comm: String) {
        #expect(verdict(kind: kind, comm: comm) == .unavailable(.noVerifiedAgent))
    }

    @Test(
        arguments: [
            (AgentKind.claudeCode, "zsh"),
            (AgentKind.claudeCode, "vim"),
            (AgentKind.claudeCode, "less"),
            (AgentKind.claudeCode, "htop"),
            (AgentKind.claudeCode, "node"),
            (AgentKind.claudeCode, "python3"),
            (.codex, nil),
        ] as [(AgentKind, String?)])
    func foregroundMismatchDeclines(kind: AgentKind, comm: String?) {
        #expect(verdict(kind: kind, comm: comm) == .unavailable(.noVerifiedAgent))
    }

    @Test(arguments: [
        (AgentKind.piAgent, "node", "node"),
        (AgentKind.piAgent, "zsh", "zsh"),
        (AgentKind.piAgent, "vim", "vim"),
        (AgentKind.piAgent, "less", "less"),
        (AgentKind.piAgent, "htop", "htop"),
        (AgentKind.piAgent, "python3", "python3"),
        (AgentKind.piAgent, "tmux", "tmux"),
        (AgentKind.piAgent, "ssh", "ssh"),
        (.claudeCode, "node.exe", "node"),
        (.claudeCode, "zsh.exe", "zsh"),
        (.claudeCode, "bash.exe", "bash"),
        (.claudeCode, "python3.exe", "python3"),
        (.claudeCode, "nvim.exe", "nvim"),
        (.claudeCode, "node", "claude"),
    ])
    func misconfiguredCandidateCannotVerifyNonAgents(kind: AgentKind, comm: String, candidate: String) {
        #expect(!AgentPromptGate.foregroundCommandMatches(kind, observedCommand: comm, configuredBinaryCandidate: { candidate }))
    }

    @Test(
        arguments: [
            (AgentForegroundIncarnation(pid: 100, startedAt: 1_000), AgentForegroundIncarnation(pid: 200, startedAt: 2_000)),
            (nil, AgentForegroundIncarnation(pid: 200, startedAt: 2_000)),
            (AgentForegroundIncarnation(pid: 100, startedAt: 1_000), nil),
            (AgentForegroundIncarnation(pid: 100, startedAt: 1_000), AgentForegroundIncarnation(pid: 100, startedAt: 9_000)),
        ] as [(AgentForegroundIncarnation?, AgentForegroundIncarnation?)])
    func mismatchedGenerationsDecline(verified: AgentForegroundIncarnation?, observed: AgentForegroundIncarnation?) {
        #expect(
            verdict(kind: .claudeCode, comm: "claude", verifiedGeneration: verified, observedGeneration: observed)
                == .unavailable(.noVerifiedAgent))
    }

    private struct CommandCase {
        let kind: AgentKind
        let command: String
        let candidate: String?
        let expected: Bool
    }

    @Test(
        arguments: [
            CommandCase(kind: AgentKind.codex, command: "codex-aarch64-apple-darwin", candidate: nil, expected: true),
            CommandCase(kind: AgentKind.openCode, command: "opencode-darwin-arm64", candidate: nil, expected: true),
            CommandCase(kind: AgentKind.claudeCode, command: "2.1.214", candidate: nil, expected: true),
            CommandCase(kind: AgentKind.codex, command: "2.1.214", candidate: nil, expected: false),
            CommandCase(kind: AgentKind.piAgent, command: "2.1.214", candidate: nil, expected: false),
            CommandCase(kind: AgentKind.openCode, command: "2.1.214", candidate: nil, expected: false),
            CommandCase(kind: AgentKind.claudeCode, command: "2.1.214a", candidate: nil, expected: false),
            CommandCase(kind: AgentKind.claudeCode, command: ".214", candidate: nil, expected: false),
            CommandCase(kind: AgentKind.claudeCode, command: "2.", candidate: nil, expected: false),
            CommandCase(kind: AgentKind.claudeCode, command: "v2.1.214", candidate: nil, expected: false),
            CommandCase(kind: AgentKind.claudeCode, command: "2-1-214", candidate: nil, expected: false),
            CommandCase(kind: AgentKind.claudeCode, command: "214", candidate: nil, expected: false),
            CommandCase(kind: AgentKind.claudeCode, command: "2..1", candidate: nil, expected: false),
            CommandCase(kind: AgentKind.claudeCode, command: "1.2.\u{0663}", candidate: nil, expected: false),
            CommandCase(kind: AgentKind.claudeCode, command: "..", candidate: nil, expected: false),
            CommandCase(kind: AgentKind.claudeCode, command: "1.2a.3", candidate: nil, expected: false),
            CommandCase(kind: AgentKind.piAgent, command: "pi", candidate: nil, expected: true),
            CommandCase(kind: AgentKind.piAgent, command: "pip", candidate: nil, expected: false),
            CommandCase(kind: AgentKind.piAgent, command: "ping", candidate: nil, expected: false),
            CommandCase(kind: AgentKind.claudeCode, command: "2.1.300-beta", candidate: "2.1.300-beta", expected: true),
            CommandCase(kind: AgentKind.piAgent, command: "pi-custom", candidate: "pi-custom", expected: true),
            CommandCase(kind: AgentKind.piAgent, command: "pi-agent-launch", candidate: "pi-agent-launcher-custom", expected: true),
            CommandCase(kind: AgentKind.piAgent, command: "pi-agent", candidate: "pi-agent-launcher-custom", expected: false),
            CommandCase(kind: AgentKind.claudeCode, command: "claude.exe", candidate: nil, expected: true),
            CommandCase(
                kind: AgentKind.claudeCode, command: "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe",
                candidate: nil, expected: true),
            CommandCase(kind: AgentKind.codex, command: "codex.exe", candidate: nil, expected: true),
            CommandCase(kind: AgentKind.openCode, command: "opencode.exe", candidate: nil, expected: true),
            CommandCase(kind: AgentKind.piAgent, command: "pi.exe", candidate: nil, expected: true),
            CommandCase(kind: AgentKind.antigravity, command: "agy", candidate: nil, expected: true),
            CommandCase(kind: AgentKind.antigravity, command: "agy-darwin-arm64", candidate: nil, expected: true),
            CommandCase(kind: AgentKind.antigravity, command: "antigravity", candidate: nil, expected: true),
            CommandCase(kind: AgentKind.claudeCode, command: "claude.exe.exe", candidate: nil, expected: false),
            CommandCase(kind: AgentKind.claudeCode, command: "my-agent.exe", candidate: "my-agent.exe", expected: true),
            CommandCase(kind: AgentKind.claudeCode, command: "my-agent", candidate: "my-agent.exe", expected: true),
            CommandCase(kind: AgentKind.claudeCode, command: "2.1.214.exe", candidate: nil, expected: false),
            CommandCase(kind: AgentKind.claudeCode, command: "2.1.214.EXE", candidate: nil, expected: false),
            CommandCase(kind: AgentKind.claudeCode, command: "my-long-agent.ex", candidate: "/opt/tools/my-long-agent.exe", expected: true),
            CommandCase(kind: AgentKind.claudeCode, command: ".exe", candidate: nil, expected: false),
            CommandCase(kind: AgentKind.generic, command: "muse", candidate: nil, expected: true),
        ])
    private func foregroundCommandMatches(scenario: CommandCase) {
        let kind = scenario.kind
        let command = scenario.command
        let candidate = scenario.candidate
        let expected = scenario.expected
        #expect(
            AgentPromptGate.foregroundCommandMatches(kind, observedCommand: command, configuredBinaryCandidate: { candidate }) == expected)
    }
}
