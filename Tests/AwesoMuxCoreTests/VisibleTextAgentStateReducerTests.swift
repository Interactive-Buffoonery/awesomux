import AwesoMuxBridgeProtocol
import Foundation
import Testing
@testable import AwesoMuxCore

@Suite("VisibleTextAgentStateReducer")
struct VisibleTextAgentStateReducerTests {
    private let reducer = VisibleTextAgentStateReducer()

    @Test("visible-text guard preserves semantic waiting")
    func visibleTextGuardPreservesSemanticWaiting() {
        #expect(
            !reducer.shouldApplyVisibleTextState(
                detectedState: .waiting,
                liveAgentKind: .shell,
                liveExecutionState: .running,
                liveDisplayState: .running
            ))
        #expect(
            !reducer.shouldApplyVisibleTextState(
                detectedState: .idle,
                liveAgentKind: .shell,
                liveExecutionState: .waiting,
                liveDisplayState: .waiting
            ))
        #expect(
            !reducer.shouldApplyVisibleTextState(
                detectedState: .running,
                liveAgentKind: .shell,
                liveExecutionState: .waiting,
                liveDisplayState: .waiting
            ))
        #expect(
            !reducer.shouldApplyVisibleTextState(
                detectedState: .idle,
                liveAgentKind: .shell,
                liveExecutionState: .waiting,
                liveDisplayState: .needsAttention
            ))
        #expect(
            !reducer.shouldApplyVisibleTextState(
                detectedState: .running,
                liveAgentKind: .shell,
                liveExecutionState: .waiting,
                liveDisplayState: .needsAttention
            ))

        for state in [AgentState.thinking, .output, .needsAttention, .done, .error] {
            #expect(
                reducer.shouldApplyVisibleTextState(
                    detectedState: state,
                    liveAgentKind: .shell,
                    liveExecutionState: .waiting,
                    liveDisplayState: .waiting
                ))
        }
    }

    @Test("scraped done never overrides a hook agent, still applies to non-hook kinds")
    func scrapedDoneNeverOverridesHookAgent() {
        // A subagent's "task complete" line in the viewport must not flip the
        // still-working parent Claude/Codex to .done. The hook stream owns the
        // real turn-end (.waiting).
        for hookKind in [AgentKind.claudeCode, .codex, .openCode, .pi, .grok] {
            #expect(
                !reducer.shouldApplyVisibleTextState(
                    detectedState: .done,
                    liveAgentKind: hookKind,
                    liveExecutionState: .thinking,
                    liveDisplayState: .thinking
                ))
        }

        #expect(
            reducer.shouldApplyVisibleTextState(
                detectedState: .done,
                liveAgentKind: .shell,
                liveExecutionState: .thinking,
                liveDisplayState: .thinking
            ))

        // The gate is scoped to .done and .needsAttention — other scraped
        // states still apply to hook agents (e.g. thinking).
        #expect(
            reducer.shouldApplyVisibleTextState(
                detectedState: .thinking,
                liveAgentKind: .claudeCode,
                liveExecutionState: .waiting,
                liveDisplayState: .waiting
            ))
    }

    @Test("scraped needs-attention never overrides a hook agent, still applies to non-hook kinds")
    func scrapedNeedsAttentionNeverOverridesHookAgent() {
        // INT-714: a subagent's `[y/n] proceed?`-style transcript line in the
        // shared pane must not arm the Acknowledge banner while the parent
        // agent is still driving. Real permission prompts for these providers
        // arrive through their installed attention hooks.
        for hookKind in [AgentKind.claudeCode, .codex, .openCode] {
            #expect(
                !reducer.shouldApplyVisibleTextState(
                    detectedState: .needsAttention,
                    liveAgentKind: hookKind,
                    liveExecutionState: .thinking,
                    liveDisplayState: .thinking
                ))
        }

        // Pi reports lifecycle only; Grok 0.2.x never fires Permission hooks —
        // both keep scraped attention as their fallback.
        for fallbackKind in [AgentKind.pi, .grok, .generic, .shell] {
            #expect(
                reducer.shouldApplyVisibleTextState(
                    detectedState: .needsAttention,
                    liveAgentKind: fallbackKind,
                    liveExecutionState: .thinking,
                    liveDisplayState: .thinking
                ))
        }

        // An exit-nonzero .error still applies to hook agents.
        #expect(
            reducer.shouldApplyVisibleTextState(
                detectedState: .error,
                liveAgentKind: .claudeCode,
                liveExecutionState: .thinking,
                liveDisplayState: .thinking
            ))
    }

    @Test("codex pane without delivered hooks keeps the visible-text fallback")
    func codexWithoutDeliveredHooksKeepsVisibleTextFallback() {
        // A Codex pane on a shared app-server never receives hooks (the helper
        // drops them), so blocking scraped attention, done, and waiting would
        // strand it in thinking and hide permission prompts.
        for detectedState in [AgentState.needsAttention, .done, .waiting] {
            #expect(
                reducer.shouldApplyVisibleTextState(
                    detectedState: detectedState,
                    liveAgentKind: .codex,
                    liveAgentHooksDelivered: false,
                    liveExecutionState: .thinking,
                    liveDisplayState: .thinking
                ))
            #expect(
                !reducer.shouldApplyVisibleTextState(
                    detectedState: detectedState,
                    liveAgentKind: .codex,
                    liveAgentHooksDelivered: true,
                    liveExecutionState: .thinking,
                    liveDisplayState: .thinking
                ))
        }

        // Other hook providers do not drop hooks, so delivery is not required.
        #expect(
            !reducer.shouldApplyVisibleTextState(
                detectedState: .needsAttention,
                liveAgentKind: .claudeCode,
                liveAgentHooksDelivered: false,
                liveExecutionState: .thinking,
                liveDisplayState: .thinking
            ))
    }

    @Test("live Codex question UI remains detectable with lifecycle hooks")
    func codexQuestionWithDeliveredHooks() {
        for hooksDelivered in [false, true] {
            let decision = reducer.visibleTextDecision(
                detectedState: .needsAttention,
                detectedAgentKind: nil,
                isLiveCodexQuestion: true,
                liveAgentKind: .codex,
                liveAgentHooksDelivered: hooksDelivered,
                liveExecutionState: .thinking,
                liveDisplayState: .thinking,
                terminalIsActiveForAttention: true)
            #expect(decision.shouldApplyState)
            #expect(!decision.clearsAttention)
        }
        #expect(
            !reducer.visibleTextDecision(
                detectedState: .needsAttention,
                detectedAgentKind: nil,
                isLiveCodexQuestion: true,
                liveAgentKind: .claudeCode,
                liveExecutionState: .thinking,
                liveDisplayState: .thinking,
                terminalIsActiveForAttention: true
            ).shouldApplyState)
    }

    @Test("a live Codex question upgrades existing generic attention without another unread")
    func codexQuestionUpgradesGenericAttention() {
        let decision = reducer.visibleTextDecision(
            detectedState: .needsAttention,
            detectedAgentKind: nil,
            isLiveCodexQuestion: true,
            liveAgentKind: .codex,
            liveAgentHooksDelivered: true,
            liveExecutionState: .thinking,
            liveDisplayState: .needsAttention,
            terminalIsActiveForAttention: false)
        #expect(decision.shouldApplyState)
        #expect(decision.unreadNotificationDelta == 0)
    }

    @Test("active visible agent activity acknowledges stale unread attention")
    func activeVisibleAgentActivityAcknowledgesStaleUnreadAttention() {
        let active = reducer.visibleTextDecision(
            detectedState: .thinking,
            detectedAgentKind: nil,
            liveAgentKind: .claudeCode,
            liveExecutionState: .thinking,
            liveDisplayState: .needsAttention,
            terminalIsActiveForAttention: true
        )
        #expect(active.shouldApply)
        #expect(active.clearsAttention)
        #expect(active.clearsUnreadNotifications)
        #expect(active.unreadNotificationDelta == 0)

        let background = reducer.visibleTextDecision(
            detectedState: .thinking,
            detectedAgentKind: nil,
            liveAgentKind: .claudeCode,
            liveExecutionState: .thinking,
            liveDisplayState: .needsAttention,
            terminalIsActiveForAttention: false
        )
        #expect(background.shouldApply)
        // Live repro for the background half: a workspace lifts into the
        // sidebar's Needs Input section, then a re-scrape ~0.5s later reads a
        // non-attention viewport and drops the row back out before the user can
        // click it — unread stuck at 1, cue gone. Attention must survive while
        // the user is elsewhere, on the same terms as the unread badge.
        #expect(!background.clearsAttention)
        #expect(!background.clearsUnreadNotifications)
        #expect(background.unreadNotificationDelta == 0)
    }

    @Test("entering waiting announces once and only on the transition")
    func enteringWaitingAnnouncesOnceOnTransition() {
        #expect(
            reducer.announcementIntent(
                priorDisplayState: .running,
                newDisplayState: .waiting
            ) == .waitingEntered)
        #expect(
            reducer.announcementIntent(
                priorDisplayState: .idle,
                newDisplayState: .waiting
            ) == .waitingEntered)
        // First event ever seen for a pane (no prior state) still announces.
        #expect(
            reducer.announcementIntent(
                priorDisplayState: nil,
                newDisplayState: .waiting
            ) == .waitingEntered)
        // Consecutive waiting events dedupe to silence.
        #expect(
            reducer.announcementIntent(
                priorDisplayState: .waiting,
                newDisplayState: .waiting
            ) == .none)
        // Leaving waiting is silent.
        #expect(
            reducer.announcementIntent(
                priorDisplayState: .waiting,
                newDisplayState: .thinking
            ) == .none)
    }

    @Test(arguments: [
        (AgentKind.grok, AgentExecutionState.thinking, AgentState.thinking, true),
        (.hermes, .thinking, .thinking, true),
        (.claudeCode, .thinking, .thinking, false),
        (.grok, .waiting, .waiting, false),
        (.hermes, .waiting, .waiting, false),
    ])
    func identityWaitingClearsStickyThinking(kind: AgentKind, execution: AgentExecutionState, display: AgentState, expected: Bool) {
        #expect(
            reducer.shouldApplyVisibleTextState(
                detectedState: .waiting, liveAgentKind: kind, liveExecutionState: execution, liveDisplayState: display) == expected)
    }
}

extension VisibleTextAgentStateReducerTests {
    private struct KindCorrectionCase {
        let detected: AgentKind?
        let authoritative: Bool
        let live: AgentKind
        let expected: AgentKind?
        let state: AgentState
        let execution: AgentExecutionState
        let appliesState: Bool
    }

    @Test(
        arguments: [
            KindCorrectionCase(
                detected: .grok, authoritative: false, live: .codex, expected: nil, state: .thinking, execution: .thinking,
                appliesState: false),
            KindCorrectionCase(
                detected: .grok, authoritative: false, live: .claudeCode, expected: nil, state: .thinking, execution: .thinking,
                appliesState: false),
            KindCorrectionCase(
                detected: .grok, authoritative: false, live: .shell, expected: .grok, state: .thinking, execution: .idle, appliesState: true
            ),
            KindCorrectionCase(
                detected: .codex, authoritative: true, live: .grok, expected: .codex, state: .thinking, execution: .thinking,
                appliesState: false),
            KindCorrectionCase(
                detected: .openCode, authoritative: true, live: .grok, expected: .openCode, state: .thinking, execution: .thinking,
                appliesState: false),
            KindCorrectionCase(
                detected: .claudeCode, authoritative: true, live: .grok, expected: .claudeCode, state: .thinking, execution: .thinking,
                appliesState: false),
            KindCorrectionCase(
                detected: .pi, authoritative: true, live: .grok, expected: .pi, state: .thinking, execution: .thinking, appliesState: false),
            KindCorrectionCase(
                detected: .hermes, authoritative: true, live: .grok, expected: .hermes, state: .thinking, execution: .thinking,
                appliesState: false),
            KindCorrectionCase(
                detected: .generic, authoritative: true, live: .grok, expected: .generic, state: .thinking, execution: .thinking,
                appliesState: false),
            KindCorrectionCase(
                detected: .grok, authoritative: true, live: .claudeCode, expected: .grok, state: .thinking, execution: .thinking,
                appliesState: false),
            KindCorrectionCase(
                detected: .hermes, authoritative: true, live: .claudeCode, expected: .hermes, state: .thinking, execution: .thinking,
                appliesState: false),
            KindCorrectionCase(
                detected: .codex, authoritative: false, live: .grok, expected: nil, state: .thinking, execution: .thinking,
                appliesState: false),
            KindCorrectionCase(
                detected: .openCode, authoritative: false, live: .grok, expected: nil, state: .thinking, execution: .thinking,
                appliesState: false),
            KindCorrectionCase(
                detected: .claudeCode, authoritative: false, live: .grok, expected: nil, state: .thinking, execution: .thinking,
                appliesState: false),
            KindCorrectionCase(
                detected: .pi, authoritative: false, live: .grok, expected: nil, state: .thinking, execution: .thinking, appliesState: false
            ),
            KindCorrectionCase(
                detected: .hermes, authoritative: false, live: .grok, expected: nil, state: .thinking, execution: .thinking,
                appliesState: false),
            KindCorrectionCase(
                detected: .claudeCode, authoritative: false, live: .codex, expected: nil, state: .thinking, execution: .thinking,
                appliesState: false),
            KindCorrectionCase(
                detected: .claudeCode, authoritative: false, live: .shell, expected: .claudeCode, state: .thinking, execution: .idle,
                appliesState: true),
            KindCorrectionCase(
                detected: nil, authoritative: false, live: .codex, expected: nil, state: .output, execution: .thinking, appliesState: true),
            KindCorrectionCase(
                detected: nil, authoritative: false, live: .claudeCode, expected: nil, state: .thinking, execution: .thinking,
                appliesState: false),
            KindCorrectionCase(
                detected: .claudeCode, authoritative: false, live: .openCode, expected: nil, state: .thinking, execution: .thinking,
                appliesState: false),
        ])
    private func kindCorrection(scenario: KindCorrectionCase) {
        let detected = scenario.detected
        let authoritative = scenario.authoritative
        let live = scenario.live
        let expected = scenario.expected
        let state = scenario.state
        let execution = scenario.execution
        let appliesState = scenario.appliesState
        #expect(
            reducer.agentKindCorrection(detectedAgentKind: detected, detectedKindIsAuthoritative: authoritative, liveAgentKind: live)
                == expected)
        let decision = reducer.visibleTextDecision(
            detectedState: state, detectedAgentKind: detected, detectedKindIsAuthoritative: authoritative,
            liveAgentKind: live, liveExecutionState: execution, liveDisplayState: AgentState(executionState: execution),
            terminalIsActiveForAttention: true
        )
        #expect(decision.agentKind == expected)
        #expect(decision.shouldApplyState == appliesState)
        #expect(decision.shouldApply == (appliesState || expected != nil))
    }
}
