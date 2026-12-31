import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPIAccess
import DesignSystem
import SwiftUI
import UnicodeHygiene
import UniformTypeIdentifiers
import os
@preconcurrency import UserNotifications

extension AwesoMuxApp {
    func closeSelectedSession() {
        guard let session = selectedWorkspaceActionSession() else {
            return
        }
        closeWorkspace(session)
    }

    /// Single funnel for closing a workspace — keeps every entry point
    /// (Cmd-W, sidebar context menu, sidebar close button) consistent
    /// about evicting the floating-panel slot, freeing libghostty
    /// surfaces, and removing the session from the store. Without the
    /// floating-panel eviction, deleting a workspace strands its
    /// floating slot in the controller's per-workspace dict — silent
    /// PTY leak, ghost row in quit confirmation.
    ///
    /// Re-fetches the session by ID before the confirm gate so a sidebar
    /// row that captured a stale value can't slip an outdated `agentState`
    /// past the check. If the session is already gone (race with another
    /// close), bail silently.
    ///
    /// Single-argument overload so this can still be handed around as a
    /// bare `(TerminalSession) -> Void` closure (e.g. `ContentView`'s
    /// `onCloseWorkspace`) — a default parameter value doesn't survive that
    /// kind of reference in Swift.
    @MainActor
    func closeWorkspace(_ session: TerminalSession) {
        closeWorkspace(session, alsoGateOnPaneActionConfirm: false)
    }

    /// - Parameter alsoGateOnPaneActionConfirm: Set from the ⌘W → single-pane
    ///   route only (`closeActivePane`). A user who set only "confirm before
    ///   closing panes" (not the workspace toggle) kept a protection the old
    ///   pane-scoped ⌘W path honored; the new last-pane-closes-workspace
    ///   routing must still see it.
    @MainActor
    func closeWorkspace(_ session: TerminalSession, alsoGateOnPaneActionConfirm: Bool) {
        let key = "workspace:\(session.id.uuidString)"
        guard remoteCloseRefreshesInFlight.insert(key).inserted else { return }
        let capturedIdentity = remoteCloseIdentity(for: [session.id])
        Task { @MainActor in
            defer { remoteCloseRefreshesInFlight.remove(key) }
            await refreshRemoteCloseEvidence(in: [session.id])
            guard remoteCloseIdentity(for: [session.id]) == capturedIdentity else { return }
            guard let current = sessionStore.session(id: session.id) else { return }
            var displayed = current
            displayed.title = session.title
            performCloseWorkspace(
                displayed,
                alsoGateOnPaneActionConfirm: alsoGateOnPaneActionConfirm
            )
        }
    }

    @MainActor
    private func performCloseWorkspace(
        _ session: TerminalSession,
        alsoGateOnPaneActionConfirm: Bool
    ) {
        guard let live = sessionStore.session(id: session.id) else { return }
        // `session.title` is the title visible when the action was invoked.
        // Mutable state and destructive ownership still come from `live` and
        // the refetches after confirmation below.
        let voTitle = Self.compactTitle(session.title)

        // Mirror the ⌘Q path: refresh per-pane prompt-marker quit state so
        // the close gate sees the same truth as `applicationShouldTerminate`.
        // Otherwise a busy `vim` pane in the same session is invisible to
        // the prompt — ⌘Q would prompt, ⌘W would not.
        ghosttyRuntime.refreshTerminalQuitConfirmationRisks(in: sessionStore)
        floatingPanelController.refreshTerminalQuitConfirmationRisks(using: ghosttyRuntime)

        guard let refreshed = sessionStore.session(id: live.id) else { return }

        let decision = confirmCloseIfNeeded(
            refreshed,
            displayedTitle: session.title,
            alsoGateOnPaneActionConfirm: alsoGateOnPaneActionConfirm
        )
        guard let confirmed = sessionStore.session(id: refreshed.id) else {
            // The modal runs a nested event loop, so process exit can finish
            // the close while confirmation is open.
            floatingPanelController.evictFloatingSlot(for: refreshed.id)
            announceClosed(title: voTitle)
            return
        }
        switch decision {
        case .suppressed:
            // Re-entry guard fired (another close-confirm is already on
            // screen). Don't announce a "cancel" — that would mislead a
            // VoiceOver user into thinking they made a decision.
            return
        case .userCancelled:
            announceCloseCancelled(title: voTitle)
            return
        case .proceed:
            break
        }
        let drafts = PullRequestDraftCloseGuard.affectedIdentities(in: [confirmed], store: sessionStore)
        guard PullRequestDraftCloseGuard.allowsDiscard(drafts),
            sessionStore.session(id: confirmed.id) == confirmed
        else { return }
        floatingPanelController.evictFloatingSlot(for: confirmed.id)
        ghosttyRuntime.discardSurfaces(for: confirmed)
        sessionStore.closeSession(id: confirmed.id)
        PullRequestDraftCloseGuard.discardClosed(drafts, in: sessionStore)
        announceClosed(title: voTitle)
    }

    func clearSelectedSession() {
        guard let session = selectedWorkspaceActionSession() else {
            return
        }
        clearWorkspace(session)
    }

    /// Permanent close skips recently-closed capture and kills pane daemons in
    /// both the main layout and the floating slot. `evictFloatingSlot` alone does
    /// not kill its daemons. Always confirm: clear is unrecoverable and its chord
    /// is one modifier away from soft close.
    @MainActor
    func clearWorkspace(_ session: TerminalSession) {
        guard let live = sessionStore.session(id: session.id) else { return }
        let voTitle = Self.compactTitle(session.title)

        ghosttyRuntime.refreshTerminalQuitConfirmationRisks(in: sessionStore)
        floatingPanelController.refreshTerminalQuitConfirmationRisks(using: ghosttyRuntime)

        guard let refreshed = sessionStore.session(id: live.id) else { return }

        switch confirmClearWorkspace(refreshed, displayedTitle: session.title) {
        case .suppressed:
            return
        case .userCancelled:
            announceClearCancelled(title: voTitle)
            return
        case .proceed:
            break
        }
        // Re-fetch after the modal — `runModal` drains the run loop, so the
        // session can change (a split adds a pane whose daemon must die too)
        // or vanish entirely: a last-pane process exit soft-closes it through
        // `closeSession` and CAPTURES a reopen entry, which would let the
        // workspace the user just confirmed as unrecoverable come back via
        // ⌘⇧T. Honor the confirmed clear in that race: retract the captured
        // entry and still tear down the floating slot.
        guard let confirmed = sessionStore.session(id: refreshed.id) else {
            sessionStore.forgetRecentlyClosed(sessionID: refreshed.id)
            let floatingIDs = floatingPanelController.floatingDaemonIDs(for: refreshed.id)
            floatingPanelController.evictFloatingSlot(for: refreshed.id)
            killClearedDaemons(floatingIDs, title: voTitle)
            announceCleared(title: voTitle)
            return
        }
        let drafts = PullRequestDraftCloseGuard.affectedIdentities(in: [confirmed], store: sessionStore)
        guard PullRequestDraftCloseGuard.allowsDiscard(drafts),
            sessionStore.session(id: confirmed.id) == confirmed
        else { return }
        var daemonIDs: [TerminalSessionID] = []
        confirmed.layout.forEachPane {
            if !$0.isBrowser { daemonIDs.append($0.terminalSessionID) }
        }
        daemonIDs.append(contentsOf: floatingPanelController.floatingDaemonIDs(for: confirmed.id))
        floatingPanelController.evictFloatingSlot(for: confirmed.id)
        ghosttyRuntime.discardSurfaces(for: confirmed)
        sessionStore.closeSession(id: confirmed.id, captureRecentlyClosed: false)
        PullRequestDraftCloseGuard.discardClosed(drafts, in: sessionStore)
        announceCleared(title: voTitle)
        killClearedDaemons(daemonIDs, title: voTitle)
    }

    /// Fire-and-forget by design: the user confirmed an explicit destroy and
    /// the ids became unreachable in the same frame (no reopen entry, no live
    /// pane). Launch GC no longer reaps these by default (the idle cap is
    /// opt-in), so a failed kill is surfaced here; the survivor stays listed
    /// in Session Manager, where it can be ended. Deliberately NO pre-kill
    /// revalidation, unlike `SessionManagerModel.reap`: nothing can reattach
    /// these ids, and the attach client may not have finished detaching yet,
    /// so a `clients == 0` guard would routinely skip live kills.
    private func killClearedDaemons(_ daemonIDs: [TerminalSessionID], title: String) {
        AmxBackend.killSessionsDetached(daemonIDs, context: "clear-workspace") { failed in
            let message = LocalizedPluralStrings.clearWorkspaceSessionsMayBeRunning(count: failed.count)
            let toastID = UUID()
            quickRunToast = QuickRunToast(
                id: toastID,
                command: title,
                output: message,
                state: .notice(
                    kicker: String(
                        localized: "Clear incomplete",
                        comment: "Notice heading when Clear Workspace could not end some of its sessions."
                    ))
            )
            scheduleQuickRunToastDismissal(id: toastID)
            postAccessibilityAnnouncement(message)
        }
    }

    /// Always confirm: clearing is unrecoverable, while
    /// `confirmCloseWithRunningAgent` governs interruption warnings, not deletion.
    /// Include activity when quit-risky, with the close confirm's button ordering.
    ///
    /// Share `isCloseConfirmAlertPresented` across close, clear and group-close
    /// confirms so rapid invocations cannot stack modal alerts.
    @MainActor
    private func confirmClearWorkspace(
        _ session: TerminalSession,
        displayedTitle: String
    ) -> CloseConfirmDecision {
        guard !isCloseConfirmAlertPresented else { return .suppressed }
        isCloseConfirmAlertPresented = true
        defer { isCloseConfirmAlertPresented = false }

        let displayTitle = Self.sanitizedAlertTitle(displayedTitle)
        let now = Date()
        let floatingAtRisk = floatingPanelController.hasRiskyFloatingSessionsOnClose(for: session.id)
        let atRisk = session.isCloseRisk(at: now) || floatingAtRisk
        if atRisk {
            logCloseRiskConfirmation(
                trigger: "clear-workspace",
                session: session,
                at: now,
                floatingPanelAtRisk: floatingAtRisk
            )
        }

        // Whole sentences, composed: the pane mix decides what the close can
        // actually end, and `killClearedDaemons` never reaches a session the
        // remote host owns.
        let body = DestructiveCloseCopy.clearWorkspaceBody(
            title: displayTitle,
            hasInterruptedActivity: atRisk,
            summary: SessionGroupExecutionSummary(sessions: [session])
        )
        return NSAlert.confirmDestructive(
            title: String(
                localized: "Clear \(displayTitle)?",
                comment:
                    "Title of the clear-workspace (permanent close) confirmation dialog. Argument is the bidi-isolated workspace title."
            ),
            body: body,
            keyboardHint: String(
                localized: "Press ⌘Return to clear workspace. Esc cancels.",
                comment: "Keyboard hint line on the clear-workspace confirmation dialog."
            ),
            destructiveTitle: String(
                localized: "Clear Workspace",
                comment: "Destructive button on the clear-workspace confirmation dialog."
            )
        ) ? .proceed : .userCancelled
    }
}
