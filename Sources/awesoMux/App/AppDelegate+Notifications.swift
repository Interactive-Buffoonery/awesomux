import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPIAccess
import DesignSystem
import os
import SwiftUI
import UniformTypeIdentifiers
@preconcurrency import UserNotifications

extension AppDelegate {
    func requestNotificationAuthorizationIfNeeded(_ inputs: NotificationPrimePolicy.Inputs) {
        guard NotificationPrimePolicy.shouldPrime(inputs) else { return }
        notificationBridge.requestAuthorizationWithExplanationIfNeeded()
    }

    var isNotificationRequestInFlight: Bool {
        notificationBridge.isAuthorizationRequestInFlight
    }

    /// Re-evaluate the attention policy against the current store + focus
    /// state and post any newly-eligible interruptive notifications.
    /// Invoked on session-group changes, app-focus changes, and bind.
    ///
    /// `isAppActiveOverride` lets focus-edge observers pin the focus state
    /// at observation time. Without it, a `Task { @MainActor }` hop reads
    /// `NSApp.isActive` at task-execution time — and a quick resign/become
    /// flap inside the hop would have us evaluating a `didResignActive`
    /// event as if the app were still active, suppressing the deferred
    /// banner.
    func evaluateAndPostNotifications(isAppActiveOverride: Bool? = nil) {
        guard let sessionStore else {
            return
        }

        let isAppActive = isAppActiveOverride ?? NSApp.isActive
        let outputMarksNeedsAttention =
            appSettingsStore?
            .config
            .workspaces
            .outputMarksNeedsAttention ?? true
        let notificationConfig = appSettingsStore?.notifications.value ?? .defaultValue
        let notificationPreferences = NotificationPreferences(config: notificationConfig)
        let events = notificationTracker.notificationEvents(
            afterUpdating: sessionStore.groups,
            selectedSessionID: sessionStore.selectedSessionID,
            isAppActive: isAppActive,
            outputMarksNeedsAttention: outputMarksNeedsAttention,
            notifyOnNeedsAttention: notificationConfig.notifyOnNeedsAttention,
            notifyOnTurnDone: notificationConfig.notifyOnTurnDone,
            turnDoneAlertsWhenFocused: notificationConfig.turnDoneAlertsWhenFocused
        )
        schedulePermissionNotification()
        let shouldBounceDock = dockBounceTracker.shouldRequestDockBounce(
            afterUpdating: sessionStore.groups,
            isAppActive: isAppActive,
            outputMarksNeedsAttention: outputMarksNeedsAttention,
            allowsDockBounce: notificationPreferences.shouldBounceDockForNeedsAttention()
        )

        for event in events {
            notificationBridge.postWorkspaceNotification(event)
        }
        if shouldBounceDock {
            requestDockAttentionBounce()
        }

        // WCAG 4.1.3: speak the rollup transition a VoiceOver user can't see on
        // the sidebar badge. Tracked separately from the banner because it also
        // covers `.done`/`.error` (which don't bump unread) and stays specific to
        // the workspace + loudest agent. Debounced so a burst doesn't machine-gun.
        let announcements = workspaceAnnouncementTracker.announcements(
            afterUpdating: sessionStore.groups,
            selectedSessionID: sessionStore.selectedSessionID,
            isAppActive: isAppActive
        )
        scheduleWorkspaceAttentionAnnouncement(announcements)
    }

    private func schedulePermissionNotification() {
        pendingPermissionNotificationTask?.cancel()
        pendingPermissionNotificationTask = nil
        if let deadline = notificationTracker.nextNotificationDeadline {
            let clock = permissionNotificationClock
            pendingPermissionNotificationTask = Task { @MainActor [weak self] in
                do {
                    try await clock.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                self.pendingPermissionNotificationTask = nil
                self.evaluateAndPostNotifications()
            }
        }
    }

    private func scheduleWorkspaceAttentionAnnouncement(
        _ announcements: [WorkspaceAttentionAnnouncementTracker.Announcement]
    ) {
        guard !announcements.isEmpty else {
            return
        }
        pendingWorkspaceAnnouncements.append(contentsOf: announcements)
        // Non-resetting batch drain: a single drain task
        // owns one fair 500ms window. Later announcements ride the in-flight
        // window instead of cancelling-and-restarting it — a resetting timer let
        // a steady trickle of crossings starve an earlier valid announcement
        // past its own window, where the live recheck then dropped it.
        guard pendingWorkspaceAnnouncementTask == nil else {
            return
        }
        pendingWorkspaceAnnouncementTask = Task { @MainActor [weak self] in
            try? await ContinuousClock().sleep(for: .milliseconds(500))
            guard let self else {
                return
            }
            self.pendingWorkspaceAnnouncementTask = nil
            let batch = self.pendingWorkspaceAnnouncements
            self.pendingWorkspaceAnnouncements = []
            self.drainWorkspaceAttentionAnnouncements(batch)
        }
    }

    /// Rebuild queued announcements from the live rollup at delivery.
    /// VoiceOver needs the current title and winning agent even when the
    /// state hasn't changed. Skip workspaces that no longer need attention.
    private func drainWorkspaceAttentionAnnouncements(
        _ batch: [WorkspaceAttentionAnnouncementTracker.Announcement]
    ) {
        let live = WorkspaceAttentionAnnouncementTracker.reconcile(batch) { [weak self] sessionID in
            guard let session = self?.sessionStore?.session(id: sessionID) else {
                return nil
            }
            let rollup = session.agentRollup()
            guard WorkspaceAttentionAnnouncementTracker.isAnnounceWorthy(rollup.state),
                !WorkspaceAttentionAnnouncementTracker.isDuplicateOfSpecificAnnouncement(rollup)
            else {
                return nil
            }
            return WorkspaceAttentionAnnouncementTracker.Announcement(
                sessionID: sessionID,
                title: session.title,
                agentKind: rollup.winningAgentKind,
                state: rollup.state
            )
        }
        WorkspaceAttentionAnnouncementDelivery.deliver(live)
    }

    // Focus changes need to re-fire the policy evaluation.
    // Otherwise an attention transition that landed while the user was
    // looking at awesoMux (visible-state-only) never gets the interruptive
    // banner upgrade when they later look away.
    //
    // `NSApp.isActive` does not change on a Spaces switch alone. Observing
    // active-space changes would interrupt macOS's VoiceOver Space-name
    // announcement without changing the policy result. The
    // `didResign/didBecomeActive` pair covers effective foreground changes.
    func installFocusObservers() {
        let appCenter = NotificationCenter.default

        let resigned = appCenter.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.evaluateAndPostNotifications(isAppActiveOverride: false)
                // Quiet-moment surface GC: the user just task-switched away.
                // Sweep any libghostty surfaces orphaned by a previous
                // session/pane removal that didn't route through
                // `discardSurfaces(for:)`. Non-destructive — only touches
                // surfaces whose pane IDs aren't referenced by any main or
                // floating session.
                self?.reconcileGhosttySurfaces()
            }
        }

        let became = appCenter.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.evaluateAndPostNotifications(isAppActiveOverride: true)
            }
        }

        focusObservers = [resigned, became]
    }

    /// Sweep libghostty surfaces that aren't referenced by any main or
    /// floating session. Belt-and-suspenders against pane-removal paths
    /// that don't route through `runtime.discardSurfaces(for:)` — runs at
    /// quiet moments (app resign-active) so the work doesn't fight a hot
    /// interaction. Safe to call any time: the retain set unions main and
    /// floating stores, so live surfaces are always covered.
    func reconcileGhosttySurfaces() {
        guard let ghosttyRuntime, let sessionStore else {
            return
        }
        let retainedPaneIDs = SurfaceRetainSet.paneIDs(
            mainGroups: sessionStore.groups,
            auxiliaryPaneIDs: (floatingPanelController?.retainedPaneIDs ?? [])
                .union(popUpTerminalController?.retainedPaneIDs ?? [])
        )
        ghosttyRuntime.discardSurfacesNotIn(retainedPaneIDs)
    }

    private func requestDockAttentionBounce() {
        guard !NSApp.isActive else {
            return
        }
        _ = NSApp.requestUserAttention(.informationalRequest)
    }

    func updateDockBadge(total: Int) {
        NSApp.dockTile.badgeLabel = total > 0 ? "\(total)" : nil

        if total == 0 {
            pendingDockBadgeAnnouncement?.cancel()
            pendingDockBadgeAnnouncement = nil
        } else if total > lastDockBadgeTotal {
            scheduleDockBadgeAnnouncement()
        }

        lastDockBadgeTotal = total
    }

    // Frontmost-app mirror of the dock badge transition for VoiceOver users.
    // Cross-app delivery is handled by `WorkspaceNotificationBridge` via
    // `UNUserNotificationCenter` (`.timeSensitive`); a posted accessibility
    // announcement on a backgrounded `NSApplication.shared` is not reliably
    // spoken. The `@MainActor` isolation makes the cancel-then-reassign atomic.
    private func scheduleDockBadgeAnnouncement() {
        pendingDockBadgeAnnouncement?.cancel()
        pendingDockBadgeAnnouncement = Task { @MainActor in
            try? await ContinuousClock().sleep(for: .milliseconds(500))
            guard !Task.isCancelled else {
                return
            }

            let total = lastDockBadgeTotal
            guard total > 0 else {
                return
            }

            NSAccessibility.post(
                element: NSApplication.shared,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: dockBadgeAnnouncement(total: total),
                    .priority: NSAccessibilityPriorityLevel.medium.rawValue,
                ]
            )
        }
    }

    private func dockBadgeAnnouncement(total: Int) -> String {
        LocalizedPluralStrings.dockBadgeSessionsNeedAttention(total: total)
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    // nonisolated — do not access AppDelegate's @MainActor state directly
    // from this method without checking. UNUserNotificationCenterDelegate
    // methods are documented to be delivered on the main thread, so
    // `MainActor.assumeIsolated` is the right idiom: cheap, synchronous,
    // crashes loudly if Apple's contract ever changes.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // Foreground awesoMux already shows the visibleState channels
        // (sidebar dot, tab indicator, dock badge + AX announcement).
        // Adding a banner + sound on top is overkill in foreground and
        // also makes a VoiceOver user hear the banner read AND the dock
        // badge announcement back-to-back. Reserve the banner for the
        // away case; let the foreground path stay quiet save for the
        // already-firing visibleState channels.
        let isActive = MainActor.assumeIsolated { NSApp.isActive }
        let isTurnDone =
            notification.request.content.userInfo[
                WorkspaceNotificationUserInfoKey.kind
            ] as? String == WorkspaceNotificationUserInfoKey.turnDoneKindValue
        let options = MainActor.assumeIsolated {
            notificationBridge.foregroundPresentationOptions(
                isAppActive: isActive,
                isTurnDone: isTurnDone
            )
        }
        completionHandler(options)
    }

    /// Clicking (or acting on) a workspace-needs-attention banner brings the
    /// app forward and selects the workspace it was posted for. Group
    /// expansion, if the workspace's group is collapsed, is handled by
    /// `SidebarView`'s own `onChange(of: selectedSessionID)` — that also
    /// covers every other way selection can land in a collapsed group
    /// (⌘+number, prev/next workspace), so it isn't duplicated here.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        MainActor.assumeIsolated {
            guard let sessionID = WorkspaceNotificationRouting.sessionID(fromUserInfo: userInfo) else {
                return
            }
            NSApp.activate(ignoringOtherApps: true)
            if let sessionStore {
                selectDeepLinkedSession(sessionID, in: sessionStore)
            } else {
                // Cold launch: store not bound yet — bind(...) replays this.
                pendingDeepLinkSessionID = sessionID
            }
        }
        completionHandler()
    }
}

extension SessionStore {
    var hasWorkspaceNeedingInputForMenuBar: Bool {
        Self.hasWorkspaceNeedingInputForMenuBar(
            groups: groups,
            unansweredTurnPaneIDs: unansweredTurnPaneIDs
        )
    }

    static func hasWorkspaceNeedingInputForMenuBar(
        groups: [SessionGroup],
        unansweredTurnPaneIDs: Set<TerminalPane.ID>
    ) -> Bool {
        groups.contains { group in
            group.sessions.contains {
                $0.needsAcknowledgement
                    || $0.hasUnansweredTurn(in: unansweredTurnPaneIDs)
            }
        }
    }
}
