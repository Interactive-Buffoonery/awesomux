import AwesoMuxBridgeProtocol
import Foundation
import Testing
@testable import AwesoMuxCore

@Suite("AgentRuntimeEventReducer edge cases")
struct AgentRuntimeEventReducerEdgeTests {
    @Test(arguments: [AgentKind.openCode, .claudeCode])
    func promptSubmitClearsUnreadRaisedByBackgroundTurnEnd(kind: AgentKind) throws {
        var session = TerminalSession(title: "opencode", workingDirectory: "~", agentKind: kind)
        let paneID = session.activePaneID
        seedExecutionState(&session, paneID: paneID, .thinking)
        var reducer = AgentRuntimeEventReducer()

        let stopResult = reducer.decision(
            for: AgentRuntimeEvent(
                source: kind == .openCode ? .openCode : .claudeCode,
                executionState: .waiting,
                phase: .stop,
                eventID: "stop",
                timestamp: Date(timeIntervalSince1970: 10)
            ),
            currentSession: session,
            paneID: paneID,
            terminalIsFocused: false,
            now: Date(timeIntervalSince1970: 11)
        )
        let stop = try #require(stopResult)
        #expect(stop.update.unreadNotificationDelta == 1)
        _ = WorkspaceAttentionReducer.updatePane(
            &session, paneID: paneID, update: stop.update, now: Date(timeIntervalSince1970: 11)
        )
        #expect(session.unreadNotificationCount == 1)

        let submitResult = reducer.decision(
            for: AgentRuntimeEvent(
                source: kind == .openCode ? .openCode : .claudeCode,
                executionState: .thinking,
                phase: .promptSubmit,
                eventID: "submit",
                timestamp: Date(timeIntervalSince1970: 20)
            ),
            currentSession: session,
            paneID: paneID,
            terminalIsFocused: true,
            now: Date(timeIntervalSince1970: 21)
        )
        let submit = try #require(submitResult)
        #expect(submit.update.clearsUnreadNotifications)
        _ = WorkspaceAttentionReducer.updatePane(
            &session, paneID: paneID, update: submit.update, now: Date(timeIntervalSince1970: 21)
        )
        #expect(session.unreadNotificationCount == 0)
        #expect(session.agentState == .thinking)
    }

    @Test("nested session prompt submit preserves the parent's pending attention")
    func nestedSessionPromptSubmitPreservesParentAttention() throws {
        var session = TerminalSession(title: "claude", workingDirectory: "~", agentKind: .claudeCode)
        let paneID = session.activePaneID
        seedExecutionState(&session, paneID: paneID, .thinking)
        var reducer = AgentRuntimeEventReducer()

        _ = reducer.decision(
            for: AgentRuntimeEvent(
                source: .claudeCode,
                executionState: .thinking,
                phase: .sessionStart,
                eventID: "parent-start",
                providerSessionID: "parent",
                timestamp: Date(timeIntervalSince1970: 1)
            ),
            currentSession: session,
            paneID: paneID,
            terminalIsFocused: false,
            now: Date(timeIntervalSince1970: 2)
        )
        _ = WorkspaceAttentionReducer.updatePane(
            &session,
            paneID: paneID,
            update: WorkspaceAttentionReducer.SessionUpdate(
                attentionReason: .permissionPrompt,
                unreadNotificationDelta: 1
            ),
            now: Date(timeIntervalSince1970: 3)
        )

        let submitResult = reducer.decision(
            for: AgentRuntimeEvent(
                source: .claudeCode,
                executionState: .thinking,
                phase: .promptSubmit,
                eventID: "child-submit",
                providerSessionID: "child",
                timestamp: Date(timeIntervalSince1970: 4)
            ),
            currentSession: session,
            paneID: paneID,
            terminalIsFocused: false,
            now: Date(timeIntervalSince1970: 5)
        )
        let submit = try #require(submitResult)
        #expect(!submit.update.clearsUnreadNotifications)
        #expect(!submit.update.attentionClearIsAuthoritative)

        _ = WorkspaceAttentionReducer.updatePane(
            &session, paneID: paneID, update: submit.update, now: Date(timeIntervalSince1970: 5)
        )
        #expect(session.attentionReason == .permissionPrompt)
        #expect(session.unreadNotificationCount == 1)
    }

    @Test("tool start authoritatively clears a pending permission prompt")
    func toolStartAuthoritativelyClearsPendingPermissionPrompt() throws {
        var session = TerminalSession(title: "codex", workingDirectory: "~", agentKind: .codex)
        let paneID = session.activePaneID
        seedExecutionState(&session, paneID: paneID, .thinking)
        _ = WorkspaceAttentionReducer.updatePane(
            &session,
            paneID: paneID,
            update: WorkspaceAttentionReducer.SessionUpdate(
                attentionReason: .permissionPrompt,
                unreadNotificationDelta: 1
            ),
            now: Date(timeIntervalSince1970: 3)
        )
        #expect(session.attentionReason == .permissionPrompt)
        var reducer = AgentRuntimeEventReducer()

        let toolStartResult = reducer.decision(
            for: AgentRuntimeEvent(
                source: .codex,
                executionState: .thinking,
                phase: .toolStart,
                eventID: "tool-start",
                timestamp: Date(timeIntervalSince1970: 4)
            ),
            currentSession: session,
            paneID: paneID,
            terminalIsFocused: true,
            now: Date(timeIntervalSince1970: 5)
        )
        let toolStart = try #require(toolStartResult)
        #expect(toolStart.update.attentionClearIsAuthoritative)
        #expect(toolStart.update.clearsUnreadNotifications)

        _ = WorkspaceAttentionReducer.updatePane(
            &session, paneID: paneID, update: toolStart.update, now: Date(timeIntervalSince1970: 5)
        )
        #expect(session.attentionReason == nil)
        #expect(session.unreadNotificationCount == 0)
        #expect(session.needsUserInput == false)
    }
}

extension AgentRuntimeEventReducerEdgeTests {
    @Test("an older tool end preserves a newer permission prompt")
    func olderToolEndPreservesNewerPermissionPrompt() throws {
        var session = TerminalSession(title: "codex", workingDirectory: "~", agentKind: .codex)
        let paneID = session.activePaneID
        seedExecutionState(&session, paneID: paneID, .thinking)
        var reducer = AgentRuntimeEventReducer()

        seedToolStarts(&reducer, session: session, paneID: paneID)

        let promptResult = reducer.decision(
            for: AgentRuntimeEvent(
                source: .codex,
                attentionReason: .permissionPrompt,
                phase: .notification,
                eventID: "prompted-tool",
                timestamp: Date(timeIntervalSince1970: 3)
            ),
            currentSession: session,
            paneID: paneID,
            terminalIsFocused: false,
            now: Date(timeIntervalSince1970: 3)
        )
        let prompt = try #require(promptResult)
        _ = WorkspaceAttentionReducer.updatePane(
            &session, paneID: paneID, update: prompt.update, now: Date(timeIntervalSince1970: 3)
        )

        let backgroundEndResult = reducer.decision(
            for: AgentRuntimeEvent(
                source: .codex,
                executionState: .thinking,
                phase: .toolEnd,
                eventID: "background-tool",
                timestamp: Date(timeIntervalSince1970: 4)
            ),
            currentSession: session,
            paneID: paneID,
            terminalIsFocused: false,
            now: Date(timeIntervalSince1970: 4)
        )
        let backgroundEnd = try #require(backgroundEndResult)
        #expect(!backgroundEnd.update.attentionClearIsAuthoritative)
        #expect(!backgroundEnd.update.clearsUnreadNotifications)

        _ = WorkspaceAttentionReducer.updatePane(
            &session, paneID: paneID, update: backgroundEnd.update, now: Date(timeIntervalSince1970: 4)
        )
        #expect(session.attentionReason == .permissionPrompt)
        #expect(session.unreadNotificationCount == 1)
    }

    private func seedToolStarts(_ reducer: inout AgentRuntimeEventReducer, session: TerminalSession, paneID: TerminalPane.ID) {
        for (eventID, timestamp) in [("background-tool", 1.0), ("prompted-tool", 2.0)] {
            _ = reducer.decision(
                for: AgentRuntimeEvent(
                    source: .codex,
                    executionState: .thinking,
                    phase: .toolStart,
                    eventID: eventID,
                    timestamp: Date(timeIntervalSince1970: timestamp)
                ),
                currentSession: session,
                paneID: paneID,
                terminalIsFocused: false,
                now: Date(timeIntervalSince1970: timestamp)
            )
        }
    }

    private func seedParentSession(_ reducer: inout AgentRuntimeEventReducer, session: TerminalSession, paneID: TerminalPane.ID) {
        _ = reducer.decision(
            for: AgentRuntimeEvent(
                source: .openCode,
                executionState: .thinking,
                phase: .sessionStart,
                eventID: "parent-session-start",
                providerSessionID: "parent",
                timestamp: Date(timeIntervalSince1970: 2)
            ),
            currentSession: session,
            paneID: paneID,
            terminalIsFocused: false,
            now: Date(timeIntervalSince1970: 2)
        )
    }

    @Test("permission reply from another provider session preserves the pending prompt")
    func permissionRepliedFromAnotherSessionPreservesPendingPrompt() throws {
        var session = TerminalSession(title: "opencode", workingDirectory: "~", agentKind: .openCode)
        let paneID = session.activePaneID
        seedExecutionState(&session, paneID: paneID, .thinking)
        var reducer = AgentRuntimeEventReducer()
        seedParentSession(&reducer, session: session, paneID: paneID)
        _ = WorkspaceAttentionReducer.updatePane(
            &session,
            paneID: paneID,
            update: WorkspaceAttentionReducer.SessionUpdate(
                attentionReason: .permissionPrompt,
                unreadNotificationDelta: 1
            ),
            now: Date(timeIntervalSince1970: 3)
        )

        let result = reducer.decision(
            for: AgentRuntimeEvent(
                source: .openCode,
                phase: .permissionReplied,
                eventID: "child-permission-replied",
                providerSessionID: "child",
                timestamp: Date(timeIntervalSince1970: 4)
            ),
            currentSession: session,
            paneID: paneID,
            terminalIsFocused: true,
            now: Date(timeIntervalSince1970: 5)
        )
        let decision = try #require(result)
        #expect(!decision.update.attentionClearIsAuthoritative)
        #expect(!decision.update.clearsUnreadNotifications)

        let toolStart = reducer.decision(
            for: AgentRuntimeEvent(
                source: .openCode,
                executionState: .thinking,
                phase: .toolStart,
                eventID: "parent-tool-start",
                providerSessionID: "parent",
                timestamp: Date(timeIntervalSince1970: 3.999_999)
            ),
            currentSession: session,
            paneID: paneID,
            terminalIsFocused: true,
            now: Date(timeIntervalSince1970: 5)
        )
        let toolStartDecision = try #require(toolStart)
        #expect(toolStartDecision.update.attentionClearIsAuthoritative)
        #expect(toolStartDecision.update.clearsUnreadNotifications)
    }

    @Test(arguments: [
        (AgentExecutionState.waiting, false), (.error, false),
        (.waiting, true), (.error, true),
    ])
    func openCodeFormResolutionClearsOnlyItsOwnPrompt(execution: AgentExecutionState, otherSession: Bool) throws {
        var session = TerminalSession(title: "opencode", workingDirectory: "~", agentKind: .openCode)
        let paneID = session.activePaneID
        var reducer = AgentRuntimeEventReducer()
        let events = [
            AgentRuntimeEvent(
                source: .openCode, executionState: execution, phase: .sessionStart,
                eventID: "root-start", providerSessionID: "root", timestamp: Date(timeIntervalSince1970: 1)),
            AgentRuntimeEvent(
                source: .openCode, attentionReason: .userInputRequired, phase: .notification,
                eventID: "root-form", providerSessionID: "root", timestamp: Date(timeIntervalSince1970: 2)),
            AgentRuntimeEvent(
                source: .openCode, phase: .permissionReplied,
                eventID: "form-resolved", providerSessionID: otherSession ? "other" : "root", timestamp: Date(timeIntervalSince1970: 3)),
            AgentRuntimeEvent(
                source: .openCode, executionState: execution, phase: .stop,
                eventID: "root-status", providerSessionID: "root", timestamp: Date(timeIntervalSince1970: 4)),
        ]
        for (index, event) in events.enumerated() {
            let result = reducer.decision(
                for: event, currentSession: session, paneID: paneID,
                terminalIsFocused: false, now: Date(timeIntervalSince1970: Double(index + 1))
            )
            let decision = try #require(result)
            if event.phase == .permissionReplied {
                #expect(decision.update.attentionClearIsAuthoritative == !otherSession)
                #expect(decision.update.clearsUnreadNotifications == !otherSession)
            }
            _ = WorkspaceAttentionReducer.updatePane(
                &session, paneID: paneID, update: decision.update, now: Date(timeIntervalSince1970: Double(index + 1))
            )
            if index == 1 {
                #expect(session.attentionReason == .userInputRequired)
                #expect(session.unreadNotificationCount == 1)
            } else if index >= 2 {
                #expect(session.attentionReason == (otherSession ? .userInputRequired : nil))
                #expect(session.layout.pane(id: paneID)?.agentExecutionState == execution)
                if index == 2 {
                    #expect(session.unreadNotificationCount == (otherSession ? 1 : 0))
                }
            }
        }
    }
}
