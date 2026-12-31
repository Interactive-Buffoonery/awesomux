import AwesoMuxBridgeProtocol
import Testing
@testable import AwesoMuxCore

extension AgentOutputDetectorTests {
    @Test(arguments: [
        (
            """
            claude code v1.7.2
            user › run the build
            ▌ permission needed
              run xcodebuild -scheme awesoMux build ?
              [y] yes  [n] no  [a] always for this session
            """, AgentKind.shell, false, AgentOutputDetection(state: .needsAttention, agentKind: .claudeCode)
        ),
        (
            """
            claude code v1.7.2
            claude · thinking ▰▰▰▱▱
              checking that GhosttySurfaceDelegate matches the upstream protocol...
            """, AgentKind.shell, false, AgentOutputDetection(state: .thinking, agentKind: .claudeCode)
        ),
        ("claude > esc to interrupt", AgentKind.shell, false, AgentOutputDetection(state: .thinking, agentKind: .claudeCode)),
        ("claude › ctrl-c to interrupt", AgentKind.shell, false, AgentOutputDetection(state: .thinking, agentKind: .claudeCode)),
        (
            """
            $ claude
            ▌ permission needed
              run swift test ?
              [y] yes  [n] no
            """, AgentKind.shell, false, AgentOutputDetection(state: .needsAttention, agentKind: nil)
        ),
        (
            """
            ✨ ❯ codex

            >_ OpenAI Codex (v0.142.5)

            model:     gpt-5.5 xhigh    /model to change
            directory: ~/Development

            Tip: [tui.keymap] in ~/.codex/config.toml lets you rebind supported shortcuts
            """, AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .codex)
        ),
        (
            """
            $ codex
            ▌ permission needed
              run swift test ?
              [y] yes  [n] no
            """, AgentKind.shell, false, AgentOutputDetection(state: .needsAttention, agentKind: nil)
        ),
        (
            """
            claude code v1.7.2
              ✓ build succeeded · 4.2s
              ⎿ awaiting your review
            """, AgentKind.shell, false, AgentOutputDetection(state: .done, agentKind: .claudeCode)
        ),
        (
            """
            CLAUDE CODE v1.7.2
            CLAUDE · THINKING ▰▰▰▱▱
              ÉSC TO INTERRUPT
            """, AgentKind.shell, false, AgentOutputDetection(state: .thinking, agentKind: .claudeCode)
        ),
        (
            """
            ❯ grok
              task complete · 3 files changed
            """, AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .grok)
        ),
        ("grok › esc to interrupt", AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .grok)),
        (
            "grok ›\nSubagent running: \"review\" — Thinking (grok-4.5)", AgentKind.shell, false,
            AgentOutputDetection(state: .thinking, agentKind: .grok)
        ),
        ("!: - Thinking - Code Review - grok", AgentKind.shell, false, AgentOutputDetection(state: .thinking, agentKind: .grok)),
        (
            "❯ grok\nThought for 1.2s\nhere is the answer\nShift+Tab:mode | Ctrl+c:cancel", AgentKind.shell, false,
            AgentOutputDetection(state: .waiting, agentKind: .grok)
        ),
        ("❯ grok\nShift+Tab:mode | Ctrl+c:cancel", AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .grok)),
        (
            """
            grok ›
            permission needed
            run swift test?
            [y] yes  [n] no
            """, AgentKind.shell, false, AgentOutputDetection(state: .needsAttention, agentKind: .grok)
        ),
        ("❯ grok", AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .grok)),
        ("OpenAI Codex (v0.142.5)\n  model: gpt-5.5", AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .codex)),
        ("❯ codex", AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .codex)),
        ("❯ opencode", AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .openCode)),
        ("$ opencode", AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .openCode)),
        ("❯ agy", AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .antigravity)),
        (
            "$ agy -r 2e914558-9675-43f3-9bac-238d469a8583", AgentKind.shell, false,
            AgentOutputDetection(state: .waiting, agentKind: .antigravity)
        ),
        (
            "Google Antigravity\nPress esc to interrupt generation.", AgentKind.shell, false,
            AgentOutputDetection(state: .thinking, agentKind: .antigravity)
        ),
        (
            "Google Antigravity\nrun_command\nApprove/reject  Your answer:", AgentKind.shell, false,
            AgentOutputDetection(state: .needsAttention, agentKind: .antigravity)
        ),
        ("Muse Code v1.2.3", AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .generic)),
        ("❯ muse", AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .generic)),
        ("✨ ❯ cursor-agent --resume", AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .generic)),
        ("$ amp --help", AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .generic)),
        ("claude code v1.7.2", AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .claudeCode)),
        ("╭─── Claude Code v2.1.214 ───╮\nready", AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .claudeCode)),
        ("❯ claude", AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .claudeCode)),
        ("$ claude --resume", AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .claudeCode)),
        (
            """
            claude code v1.7.2
            ❯ grok
            OpenAI Codex (v0.142.5)
            ❯ opencode
            """, AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .claudeCode)
        ),
        ("Hermes\ngpt-5.6-sol", AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .hermes)),
        ("❯ hermes", AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .hermes)),
        ("$ hermes --resume", AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .hermes)),
        ("Hermes Agent v0.21.3", AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .hermes)),
        ("Hermes\nruminating\ngpt-5.6-sol", AgentKind.shell, false, AgentOutputDetection(state: .thinking, agentKind: .hermes)),
        (
            """
            Hermes
            gpt-5.6-sol
            ~/.hermes
            see also: we used to run claude code on this host
            """, AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .hermes)
        ),
        (
            """
            Hermes
            gpt-5.6-sol
            the previous turn was ruminating for 12s
            """, AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .hermes)
        ),
        (
            """
            ▌ permission needed
              run swift test ?
              [y] yes  [n] no
            """, AgentKind.shell, true, AgentOutputDetection(state: .needsAttention, agentKind: nil)
        ),
        ("config: ~/.hermes\nRuminating…", AgentKind.hermes, false, AgentOutputDetection(state: .thinking, agentKind: .hermes)),
        ("config: ~/.hermes", AgentKind.hermes, true, AgentOutputDetection(state: .waiting, agentKind: .hermes)),
        ("approve pending request", AgentKind.hermes, false, AgentOutputDetection(state: .needsAttention, agentKind: nil)),
        ("Hermes\nesc to interrupt", AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .hermes)),
        (
            """
            claude code v1.7.2
            Hermes
            gpt-5.6-sol
            esc to interrupt
            claude · thinking
            """, AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .hermes)
        ),
        ("claude code v1.7.2\nesc to interrupt", AgentKind.hermes, false, AgentOutputDetection(state: .waiting, agentKind: .claudeCode)),
        (
            """
            claude code v1.7.2
            claude · thinking
            cat /.hermes/config
            """, AgentKind.claudeCode, false, AgentOutputDetection(state: .thinking, agentKind: .claudeCode)
        ),
        (
            "claude code v1.7.2\nesc to interrupt\n~/.hermes/logs/session.json", AgentKind.claudeCode, false,
            AgentOutputDetection(state: .thinking, agentKind: .claudeCode)
        ),
        ("❯ grok\nconfig: ~/.hermes", AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .grok)),
        ("OpenAI Codex (v0.142.5)\nconfig: ~/.hermes", AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .codex)),
        ("❯ opencode\nconfig: ~/.hermes", AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .openCode)),
        (
            "cat ~/.hermes/logs/session.json\nesc to interrupt", AgentKind.claudeCode, true,
            AgentOutputDetection(state: .thinking, agentKind: nil)
        ),
        (
            """
            cat /.hermes/config
            claude code v1.7.2
            esc to interrupt
            claude · thinking
            """, AgentKind.shell, false, AgentOutputDetection(state: .thinking, agentKind: .claudeCode)
        ),
        (
            """
            config: ~/.hermes
            claude code v1.7.2
            awaiting your review
            task complete
            """, AgentKind.shell, false, AgentOutputDetection(state: .done, agentKind: .claudeCode)
        ),
        (
            """
            claude code v1.7.2
            Hermes
            gpt-5.6-sol
            awaiting your review
            task complete
            """, AgentKind.shell, false, AgentOutputDetection(state: .waiting, agentKind: .hermes)
        ),
        (
            "claude code v1.7.2\nawaiting your review", AgentKind.hermes, false,
            AgentOutputDetection(state: .waiting, agentKind: .claudeCode)
        ),
    ])
    func detects(text: String, liveKind: AgentKind, assumingContext: Bool, expected: AgentOutputDetection) {
        #expect(
            detector.detectedOutput(
                in: text,
                assumingAgentContext: assumingContext,
                liveAgentKind: liveKind
            ) == expected)
        if expected.agentKind == .codex {
            #expect(detector.observesAgentContext(in: text))
        }
    }
}
