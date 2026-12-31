import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxTestSupport
import Foundation
import Testing
@testable import awesoMux

extension SessionPersistenceDomainTests.AgentRuntimeEventBridgeTests {
    @MainActor
    @Test("background authoritative event updates state and triggers notification before reactivation")
    func backgroundEventIsDeliveredBeforeReactivation() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "awesomux-runtime-event-bridge-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let (session, store) = notificationFixture()
        var tracker = WorkspaceNotificationTracker(groups: store.groups)
        var notificationEvents: [WorkspaceNotificationEvent] = []
        var appliedEventCount = 0
        let notificationCenter = NotificationCenter()
        let bridge = AgentRuntimeEventBridge(
            notificationCenter: notificationCenter,
            initialIsAppActive: true,
            runtimeEventsDirectoryURL: directory.appending(
                path: "runtime-events",
                directoryHint: .isDirectory
            )
        )
        defer { bridge.stopWatchingAll() }
        let environment = bridge.environment(
            sessionID: session.id,
            paneID: session.activePaneID,
            enabledFileDropSources: []
        ) { event in
            guard
                store.applyAgentRuntimeEvent(
                    event,
                    to: session.id,
                    paneID: session.activePaneID,
                    terminalIsFocused: false
                )
            else {
                return
            }
            appliedEventCount += 1
            notificationEvents = tracker.notificationEvents(
                afterUpdating: store.groups,
                selectedSessionID: session.id,
                isAppActive: false
            )
        }

        notificationCenter.post(
            name: NSApplication.didResignActiveNotification,
            object: nil
        )

        try appendAttentionEvent(to: environment.eventFileURL)

        #expect(await waitUntilEventually(deadline: .seconds(10)) { !notificationEvents.isEmpty })

        #expect(appliedEventCount == 1)
        #expect(store.session(id: session.id)?.agentState == .needsAttention)
        #expect(store.session(id: session.id)?.unreadNotificationCount == 1)
        #expect(notificationEvents.map(\.kind) == [.needsAttention])
    }

    @MainActor private func notificationFixture() -> (TerminalSession, SessionStore) {
        let session = TerminalSession(
            title: "agent",
            workingDirectory: "~",
            agentKind: .codex,
            agentState: .running
        )
        let store = SessionStore(groups: [
            SessionGroup(name: "main", sessions: [session])
        ])
        return (session, store)
    }

    private func appendAttentionEvent(to url: URL) throws {
        // Exercise file delivery independently of the Codex permission grace period.
        let event = #"{"v":1,"source":"codex","attentionReason":"userInputRequired","phase":"notification"}"#
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((event + "\n").utf8))
        try handle.close()
    }
}
