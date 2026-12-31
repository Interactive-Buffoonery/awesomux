import Foundation
import Testing
@testable import AwesoMuxCore

extension WorkspaceNotificationTrackerTests {
    @Test(arguments: [false, true])
    func testEmitsAgainAfterNotificationsAreAcknowledged(removed: Bool) {
        let paneID = TerminalPane.ID()
        let session = makeSession(title: "agent", paneID: paneID)
        var tracker = WorkspaceNotificationTracker(groups: [
            SessionGroup(name: "awesoMux", sessions: [session])
        ])

        let firstAttentionSession = makeSession(
            id: session.id,
            title: "agent",
            state: .needsAttention,
            unreadNotificationCount: 1, paneID: paneID
        )
        #expect(
            tracker.notificationEvents(
                afterUpdating: [
                    SessionGroup(name: "awesoMux", sessions: [firstAttentionSession])
                ],
                selectedSessionID: nil
            ).count == 1)

        let acknowledgedSession = makeSession(
            id: session.id,
            title: "agent",
            state: .running,
            unreadNotificationCount: 0, paneID: paneID
        )
        #expect(
            tracker.notificationEvents(
                afterUpdating: removed
                    ? []
                    : [
                        SessionGroup(name: "awesoMux", sessions: [acknowledgedSession])
                    ],
                selectedSessionID: session.id
            ).isEmpty)

        let secondAttentionSession = makeSession(
            id: session.id,
            title: "agent",
            state: .needsAttention,
            unreadNotificationCount: 1, paneID: paneID
        )
        let groups = [SessionGroup(name: "awesoMux", sessions: [secondAttentionSession])]
        let events = tracker.notificationEvents(afterUpdating: groups, selectedSessionID: nil)
        #expect(events.map(\.kind) == [.needsAttention])
        #expect(events.map(\.sessionID) == [session.id])
        #expect(tracker.notificationEvents(afterUpdating: groups, selectedSessionID: nil).isEmpty)
    }

    @Test func testDoesNotReEmitInterruptiveAfterDeliveryWhenFocusFlaps() {
        // Once the deferred banner has fired, repeated focus toggles should
        // not spam additional notifications for the same attention episode.
        let session = makeSession(title: "agent")
        var tracker = WorkspaceNotificationTracker(groups: [
            SessionGroup(name: "awesoMux", sessions: [session])
        ])

        let attentionSession = makeSession(
            id: session.id,
            title: "agent",
            state: .needsAttention,
            unreadNotificationCount: 1
        )

        // Fire the initial deferred banner via attended → unattended.
        #expect(
            tracker.notificationEvents(
                afterUpdating: [SessionGroup(name: "awesoMux", sessions: [attentionSession])],
                selectedSessionID: session.id,
                isAppActive: true
            ).isEmpty)
        let firstFire = tracker.notificationEvents(
            afterUpdating: [SessionGroup(name: "awesoMux", sessions: [attentionSession])],
            selectedSessionID: session.id,
            isAppActive: false
        )
        #expect(
            firstFire == [
                WorkspaceNotificationEvent(
                    sessionID: session.id,
                    title: "agent",
                    groupName: "awesoMux",
                    workingDirectory: "~",
                    agentKind: .claudeCode,
                    unreadNotificationCount: 1
                )
            ])

        // User comes back, looks away again — same count, baseline now
        // matches current. No new event.
        #expect(
            tracker.notificationEvents(
                afterUpdating: [SessionGroup(name: "awesoMux", sessions: [attentionSession])],
                selectedSessionID: session.id,
                isAppActive: true
            ).isEmpty)
        #expect(
            tracker.notificationEvents(
                afterUpdating: [SessionGroup(name: "awesoMux", sessions: [attentionSession])],
                selectedSessionID: session.id,
                isAppActive: false
            ).isEmpty)
    }

    @Test func testNotificationSubtitleSanitizesDynamicDetails() {
        let event = WorkspaceNotificationEvent(
            sessionID: TerminalSession.ID(),
            title: "agent\u{202E}",
            displayContext: "web\u{200B}",
            agentKind: .claudeCode,
            unreadNotificationCount: 1
        )

        #expect(event.notificationSubtitle(showWorkspaceDetails: true) == "agent · web")
    }

    @Test(arguments: [false, true])
    func testMutedWorkspaceSwallowsBannerRatherThanDeferringToUnmute(newAttention: Bool) {
        // Mute advances the baseline, so unmuting later must not burst-fire a
        // banner for attention that arrived while muted (INT-598). Pin the pane
        // id: the baseline is per-pane, so the same pane must persist across the
        // mute → unmute passes for the baseline to carry over.
        let paneID = TerminalPane.ID()
        let session = makeSession(title: "agent", notificationsMuted: true, paneID: paneID)
        var tracker = WorkspaceNotificationTracker(groups: [
            SessionGroup(name: "awesoMux", sessions: [session])
        ])

        // The muted step mints its own fresh pane — harmless here, because the
        // muted branch swallows unconditionally and overwrites the baseline for
        // whatever pane it sees. The unmute step below reuses THIS pane's
        // identity, since the per-pane baseline the tracker carries is keyed by
        // pane ID, not session ID (which makeSession preserves but the pane UUID
        // does not).
        let mutedAttentionSession = makeSession(
            id: session.id,
            title: "agent",
            state: .needsAttention,
            unreadNotificationCount: 1,
            notificationsMuted: true,
            paneID: paneID
        )
        #expect(
            tracker.notificationEvents(
                afterUpdating: [
                    SessionGroup(name: "awesoMux", sessions: [mutedAttentionSession])
                ],
                selectedSessionID: nil,
                isAppActive: false
            ).isEmpty)

        // Derive the unmuted session by value-copy + flag flip so the pane UUID
        // carries. A fresh makeSession would mint a new pane, orphaning the
        // muted-era baseline and burst-firing a banner the mute was meant to
        // swallow — the production path mutates one pane in place.
        var unmutedAttentionSession = mutedAttentionSession
        unmutedAttentionSession.notificationsMuted = false
        if newAttention {
            guard case .pane(var pane) = unmutedAttentionSession.layout else {
                Issue.record("expected single-pane layout from makeSession"); return
            }
            pane.unreadNotificationCount = 2
            unmutedAttentionSession.layout = .pane(pane)
        }
        let events = tracker.notificationEvents(
            afterUpdating: [SessionGroup(name: "awesoMux", sessions: [unmutedAttentionSession])],
            selectedSessionID: nil,
            isAppActive: false
        )
        #expect(events.count == (newAttention ? 1 : 0))
        if newAttention { #expect(events.first?.sessionID == session.id) }
    }

    @Test func testMutedSiblingDoesNotSuppressUnmutedWorkspace() {
        let muted = makeSession(title: "muted", notificationsMuted: true)
        let loud = makeSession(title: "loud")
        var tracker = WorkspaceNotificationTracker(groups: [
            SessionGroup(name: "awesoMux", sessions: [muted, loud])
        ])

        let events = tracker.notificationEvents(
            afterUpdating: [
                SessionGroup(
                    name: "awesoMux",
                    sessions: [
                        makeSession(
                            id: muted.id,
                            title: "muted",
                            state: .needsAttention,
                            unreadNotificationCount: 1,
                            notificationsMuted: true
                        ),
                        makeSession(
                            id: loud.id,
                            title: "loud",
                            state: .needsAttention,
                            unreadNotificationCount: 1
                        ),
                    ])
            ],
            selectedSessionID: nil,
            isAppActive: false
        )

        #expect(events.map(\.sessionID) == [loud.id])
    }

    @Test(arguments: [false, true])
    func testNeedsAttentionWinsWhenTurnDonePaneIsEarlierInTreeOrder(needsAttentionEnabled: Bool) {
        // A turn-done pane earlier in tree order than a needs-attention pane must
        // still yield a .needsAttention banner — "louder wins" cannot depend on
        // which pane the loop reaches first.
        let turnDone = TerminalPane(
            title: "codex", workingDirectory: "~", agentKind: .codex,
            agentExecutionState: .waiting, attentionReason: nil,
            executionPlan: .local
        )
        let needy = TerminalPane(
            title: "claude", workingDirectory: "~", agentKind: .claudeCode,
            agentExecutionState: .waiting, attentionReason: .permissionPrompt,
            executionPlan: .local,
        )
        let first = needsAttentionEnabled ? turnDone : needy
        let second = needsAttentionEnabled ? needy : turnDone
        let session = makeSplitSession(first: first, second: second)
        var tracker = WorkspaceNotificationTracker(groups: [
            SessionGroup(name: "awesoMux", sessions: [session])
        ])
        let updated = makeSplitSession(id: session.id, first: bumpUnread(first), second: bumpUnread(second))
        let events = tracker.notificationEvents(
            afterUpdating: [SessionGroup(name: "awesoMux", sessions: [updated])],
            selectedSessionID: nil,
            isAppActive: false,
            notifyOnNeedsAttention: needsAttentionEnabled,
            notifyOnTurnDone: true
        )
        #expect(events.map(\.kind) == (needsAttentionEnabled ? [.needsAttention] : [.turnDone]))
    }
}
