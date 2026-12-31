import AppKit
@testable import AwesoMuxCore
import Foundation
import Testing
@testable import awesoMux

extension CodexHookAuthorityViewTests {
    @Test("legacy input does not reparse an unchanged acknowledged frame")
    func legacyInputDoesNotRearmCachedFrame() {
        let fixture = makeFixture(shellActivity: .idle)
        let approval = "Would you like to run the following command?\n› 1. Yes, proceed\n2. No, and tell Codex what to do differently"
        fixture.view.applyVisibleAgentSample(
            approval, agentText: approval, now: 100, liveAgentKind: .codex, foregroundCommand: "codex", foregroundIncarnation: incarnation)
        #expect(fixture.store.selectedSession?.agentState == .needsAttention)
        fixture.view.markNeedsAttentionPromptAnswered()
        #expect(fixture.store.selectedSession?.attentionReason == nil)
        fixture.view.applyVisibleAgentSample(
            approval, agentText: approval, now: 103, liveAgentKind: .codex, foregroundCommand: "codex", foregroundIncarnation: incarnation)
        #expect(fixture.store.selectedSession?.attentionReason == nil)
    }

    @Test("blocked unchanged samples do not refresh activity but remain eligible for detection")
    func blockedSampleDoesNotInventActivity() {
        let fixture = makeFixture(shellActivity: .idle)
        let state = fixture.view.terminalEventState
        state.hasObservedAgentActivity = true
        ageActivity(in: fixture)
        fixture.view.applyVisibleAgentSample(
            questionText, agentText: questionText, now: 100, liveAgentKind: .codex, foregroundCommand: nil, foregroundIncarnation: nil)
        #expect(fixture.store.selectedSession?.activePane?.lastAgentStateChangeAt != .distantPast)
        for now in [111.0, 122.0] {
            // Make the existing coarsening interval eligible without a real-time wait or a production clock seam.
            ageActivity(in: fixture)
            fixture.view.applyVisibleAgentSample(
                questionText, agentText: questionText, now: now, liveAgentKind: .codex, foregroundCommand: nil, foregroundIncarnation: nil)
            #expect(fixture.store.selectedSession?.activePane?.lastAgentStateChangeAt == .distantPast)
            #expect(state.lastDetectedVisibleText.isEmpty)
        }
        fixture.view.applyVisibleAgentSample(
            questionText, agentText: questionText, now: 133, liveAgentKind: .codex, foregroundCommand: "codex",
            foregroundIncarnation: incarnation)
        #expect(fixture.store.selectedSession?.attentionReason == .userInputRequired)
    }

    @Test("raw text can return to an evaluated frame after a blocked observation")
    func rawReversionIsObserved() {
        let fixture = makeFixture(shellActivity: .idle)
        fixture.view.terminalEventState.hasObservedAgentActivity = true
        let composer = "› Ask Codex to do anything\nGPT-6.1-Sol low · ~\n← for agents · ? for shortcuts"
        fixture.view.applyVisibleAgentSample(
            composer, agentText: composer, now: 100, liveAgentKind: .codex, foregroundCommand: "codex", foregroundIncarnation: incarnation)
        fixture.view.applyVisibleAgentSample(
            "Loading", agentText: "Loading", now: 101, liveAgentKind: .codex, foregroundCommand: nil, foregroundIncarnation: nil)
        #expect(fixture.view.terminalEventState.lastAccessibilityReportedVisibleText == "Loading")
        ageActivity(in: fixture)
        fixture.view.applyVisibleAgentSample(
            composer, agentText: composer, now: 102, liveAgentKind: .codex, foregroundCommand: "codex", foregroundIncarnation: incarnation)
        #expect(fixture.view.terminalEventState.lastAccessibilityReportedVisibleText == composer)
        #expect(fixture.store.selectedSession?.activePane?.lastAgentStateChangeAt != .distantPast)
    }

    @Test("explicit dismissal does not rearm an unchanged question")
    func explicitDismissalRetainsItsBoundary() {
        let fixture = makeFixture(shellActivity: .idle)
        fixture.view.applyVisibleAgentSample(
            questionText, agentText: questionText, now: 100, liveAgentKind: .codex, foregroundCommand: "codex",
            foregroundIncarnation: incarnation)
        fixture.store.acknowledgeAllSessions()
        fixture.view.applyVisibleAgentSample(
            questionText, agentText: questionText, now: 103, liveAgentKind: .codex, foregroundCommand: "codex",
            foregroundIncarnation: incarnation)
        #expect(fixture.store.selectedSession?.attentionReason == nil)
        #expect(fixture.store.selectedSession?.unreadNotificationCount == 0)
        fixture.view.markNeedsAttentionPromptAnswered()
        fixture.view.applyAgentRuntimeEvent(
            AgentRuntimeEvent(source: .codex, attentionReason: .permissionPrompt, phase: .notification, eventID: "after-dismissal"))
        #expect(fixture.store.selectedSession?.attentionReason == .permissionPrompt)
    }

    @Test("a removed pane cannot redirect samples or input acknowledgment to its sibling")
    func removedPaneDoesNotTouchSibling() {
        let fixture = makeFixture(shellActivity: .idle)
        let sibling = TerminalPane(
            title: "sibling", workingDirectory: "/tmp", agentKind: .shell,
            attentionReason: .permissionPrompt, unreadNotificationCount: 1, executionPlan: .local)
        fixture.store.mutableGroups[0].sessions[0].layout = .pane(sibling)
        fixture.store.mutableGroups[0].sessions[0].activePaneID = sibling.id
        ageActivity(in: fixture)
        fixture.view.terminalEventState.hasObservedAgentActivity = true
        fixture.view.applyVisibleAgentSample(
            questionText, agentText: questionText, now: 100, liveAgentKind: .codex, foregroundCommand: "codex",
            foregroundIncarnation: incarnation)
        fixture.view.applyDetectedAgentOutput(AgentOutputDetection(state: .needsAttention, codexUI: .question))
        fixture.view.markNeedsAttentionPromptAnswered()
        #expect(fixture.store.selectedSession?.activePane?.agentKind == .shell)
        #expect(fixture.store.selectedSession?.attentionReason == .permissionPrompt)
        #expect(fixture.store.selectedSession?.unreadNotificationCount == 1)
        #expect(fixture.store.selectedSession?.activePane?.lastAgentStateChangeAt == .distantPast)
    }

    @Test("question editing cannot answer an existing permission request")
    func questionEditingPreservesPermission() {
        let fixture = makeFixture(shellActivity: .idle)
        _ = fixture.store.applyAgentRuntimeEvent(
            AgentRuntimeEvent(source: .codex, attentionReason: .permissionPrompt, phase: .notification),
            to: fixture.session.id, paneID: fixture.pane.id, terminalIsFocused: true)
        fixture.view.updateCodexQuestion(
            AgentOutputDetection(state: .needsAttention, codexUI: .question), foregroundIncarnation: incarnation)
        #expect(fixture.store.selectedSession?.attentionReason == .permissionPrompt)
        fixture.view.markNeedsAttentionPromptAnswered()
        #expect(fixture.store.selectedSession?.attentionReason == .permissionPrompt)
    }

    @Test("a static viewport skipped during the hook window is evaluated after expiry")
    func staticQuestionRetriesAfterHookWindow() {
        let state = GhosttySurfaceTerminalEventState()
        state.lastRuntimeEventAppliedAt = 100
        #expect(!state.consumeVisibleTextForDetection("question", now: 101, liveAgentKind: .codex))
        #expect(state.lastDetectedVisibleText.isEmpty)
        #expect(state.consumeVisibleTextForDetection("question", now: 103, liveAgentKind: .codex))
        #expect(!state.consumeVisibleTextForDetection("question", now: 104, liveAgentKind: .codex))
        #expect(state.hasUnevaluatedVisibleText("question", liveAgentKind: .codex, foregroundIncarnation: incarnation))
        #expect(state.consumeVisibleTextForDetection("question", now: 104, liveAgentKind: .codex, foregroundIncarnation: incarnation))
        #expect(!state.consumeVisibleTextForDetection("question", now: 105, liveAgentKind: .codex, foregroundIncarnation: incarnation))
        let kindState = GhosttySurfaceTerminalEventState()
        #expect(kindState.consumeVisibleTextForDetection("question", now: 100, liveAgentKind: .shell))
        #expect(kindState.consumeVisibleTextForDetection("question", now: 101, liveAgentKind: .codex))
    }

    @Test("question input and unknown UI do not answer a question")
    func questionNotesNavigationIsNotAnAnswer() {
        let fixture = makeFixture(shellActivity: .idle)
        let question = AgentOutputDetection(state: .needsAttention, codexUI: .question)
        fixture.view.applyDetectedAgentOutput(question)
        fixture.view.updateCodexQuestion(question, foregroundIncarnation: incarnation)
        fixture.view.markNeedsAttentionPromptAnswered()
        #expect(fixture.store.selectedSession?.attentionReason == .userInputRequired)
        fixture.view.updateCodexQuestion(nil, foregroundIncarnation: incarnation)
        fixture.view.markNeedsAttentionPromptAnswered()
        #expect(fixture.store.selectedSession?.attentionReason == .userInputRequired)
    }

    @Test("same-process normal UI resolves only the observed question")
    func questionResponseReleasesAttention() throws {
        let fixture = makeFixture(shellActivity: .idle)
        let question = AgentOutputDetection(state: .needsAttention, codexUI: .question)
        fixture.view.applyDetectedAgentOutput(question)
        fixture.view.updateCodexQuestion(question, foregroundIncarnation: incarnation)
        let composer = try #require(
            AgentOutputDetector().detectedOutput(
                in: "› Ask Codex to do anything\nGPT-6.1-Sol low · ~\n← for agents · ? for shortcuts    ⚠ 2 warnings · f2 to view",
                liveAgentKind: .codex))
        let state = fixture.view.terminalEventState
        if state.consumeVisibleTextForDetection("composer", now: 100, liveAgentKind: .codex, foregroundIncarnation: nil) {
            fixture.view.updateCodexQuestion(composer, foregroundIncarnation: nil)
        }
        #expect(fixture.store.selectedSession?.attentionReason == .userInputRequired)
        #expect(state.hasUnevaluatedVisibleText("composer", liveAgentKind: .codex, foregroundIncarnation: incarnation))
        if state.consumeVisibleTextForDetection("composer", now: 101, liveAgentKind: .codex, foregroundIncarnation: incarnation) {
            fixture.view.updateCodexQuestion(composer, foregroundIncarnation: incarnation)
        }
        #expect(fixture.store.selectedSession?.attentionReason == nil)
        #expect(fixture.store.selectedSession?.agentExecutionState == .thinking)

        fixture.view.applyDetectedAgentOutput(question)
        fixture.view.updateCodexQuestion(question, foregroundIncarnation: incarnation)
        fixture.view.updateCodexQuestion(question, foregroundIncarnation: nil)
        fixture.view.updateCodexQuestion(composer, foregroundIncarnation: incarnation)
        #expect(fixture.store.selectedSession?.attentionReason == nil)

        fixture.view.applyDetectedAgentOutput(question)
        if state.consumeVisibleTextForDetection("question", now: 102, liveAgentKind: .codex, foregroundIncarnation: nil) {
            fixture.view.updateCodexQuestion(question, foregroundIncarnation: nil)
        }
        #expect(state.hasUnevaluatedVisibleText("question", liveAgentKind: .codex, foregroundIncarnation: incarnation))
        if state.consumeVisibleTextForDetection("question", now: 103, liveAgentKind: .codex, foregroundIncarnation: incarnation) {
            fixture.view.updateCodexQuestion(question, foregroundIncarnation: incarnation)
        }
        fixture.view.updateCodexQuestion(composer, foregroundIncarnation: incarnation)
        #expect(fixture.store.selectedSession?.attentionReason == nil)

        fixture.view.applyDetectedAgentOutput(question)
        fixture.view.updateCodexQuestion(question, foregroundIncarnation: incarnation)
        fixture.view.updateCodexQuestion(composer, foregroundIncarnation: AgentForegroundIncarnation(pid: 124, startedAt: 457))
        #expect(fixture.store.selectedSession?.attentionReason == .userInputRequired)
        #expect(fixture.view.terminalEventState.codexQuestion == nil)
    }
}
