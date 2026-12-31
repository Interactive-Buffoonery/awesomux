import AwesoMuxBridgeProtocol
import Foundation
import Testing
@testable import AwesoMuxCore

@Suite("AgentRuntimeEventReducer")
struct AgentRuntimeEventReducerTests {
    @Test("dedupe and staleness are scoped by pane")
    func dedupeAndStalenessArePaneScoped() throws {
        let firstPane = TerminalPane(title: "a", workingDirectory: "~", agentKind: .shell, executionPlan: .local)
        let secondPane = TerminalPane(title: "b", workingDirectory: "~", agentKind: .shell, executionPlan: .local)
        let session = TerminalSession(
            title: "split",
            workingDirectory: "~",
            layout: .split(
                TerminalSplit(
                    orientation: .vertical,
                    first: .pane(firstPane),
                    second: .pane(secondPane)
                )),
            activePaneID: firstPane.id
        )
        let firstPaneID = firstPane.id
        let secondPaneID = secondPane.id
        let timestamp = Date(timeIntervalSince1970: 10)
        let event = AgentRuntimeEvent(
            source: .claudeCode,
            state: .thinking,
            eventID: "same",
            timestamp: timestamp
        )
        var reducer = AgentRuntimeEventReducer()

        #expect(
            reducer.decision(
                for: event,
                currentSession: session,
                paneID: firstPaneID,
                terminalIsFocused: false,
                now: Date(timeIntervalSince1970: 11)
            ) != nil)
        #expect(
            reducer.decision(
                for: event,
                currentSession: session,
                paneID: firstPaneID,
                terminalIsFocused: false,
                now: Date(timeIntervalSince1970: 11)
            ) == nil)
        #expect(
            reducer.decision(
                for: event,
                currentSession: session,
                paneID: secondPaneID,
                terminalIsFocused: false,
                now: Date(timeIntervalSince1970: 11)
            ) != nil)
    }

    @Test("future timestamps are clamped so later wall-clock events can apply")
    func futureTimestampsAreClamped() throws {
        let session = TerminalSession(title: "shell", workingDirectory: "~", agentKind: .shell)
        let paneID = session.activePaneID
        var reducer = AgentRuntimeEventReducer()
        let now = Date(timeIntervalSince1970: 100)

        _ = reducer.decision(
            for: AgentRuntimeEvent(
                source: .claudeCode,
                state: .thinking,
                eventID: "future",
                timestamp: Date(timeIntervalSince1970: 10_000)
            ),
            currentSession: session,
            paneID: paneID,
            terminalIsFocused: false,
            now: now
        )

        #expect(reducer.stateByPaneID[paneID]?.lastAppliedTimestamp == now)
        #expect(
            reducer.decision(
                for: AgentRuntimeEvent(
                    source: .claudeCode,
                    state: .running,
                    eventID: "later",
                    timestamp: Date(timeIntervalSince1970: 101)
                ),
                currentSession: session,
                paneID: paneID,
                terminalIsFocused: false,
                now: Date(timeIntervalSince1970: 101)
            ) != nil)
    }

    @Test("a late session end cannot terminate a restarted ended lifecycle")
    func lateSessionEndCannotTerminateRestartedEndedLifecycle() throws {
        let session = TerminalSession(title: "claude", workingDirectory: "~", agentKind: .claudeCode)
        let paneID = session.activePaneID
        var reducer = AgentRuntimeEventReducer()

        func decide(_ phase: AgentRuntimePhase, state: AgentExecutionState, timestamp: TimeInterval, now: TimeInterval)
            -> AgentRuntimeEventReducer.Decision?
        {
            let event = AgentRuntimeEvent(
                source: .claudeCode, executionState: state, phase: phase, timestamp: Date(timeIntervalSince1970: timestamp))
            return reducer.decision(
                for: event, currentSession: session, paneID: paneID, terminalIsFocused: false, now: Date(timeIntervalSince1970: now))
        }

        #expect(decide(.sessionEnd, state: .idle, timestamp: 10, now: 10) != nil)
        #expect(decide(.sessionStart, state: .idle, timestamp: 20, now: 20) != nil)
        #expect(decide(.sessionEnd, state: .idle, timestamp: 25, now: 20) == nil)
        #expect(!reducer.suppressesHeuristicState(for: paneID))
        #expect(decide(.stop, state: .waiting, timestamp: 30, now: 30) != nil)
        #expect(decide(.sessionEnd, state: .idle, timestamp: 30, now: 30) != nil)
        #expect(reducer.suppressesHeuristicState(for: paneID))
    }
}
