import Foundation
import Testing
@testable import AwesoMuxCore

@Suite struct WorkspaceNotificationTrackerTests {
    private struct NotificationCase {
        let selected: Bool
        let active: Bool
        let initialState: AgentState
        let state: AgentState
        let initialUnread: Int
        let delta: Int
        let turnDone: Bool
        let focusedTurnDone: Bool
        let outputAttention: Bool
        let muted: Bool
        let expected: [WorkspaceNotificationEvent.Kind]
    }

    @Test(arguments: [
        NotificationCase(
            selected: false, active: true, initialState: AgentState.running, state: AgentState.needsAttention, initialUnread: 0, delta: 1,
            turnDone: false, focusedTurnDone: false, outputAttention: true, muted: false,
            expected: [WorkspaceNotificationEvent.Kind.needsAttention]
        ),
        NotificationCase(
            selected: true, active: true, initialState: .idle, state: .needsAttention, initialUnread: 0, delta: 1, turnDone: false,
            focusedTurnDone: false, outputAttention: true, muted: false, expected: []),
        NotificationCase(
            selected: false, active: true, initialState: .waiting, state: .waiting, initialUnread: 0, delta: 1, turnDone: true,
            focusedTurnDone: false, outputAttention: true, muted: false, expected: [.turnDone]),
        NotificationCase(
            selected: false, active: true, initialState: .waiting, state: .waiting, initialUnread: 0, delta: 1, turnDone: false,
            focusedTurnDone: false, outputAttention: true, muted: false, expected: []),
        NotificationCase(
            selected: true, active: true, initialState: .waiting, state: .waiting, initialUnread: 0, delta: 1, turnDone: true,
            focusedTurnDone: false, outputAttention: true, muted: false, expected: []),
        NotificationCase(
            selected: true, active: true, initialState: .waiting, state: .waiting, initialUnread: 0, delta: 1, turnDone: true,
            focusedTurnDone: true, outputAttention: true, muted: false, expected: [.turnDone]),
        NotificationCase(
            selected: true, active: false, initialState: .idle, state: .needsAttention, initialUnread: 0, delta: 1, turnDone: false,
            focusedTurnDone: false, outputAttention: true, muted: false, expected: [.needsAttention]),
        NotificationCase(
            selected: false, active: true, initialState: .needsAttention, state: .needsAttention, initialUnread: 1, delta: 0,
            turnDone: false, focusedTurnDone: false, outputAttention: true, muted: false, expected: []),
        NotificationCase(
            selected: false, active: false, initialState: .idle, state: .needsAttention, initialUnread: 0, delta: 1, turnDone: false,
            focusedTurnDone: false, outputAttention: false, muted: false, expected: []),
        NotificationCase(
            selected: false, active: false, initialState: .idle, state: .needsAttention, initialUnread: 0, delta: 1, turnDone: false,
            focusedTurnDone: false, outputAttention: true, muted: true, expected: []),
        NotificationCase(
            selected: false, active: false, initialState: .waiting, state: .waiting, initialUnread: 0, delta: 1, turnDone: true,
            focusedTurnDone: false, outputAttention: true, muted: true, expected: []),
    ])
    private func notificationGating(scenario: NotificationCase) {
        let selected = scenario.selected
        let active = scenario.active
        let initialState = scenario.initialState
        let state = scenario.state
        let initialUnread = scenario.initialUnread
        let delta = scenario.delta
        let turnDone = scenario.turnDone
        let focusedTurnDone = scenario.focusedTurnDone
        let outputAttention = scenario.outputAttention
        let muted = scenario.muted
        let expected = scenario.expected
        let paneID = TerminalPane.ID()
        let session = makeSession(
            title: "agent", state: initialState,
            unreadNotificationCount: initialUnread, notificationsMuted: muted, paneID: paneID)
        var tracker = WorkspaceNotificationTracker(groups: [SessionGroup(name: "awesoMux", sessions: [session])])
        let updated = makeSession(
            id: session.id, title: "agent", state: state,
            unreadNotificationCount: initialUnread + delta, notificationsMuted: muted, paneID: paneID)
        let events = tracker.notificationEvents(
            afterUpdating: [SessionGroup(name: "awesoMux", sessions: [updated])],
            selectedSessionID: selected ? session.id : nil, isAppActive: active,
            outputMarksNeedsAttention: outputAttention, notifyOnTurnDone: turnDone,
            turnDoneAlertsWhenFocused: focusedTurnDone
        )
        #expect(events.map(\.kind) == expected)
        if let kind = expected.first {
            #expect(
                events == [
                    WorkspaceNotificationEvent(
                        sessionID: session.id, title: "agent", groupName: "awesoMux",
                        workingDirectory: "~", agentKind: .claudeCode, unreadNotificationCount: initialUnread + delta, kind: kind)
                ])
        }
    }

    @Test(arguments: [
        (["Work"], ["~/Development/awesomux/"], ["awesomux"]),
        (["awesoMux"], ["~"], ["awesoMux"]),
        (["awesoMux"], [FileManager.default.homeDirectoryForCurrentUser.path], ["awesoMux"]),
        (["Work", "Work"], ["~/client-a/web", "~/client-b/web"], ["client-a/web", "client-b/web"]),
        (["Work", "Scratch"], ["~/web", "~/web"], ["Work · web", "Scratch · web"]),
        (["Work", "Work"], ["~/web", "~/web"], ["Work · web (1 of 2)", "Work · web (2 of 2)"]),
    ])
    func displayContexts(groupNames: [String], paths: [String], expected: [String]) {
        let sessions = paths.map { makeSession(title: "agent", workingDirectory: $0) }
        var groups: [SessionGroup] = []
        for (index, name) in groupNames.enumerated() {
            if let existing = groups.firstIndex(where: { $0.name == name }) {
                groups[existing].sessions.append(sessions[index])
            } else {
                groups.append(SessionGroup(name: name, sessions: [sessions[index]]))
            }
        }
        let contexts = WorkspaceNotificationEvent.displayContextsBySessionID(in: groups)
        #expect(sessions.map { contexts[$0.id] } == expected.map(Optional.some))
    }

    func bumpUnread(_ pane: TerminalPane) -> TerminalPane {
        TerminalPane(
            id: pane.id,
            title: pane.title,
            workingDirectory: pane.workingDirectory,
            agentKind: pane.agentKind,
            agentExecutionState: pane.agentExecutionState,
            attentionReason: pane.attentionReason,
            unreadNotificationCount: pane.unreadNotificationCount + 1,
            executionPlan: .local
        )
    }

    func makeSplitSession(
        id: TerminalSession.ID = TerminalSession.ID(),
        first: TerminalPane,
        second: TerminalPane
    ) -> TerminalSession {
        TerminalSession(
            id: id,
            title: "split",
            workingDirectory: "~",
            layout: .split(
                TerminalSplit(
                    orientation: .vertical,
                    first: .pane(first),
                    second: .pane(second)
                ))
        )
    }

    func makeSession(
        id: TerminalSession.ID = TerminalSession.ID(),
        title: String,
        state: AgentState = .idle,
        unreadNotificationCount: Int = 0,
        workingDirectory: String = "~",
        notificationsMuted: Bool = false,
        paneID: TerminalPane.ID? = nil
    ) -> TerminalSession {
        // Per-pane baselines key off pane.id. A test that mutates the SAME pane
        // across successive tracker passes (e.g. mute → unmute) must pin the
        // pane id, or each makeSession call mints a fresh random pane and the
        // baseline never carries over. Default stays fresh for the common case.
        let layout: TerminalPaneLayout? = paneID.map { paneID in
            .pane(
                TerminalPane(
                    id: paneID,
                    title: title,
                    workingDirectory: workingDirectory,
                    agentKind: .claudeCode,
                    agentState: state,
                    unreadNotificationCount: unreadNotificationCount,
                    executionPlan: .local
                ))
        }
        return TerminalSession(
            id: id,
            title: title,
            workingDirectory: workingDirectory,
            notificationsMuted: notificationsMuted,
            agentKind: .claudeCode,
            agentState: state,
            unreadNotificationCount: unreadNotificationCount,
            layout: layout
        )
    }
}
