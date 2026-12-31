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
    /// Re-fetch group membership, refresh prompt-marker quit state, and use one
    /// aggregate confirm before tearing down surfaces and removing the group.
    /// Empty groups confirm only when removal loses an SSH creation default.
    @MainActor
    func closeWorkspaceGroup(_ group: SessionGroup) {
        let key = "group:\(group.id.uuidString)"
        guard remoteCloseRefreshesInFlight.insert(key).inserted else { return }
        let capturedWorkspaceIDs = group.sessions.map(\.id)
        let capturedIdentity = remoteCloseIdentity(for: capturedWorkspaceIDs)
        Task { @MainActor in
            defer { remoteCloseRefreshesInFlight.remove(key) }
            guard sessionStore.groups.contains(where: { $0.id == group.id }) else {
                return
            }
            await refreshRemoteCloseEvidence(in: capturedWorkspaceIDs)
            guard let refreshed = sessionStore.groups.first(where: { $0.id == group.id }) else {
                return
            }
            guard refreshed.sessions.map(\.id) == capturedWorkspaceIDs,
                remoteCloseIdentity(for: capturedWorkspaceIDs) == capturedIdentity
            else { return }
            performCloseWorkspaceGroup(refreshed)
        }
    }

    @MainActor
    private func performCloseWorkspaceGroup(_ group: SessionGroup) {
        guard let live = sessionStore.groups.first(where: { $0.id == group.id }) else { return }
        let voName = Self.compactTitle(live.name)

        if live.sessions.isEmpty {
            closeEmptyGroup(live, voName: voName)
            return
        }

        ghosttyRuntime.refreshTerminalQuitConfirmationRisks(in: sessionStore)
        floatingPanelController.refreshTerminalQuitConfirmationRisks(using: ghosttyRuntime)

        guard let refreshed = sessionStore.groups.first(where: { $0.id == group.id }) else { return }
        // The user confirms exactly this membership; the alert's risk count
        // is computed from it. `runModal` keeps draining the main queue, so
        // a session can still JOIN the group mid-modal — it was never part
        // of what the user agreed to destroy, so it must survive the close
        // (its presence also keeps the group alive via `removeGroup`'s
        // emptiness guard).
        let confirmedIDs = refreshed.sessions.map(\.id)

        switch confirmCloseGroupIfNeeded(refreshed) {
        case .suppressed:
            return
        case .userCancelled:
            announceCloseCancelled(title: voName)
            return
        case .proceed:
            break
        }
        closeConfirmedGroup(refreshed, confirmedIDs: confirmedIDs, voName: voName)
    }

    private func closeEmptyGroup(_ live: SessionGroup, voName: String) {
        let remoteImpact = SessionGroupRemoteClosePresentation(
            summary: SessionGroupExecutionSummary(group: live),
            isEmpty: true
        )
        if remoteImpact.requiresConfirmation {
            switch confirmRemoteGroupImpact(live, isEmpty: true) {
            case .suppressed:
                return
            case .userCancelled:
                announceCloseCancelled(title: voName)
                return
            case .proceed:
                break
            }
        }
        guard let current = sessionStore.groups.first(where: { $0.id == live.id }) else { return }
        if remoteImpact.requiresConfirmation,
            SessionGroupCloseSafetySummary.hasMaterialChange(
                from: live,
                to: current,
                confirmedSessionIDs: []
            )
        {
            showGroupCloseStateChanged()
            return
        }
        // `removeGroup` refuses a group that gained a workspace between
        // the context menu rendering and this invoke (the re-fetch above
        // is what makes that reachable) — only announce a removal that
        // actually happened.
        if sessionStore.removeGroup(id: current.id) {
            announceGroupClosed(name: voName)
        }
    }

    private func closeConfirmedGroup(_ refreshed: SessionGroup, confirmedIDs: [TerminalSession.ID], voName: String) {
        // Re-fetch live state AFTER the modal and close exactly the
        // intersection of confirmed IDs with current group membership:
        // pane recycling mid-modal can swap surfaces (a pre-modal snapshot
        // would leak the replacement), and a confirmed session that LEFT
        // the group mid-modal must keep its surfaces — only sessions we
        // both confirmed and still own get torn down. No awaits between
        // here and closeGroup, so the two operate on the same set.
        guard let liveGroup = sessionStore.groups.first(where: { $0.id == refreshed.id }) else { return }
        let confirmedSet = Set(confirmedIDs)
        if SessionGroupCloseSafetySummary.hasMaterialChange(
            from: refreshed,
            to: liveGroup,
            confirmedSessionIDs: confirmedSet
        ) {
            showGroupCloseStateChanged()
            return
        }
        let sessionsToClose = liveGroup.sessions.filter { confirmedSet.contains($0.id) }
        let drafts = PullRequestDraftCloseGuard.affectedIdentities(in: sessionsToClose, store: sessionStore)
        guard PullRequestDraftCloseGuard.allowsDiscard(drafts),
            sessionStore.groups.first(where: { $0.id == liveGroup.id }) == liveGroup
        else { return }
        defer { PullRequestDraftCloseGuard.discardClosed(drafts, in: sessionStore) }
        for session in sessionsToClose {
            floatingPanelController.evictFloatingSlot(for: session.id)
            ghosttyRuntime.discardSurfaces(for: session)
        }
        if sessionStore.closeGroup(id: liveGroup.id, limitedTo: sessionsToClose.map(\.id)) {
            announceGroupClosed(name: voName)
        } else if sessionsToClose.isEmpty {
            // Every confirmed session was already closed or moved away and
            // the group couldn't be removed — this action did nothing, so
            // announce nothing.
            return
        } else {
            // A workspace joined mid-modal and keeps the group populated —
            // claiming "all workspaces" closed would be false.
            postAccessibilityAnnouncement(
                LocalizedPluralStrings.closeGroupWorkspacesClosed(count: sessionsToClose.count)
            )
        }
    }

    /// Group-scale variant of `confirmCloseIfNeeded(_:)` — one aggregate
    /// alert for all affected workspaces. Uses `isCloseRisk(at:)` —
    /// this flow destroys the sessions (soft-close orphans a bridged
    /// daemon, unlike quit), so bridged panes are not safe here. The `⌘Q`
    /// quit path keeps `isQuitRisk`. Shares the `isCloseConfirmAlertPresented` re-entry
    /// guard so a group confirm can't stack on top of a per-workspace one.
    @MainActor
    private func confirmCloseGroupIfNeeded(_ group: SessionGroup) -> CloseConfirmDecision {
        let workspaces = appSettingsStore.workspaces.value
        let now = Date()
        let riskySessions =
            workspaces.confirmCloseWithRunningAgent
            ? group.sessions.filter {
                $0.isCloseRisk(at: now) || floatingPanelController.hasRiskyFloatingSessionsOnClose(for: $0.id)
            }
            : []
        let riskyCount = riskySessions.count
        let remoteImpact = SessionGroupRemoteClosePresentation(
            summary: SessionGroupExecutionSummary(group: group),
            isEmpty: false
        )
        guard riskyCount > 0 else {
            // The running-agent preference controls interruption prompts, not
            // remote pane destruction or loss of the group's SSH default.
            if remoteImpact.requiresConfirmation {
                return confirmRemoteGroupImpact(group, isEmpty: false)
            }
            return .proceed
        }

        guard !isCloseConfirmAlertPresented else { return .suppressed }
        isCloseConfirmAlertPresented = true
        defer { isCloseConfirmAlertPresented = false }

        logGroupCloseRisks(riskySessions, at: now)

        let displayName = Self.sanitizedAlertTitle(group.name)

        var body = LocalizedPluralStrings.closeGroupRiskyWorkspaces(count: riskyCount)
        if let remoteLossText = remoteImpact.lossText {
            // One dialog covers both running work and the exact remote impact.
            body += "\n\n" + remoteLossText
        }
        return NSAlert.confirmDestructive(
            title: String(
                localized: "Close group \(displayName)?",
                comment:
                    "Title of the close-group confirmation dialog when workspaces in the group have running activity. Argument is the bidi-isolated group name."
            ),
            body: body,
            keyboardHint: String(
                localized: "Press ⌘Return to close group. Esc cancels.",
                comment: "Keyboard hint line on the close-group confirmation dialog."
            ),
            destructiveTitle: String(
                localized: "Close Group",
                comment: "Destructive button on the close-group confirmation dialog."
            )
        ) ? .proceed : .userCancelled
    }

    private func logGroupCloseRisks(_ riskySessions: [TerminalSession], at now: Date) {
        for session in riskySessions {
            logCloseRiskConfirmation(
                trigger: "close-group",
                session: session,
                at: now,
                floatingPanelAtRisk: floatingPanelController.hasRiskyFloatingSessionsOnClose(
                    for: session.id
                )
            )
        }
    }

    /// Confirms active remote pane destruction and/or loss of an SSH creation
    /// default. Pane plans describe live work; the group target is only the
    /// default that removal forgets.
    @MainActor
    private func confirmRemoteGroupImpact(_ group: SessionGroup, isEmpty: Bool) -> CloseConfirmDecision {
        guard !isCloseConfirmAlertPresented else { return .suppressed }
        isCloseConfirmAlertPresented = true
        defer { isCloseConfirmAlertPresented = false }

        let displayName = Self.sanitizedAlertTitle(group.name)
        let impact = SessionGroupRemoteClosePresentation(
            summary: SessionGroupExecutionSummary(group: group),
            isEmpty: isEmpty
        )
        guard let lossText = impact.lossText else { return .proceed }

        // "Remove" for an empty group (nothing closes but the shell of the
        // group itself); "Close" when workspaces are about to be torn down —
        // matching the risky-path dialog's verb for the same operation.
        let title =
            isEmpty
            ? String(
                localized: "Remove group \(displayName)?",
                comment:
                    "Title of the confirmation dialog shown when removing an empty workspace group with an SSH creation default. Argument is the bidi-isolated group name."
            )
            : String(
                localized: "Close group \(displayName)?",
                comment:
                    "Title of the confirmation dialog shown when closing a workspace group with remote impact. Argument is the bidi-isolated group name."
            )
        let keyboardHint =
            isEmpty
            ? String(
                localized: "Press ⌘Return to remove group. Esc cancels.",
                comment: "Keyboard hint line on the empty-group removal confirmation dialog."
            )
            : String(
                localized: "Press ⌘Return to close group. Esc cancels.",
                comment: "Keyboard hint line on the close-group confirmation dialog."
            )
        let destructiveTitle =
            isEmpty
            ? String(
                localized: "Remove Group",
                comment: "Destructive button on the empty-group removal confirmation dialog."
            )
            : String(
                localized: "Close Group",
                comment: "Destructive button on the close-group confirmation dialog."
            )

        return NSAlert.confirmDestructive(
            title: title,
            body: lossText,
            keyboardHint: keyboardHint,
            destructiveTitle: destructiveTitle
        ) ? .proceed : .userCancelled
    }

    @MainActor
    private func showGroupCloseStateChanged() {
        AppDialog.notice(
            String(
                localized: "Group locations changed",
                comment: "Title of the notice shown when a group changes while its close confirmation is open."
            ),
            String(
                localized: "Review the group's current local and remote panes, then close it again.",
                comment: "Body of the notice shown when a group changes while its close confirmation is open."
            ))
    }
}
