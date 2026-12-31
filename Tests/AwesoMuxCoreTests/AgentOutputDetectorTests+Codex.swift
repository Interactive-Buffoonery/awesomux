import AwesoMuxBridgeProtocol
import Testing
@testable import AwesoMuxCore

extension AgentOutputDetectorTests {
    @Test("quoted Codex menus yield to later live UI")
    func quotedCodexMenusYieldToLaterLiveUI() {
        let example = """
            Would you like to run the following command?
            $ swift test
            › 1. Yes, proceed (y)
              2. Yes, and don't ask again for this command (p)
              3. No, and tell Codex what to do differently (esc)
            """
        let selectedPersistentApproval = example.replacingOccurrences(of: "› 1.", with: "  1.")
            .replacingOccurrences(of: "  2.", with: "› 2.")
        #expect(detector.detectedOutput(in: selectedPersistentApproval, liveAgentKind: .codex)?.state == .needsAttention)
        #expect(detector.detectedOutput(in: example + "\n› Summarize changes", liveAgentKind: .codex)?.state == .waiting)
        #expect(detector.detectedOutput(in: example + "\n› ", liveAgentKind: .codex)?.state == .waiting)
        #expect(detector.detectedOutput(in: example + "\n• Working (3s • esc to interrupt)", liveAgentKind: .codex)?.state == .thinking)
        let prose = """
            Would you like to run the following command?
            Yes, proceed
            No, and tell Codex what to do differently
            """
        #expect(detector.detectedOutput(in: prose, liveAgentKind: .codex)?.state != .needsAttention)
    }

    @Test("live Codex question overlay is distinct from quoted questions and later UI")
    func codexQuestionOverlay() {
        // Captured from Codex 0.166.0 request_user_input; prose alone must not arm attention.
        let question = """
              Question 1/1 (1 unanswered)
              Does this question highlight the correct awesoMux agent?

              › 1. Yes                The correct awesoMux agent is highlighted.
                2. No                 The correct awesoMux agent is not highlighted.
                3. None of the above  Optionally, add details in notes (tab)

              tab to add notes | enter to submit answer | esc to interrupt
            """
        let notes = question.replacingOccurrences(
            of: "tab to add notes | enter to submit answer | esc to interrupt",
            with: "› Add notes\n\ntab or esc to clear notes | enter to submit answer")
        for liveQuestion in [
            question, notes, question.replacingOccurrences(of: "› 1.", with: "  1.").replacingOccurrences(of: "  2.", with: "› 2."),
        ] {
            #expect(detector.detectedOutput(in: liveQuestion, liveAgentKind: .codex)?.state == .needsAttention)
            #expect(detector.detectedOutput(in: liveQuestion, liveAgentKind: .codex)?.isLiveCodexQuestion == true)
        }
        for inactive in [
            question + "\n› Ask Codex to do anything",
            question + "\n• Working (3s • esc to interrupt)",
            question.replacingOccurrences(of: "Question 1/1 (1 unanswered)", with: "Question 1/1 (0 unanswered)"),
            question.replacingOccurrences(of: "Question 1/1 (1 unanswered)", with: "Question 2/1 (1 unanswered)"),
            question.replacingOccurrences(of: "Question 1/1 (1 unanswered)", with: "A quoted question:"),
            question.replacingOccurrences(of: "› 1.", with: "  1."),
            question.replacingOccurrences(of: "tab to add notes | enter to submit answer | esc to interrupt", with: ""),
            "Does this question highlight the correct awesoMux agent?\n1. Yes\n2. No",
        ] {
            #expect(detector.detectedOutput(in: inactive, liveAgentKind: .codex)?.state != .needsAttention)
        }
        #expect(detector.detectedOutput(in: question, liveAgentKind: .shell) == nil)

        checkComposer(question: question)
    }

    private func checkComposer(question: String) {
        let composer = "› Ask Codex to do anything\nGPT-6.1-Sol medium · ~/Development\n← for agents · ? for shortcuts"
        for prefix in ["", question + "\n", "Claude Code\nThinking\n"] {
            let idle = detector.detectedOutput(in: prefix + composer, liveAgentKind: .codex)
            #expect(idle?.state == .waiting)
            #expect(idle?.codexUI == .composer)
            #expect(idle?.agentKind == .codex)
        }
        #expect(detector.detectedOutput(in: "• Working (3s • esc to interrupt)\n" + composer, liveAgentKind: .codex)?.state == .thinking)
        #expect(
            detector.detectedOutput(
                in: "• Working (4s • esc to interrupt)\n└ Tip: Use /skills to list available skills.\n" + composer,
                liveAgentKind: .codex)?.state == .thinking)
        #expect(
            detector.detectedOutput(
                in: "• Working (4s • esc to interrupt)\n└ Tip: Use a preset to\n  run a saved prompt.\n\n" + composer,
                liveAgentKind: .codex)?.state == .thinking)
        let backgroundTrailer = "• Working (2m 05s • esc to interrupt) · 1 background terminal running · /ps to view · /stop to close"
        for working in [
            backgroundTrailer
                + "\n└ Tip: For models with adjustable reasoning, press ⌥. to increase reasoning effort or ⌥, to decrease it.\n\n",
            backgroundTrailer.replacingOccurrences(of: " · /ps", with: "\n  · /ps") + "\n\n",
            backgroundTrailer.replacingOccurrences(of: " · /stop to close", with: "") + "\n",
        ] {
            #expect(detector.detectedOutput(in: working + composer, liveAgentKind: .codex)?.state == .thinking)
        }
        for idle in [
            "• Codex prints (3s • esc to interrupt) while working.\n\n",
            "• Working (3s • esc to interrupt) is the status line · it ends with the timer\n\n",
            "• Codex prints (3s • esc to interrupt) · shown only during active turns.\n\n",
            "• Ran swift test\n  └ 1 background terminal running · /ps to view\n\n",
        ] {
            #expect(detector.detectedOutput(in: idle + composer, liveAgentKind: .codex)?.state == .waiting)
        }
        let warningComposer = composer + "    ⚠ 2 warnings · f2 to view"
        #expect(detector.detectedOutput(in: warningComposer, liveAgentKind: .codex)?.codexUI == .composer)
        #expect(detector.detectedOutput(in: composer + "\nWarning details", liveAgentKind: .codex)?.codexUI != .composer)
        #expect(
            detector.detectedOutput(
                in: "• Working (4s • esc to interrupt)\n\n• Finished explaining that example.\n\n" + composer,
                liveAgentKind: .codex)?.state == .waiting)
        for unknown in ["› 1. Yes\n? for shortcuts", "Warning: MCP connection failed", "› Ask Codex to do anything"] {
            #expect(detector.detectedOutput(in: unknown, liveAgentKind: .codex)?.codexUI != .composer)
        }
    }

    @Test("live codex pane reads its viewport after the launch banner scrolls away")
    func liveCodexPaneReadsViewportWithoutBanner() {
        // A Codex pane on a shared app-server gets no hooks, so its approval
        // prompt, working line, and idle composer are the only status signals.
        let approval = """
              Would you like to run the following command?

              $ swift test

            › 1. Yes, proceed (y)
              2. Yes, and don't ask again for this command (p)
              3. No, and tell Codex what to do differently (esc)
            """
        #expect(
            detector.detectedOutput(in: approval, liveAgentKind: .codex)
                == AgentOutputDetection(state: .needsAttention, agentKind: nil))
        #expect(
            detector.detectedOutput(in: "• Working (12s • esc to interrupt)", liveAgentKind: .codex)
                == AgentOutputDetection(state: .thinking, agentKind: nil))
        #expect(
            detector.detectedOutput(in: "› Summarize recent commits\n\n  100% context left", liveAgentKind: .codex)
                == AgentOutputDetection(state: .waiting, agentKind: .codex))
        #expect(detector.detectedOutput(in: "› Summarize recent commits", liveAgentKind: .shell) == nil)
        #expect(detector.detectedOutput(in: "• Ran swift test\n  └ 42 tests passed", liveAgentKind: .codex) == nil)

        // Quoted prompt text and completion prose in the transcript are not
        // live approval or turn-end UI; that pane may have no hook to correct it.
        let quotedApproval = """
            • Codex asks "Would you like to run the following command?" before it runs tools.

            • Working (3s • esc to interrupt)
            """
        #expect(
            detector.detectedOutput(in: quotedApproval, liveAgentKind: .codex)
                == AgentOutputDetection(state: .thinking, agentKind: nil))
        #expect(
            detector.detectedOutput(in: "• Task complete: tests pass.\n\n› ", liveAgentKind: .codex)
                == AgentOutputDetection(state: .waiting, agentKind: .codex))
    }

    @Test(arguments: [
        """
        $ rg "permission needed"
        docs/state-machine-contract.jsx: permission needed
        """,
        "we switched the model to grok recently",
        "the codex repo lives under vendor/",
        "the opencode config lives under ~/.config",
        "we use muse code conventions in this repository",
        "$ amplify deploy",
        "❯ rootlesskit --help",
        "$ cursorctl status",
        "we use claude code for reviews\npermission needed\n[y] yes  [n] no",
        "the log said claude · thinking while Hermes ran",
        "docs/foo.md: claude code v1.7.2",
        "(claude code…)",
        "\"claude code\"",
        "[claude code]",
        "**claude code**",
        "42 claude code",
        "docs say run `$ claude` to start",
        "try ❯ claude from the shell notes",
        "user@remote:~/.hermes ❯ ssh",
        "~/.hermes ❯ micro .env",
        "❯ cd ~/.hermes",
        "config: ~/.hermes",
        "cat /.hermes/config",
        "Hermes is a messaging protocol",
        "the hermes package landed last week",
        "NASA Hermes mission notes",
        "Ruminating…",
        "ruminating",
        "(hermes is a mission)",
        "the README quotes `$ hermes` as the launch",
        "then ❯ hermes --resume in the guide",
        """
        ▌ permission needed
          run swift test ?
          [y] yes  [n] no
        """,
        "approve pending request",
    ])
    func detectsNothing(text: String) {
        #expect(detector.detectedOutput(in: text) == nil)
        #expect(!detector.observesAgentContext(in: text))
    }

    private struct ExitCase {
        let exitCode: Int16
        let active: Bool
        let kind: AgentKind
        let expected: AgentState?
    }

    @Test(
        arguments: [
            ExitCase(exitCode: Int16(0), active: true, kind: AgentKind.shell, expected: AgentState.done),
            ExitCase(exitCode: 1, active: true, kind: .shell, expected: .error),
            ExitCase(exitCode: -1, active: true, kind: .shell, expected: nil),
            ExitCase(exitCode: 0, active: false, kind: .shell, expected: nil),
            ExitCase(exitCode: 1, active: false, kind: .shell, expected: nil),
            ExitCase(exitCode: 0, active: true, kind: .claudeCode, expected: nil),
            ExitCase(exitCode: 0, active: true, kind: .codex, expected: nil),
            ExitCase(exitCode: 0, active: true, kind: .openCode, expected: nil),
            ExitCase(exitCode: 0, active: true, kind: .piAgent, expected: nil),
            ExitCase(exitCode: 0, active: true, kind: .grok, expected: nil),
            ExitCase(exitCode: 1, active: true, kind: .grok, expected: .error),
        ])
    private func stateForCommandFinished(scenario: ExitCase) {
        let exitCode = scenario.exitCode
        let active = scenario.active
        let kind = scenario.kind
        let expected = scenario.expected
        #expect(
            detector.stateForCommandFinished(
                exitCode: exitCode, agentWasActive: active, liveAgentKind: kind
            ) == expected)
    }
}
