import Foundation
import Testing
@testable import AwesoMuxCore

@MainActor
@Suite("Managed SSH observation liveness")
struct ManagedSSHObservationLivenessTests {
    @Test("idle local shell clears runtime remote observation")
    func idleLocalShellClearsConversionTarget() throws {
        let fixture = makeStore(executionPlan: .local)
        let store = fixture.store
        let sessionID = fixture.sessionID
        let paneID = fixture.paneID

        #expect(store.managedSSHConversionTarget(sessionID: sessionID, paneID: paneID) != nil)

        store.clearManagedSSHObservationIfExitedToLocalShell(
            sessionID: sessionID,
            paneID: paneID,
            liveness: .idleShell
        )

        let pane = try #require(store.session(id: sessionID)?.layout.pane(id: paneID))
        #expect(pane.remoteSSHTarget == nil)
        #expect(pane.pendingRemoteSSHTarget == nil)
        #expect(!pane.hasConsumedManagedSSHWorkspaceOffer)
        #expect(pane.remoteHost == nil)
        #expect(pane.executionPlan == .local)
        #expect(store.managedSSHConversionTarget(sessionID: sessionID, paneID: paneID) == nil)
        #expect(!store.index.remotePaneIDs.contains(paneID))

        store.noteSubmittedCommand(sessionID: sessionID, paneID: paneID, command: "ssh next-alias")
        store.updatePane(
            sessionID: sessionID,
            paneID: paneID,
            title: "deploy@next.example: ~"
        )

        let reconnected = try #require(store.session(id: sessionID)?.layout.pane(id: paneID))
        #expect(reconnected.remoteHost == "next.example")
        #expect(reconnected.remoteSSHTarget == "next-alias")
    }

    @Test(
        "unproven process states retain the conversion target",
        arguments: [
            ForegroundProcessLiveness.unsampled,
            .bridged,
            .bridgedBusy,
            .bridgedIndeterminate,
            .exited,
            .busyShell,
            .liveCommand,
            .indeterminate,
        ]
    )
    func unprovenProcessStateRetainsTarget(liveness: ForegroundProcessLiveness) throws {
        let fixture = makeStore(executionPlan: .local)
        let store = fixture.store
        let sessionID = fixture.sessionID
        let paneID = fixture.paneID

        store.clearManagedSSHObservationIfExitedToLocalShell(
            sessionID: sessionID,
            paneID: paneID,
            liveness: liveness
        )

        let pane = try #require(store.session(id: sessionID)?.layout.pane(id: paneID))
        #expect(pane.remoteSSHTarget == "deploy@server-alias")
        #expect(pane.pendingRemoteSSHTarget == "pending-alias")
        #expect(pane.hasConsumedManagedSSHWorkspaceOffer)
    }

    @Test("a new local prompt SSH submission replaces an unobserved stale target")
    func newSSHSubmissionReplacesUnobservedStaleTarget() throws {
        let fixture = makeStore(
            executionPlan: .local,
            remoteHost: nil,
            remoteSSHTarget: nil,
            pendingRemoteSSHTarget: "failed-alias",
            hasConsumedOffer: false
        )
        let store = fixture.store
        let sessionID = fixture.sessionID
        let paneID = fixture.paneID

        store.noteSubmittedCommand(
            sessionID: sessionID,
            paneID: paneID,
            command: "ssh retry-alias",
            submittedFromLocalShell: true
        )

        let pane = try #require(store.session(id: sessionID)?.layout.pane(id: paneID))
        #expect(pane.pendingRemoteSSHTarget == "retry-alias")
        #expect(!pane.hasObservedPendingRemoteSSHProcess)
    }

    @Test(
        "a later submission cannot replace an observed SSH target",
        arguments: [("echo remote-input", false), ("ssh -p 2222 new-host", true)])
    func observedSSHSubmissionPreservesTarget(command: String, observeAgain: Bool) throws {
        let fixture = makeStore(
            executionPlan: .local,
            remoteHost: nil,
            remoteSSHTarget: nil,
            pendingRemoteSSHTarget: "old-alias",
            hasConsumedOffer: false
        )
        let store = fixture.store
        let sessionID = fixture.sessionID
        let paneID = fixture.paneID
        store.clearManagedSSHObservationIfExitedToLocalShell(
            sessionID: sessionID,
            paneID: paneID,
            liveness: .liveCommand,
            foregroundCommand: "ssh"
        )
        #expect(store.index.remotePaneIDs.contains(paneID))

        store.noteSubmittedCommand(
            sessionID: sessionID,
            paneID: paneID,
            command: command,
            submittedFromLocalShell: true
        )
        if observeAgain {
            store.clearManagedSSHObservationIfExitedToLocalShell(
                sessionID: sessionID,
                paneID: paneID,
                liveness: .liveCommand,
                foregroundCommand: "ssh"
            )
        }

        let pane = try #require(store.session(id: sessionID)?.layout.pane(id: paneID))
        #expect(pane.pendingRemoteSSHTarget == "old-alias")
        #expect(pane.hasObservedPendingRemoteSSHProcess)
        #expect(pane.remotePresentationHost == "old-alias")
        #expect(store.index.remotePaneIDs.contains(paneID))
    }

    private struct StoreFixture {
        let store: SessionStore
        let sessionID: TerminalSession.ID
        let paneID: TerminalPane.ID
    }

    private func makeStore(
        executionPlan: PaneExecutionPlan,
        remoteHost: String? = "server.example",
        remoteSSHTarget: String? = "deploy@server-alias",
        pendingRemoteSSHTarget: String? = "pending-alias",
        hasConsumedOffer: Bool = true
    ) -> StoreFixture {
        let pane = TerminalPane(
            title: "remote",
            workingDirectory: "~",
            remoteHost: remoteHost,
            remoteSSHTarget: remoteSSHTarget,
            hasConsumedManagedSSHWorkspaceOffer: hasConsumedOffer,
            pendingRemoteSSHTarget: pendingRemoteSSHTarget,
            executionPlan: executionPlan
        )
        let session = TerminalSession(
            title: "remote",
            workingDirectory: "~",
            layout: .pane(pane),
            activePaneID: pane.id
        )
        return StoreFixture(
            store: SessionStore(
                groups: [SessionGroup(name: "Work", sessions: [session])],
                selectedSessionID: session.id
            ),
            sessionID: session.id,
            paneID: pane.id
        )
    }
}
