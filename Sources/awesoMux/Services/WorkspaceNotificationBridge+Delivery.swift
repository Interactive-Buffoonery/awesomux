import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import Foundation
import os
import SwiftUI
@preconcurrency import UserNotifications

extension WorkspaceNotificationBridge {
    func foregroundPresentationOptions(
        isAppActive: Bool,
        isTurnDone: Bool = false
    ) -> UNNotificationPresentationOptions {
        Self.foregroundPresentationOptions(
            isAppActive: isAppActive,
            isTurnDone: isTurnDone,
            preferences: preferencesProvider()
        )
    }

    /// Foreground presentation contract (deliberate product
    /// decision — keep code and tests in sync):
    ///
    /// While awesoMux is the active app, a needs-attention notification —
    /// including one for a workspace other than the selected one — is
    /// delivered to Notification Center's list ONLY. No banner, no sound:
    /// the in-app chrome (sidebar dot, tab indicator, dock badge, VoiceOver
    /// announcement) already carries the signal, and a banner on top would
    /// double-announce for VoiceOver users. When the app is inactive the
    /// banner (and sound, when enabled) interrupts as usual.
    ///
    /// Turn-done pings follow their own foreground contract: when the app is
    /// active they present sound-only (no banner, no list) IF the focused
    /// sub-option is on, so a focused turn-end is an audible cue without a
    /// redundant banner; when inactive they interrupt like any other banner.
    /// A turn-done event only reaches this active-and-focused path when the
    /// tracker already allowed it (the focused sub-option gates emission too).
    ///
    /// Static, nonisolated, and pure so the contract is unit-testable without
    /// constructing a `UNUserNotificationCenter` (which requires a real app
    /// bundle).
    nonisolated static func foregroundPresentationOptions(
        isAppActive: Bool,
        isTurnDone: Bool = false,
        preferences: NotificationPreferences
    ) -> UNNotificationPresentationOptions {
        if isTurnDone {
            guard preferences.shouldDeliverTurnDone() else {
                return []
            }
            if isAppActive {
                return preferences.shouldDeliverTurnDoneWhenFocused() && preferences.sound
                    ? [.sound]
                    : []
            }
            var options: UNNotificationPresentationOptions = [.banner, .list]
            if preferences.sound {
                options.insert(.sound)
            }
            return options
        }

        guard preferences.shouldDeliverNeedsAttention() else {
            return []
        }

        if isAppActive {
            return [.list]
        }

        var options: UNNotificationPresentationOptions = [.banner, .list]
        if preferences.shouldPlaySoundForNeedsAttention() {
            options.insert(.sound)
        }
        return options
    }

    /// Whether an event of this kind may be delivered at all, given the user's
    /// preferences. Needs-attention and turn-done ride independent toggles.
    nonisolated static func shouldDeliver(
        _ event: WorkspaceNotificationEvent,
        preferences: NotificationPreferences
    ) -> Bool {
        switch event.kind {
        case .needsAttention:
            preferences.shouldDeliverNeedsAttention()
        case .turnDone:
            preferences.shouldDeliverTurnDone()
        }
    }

    private func notificationContent(for event: WorkspaceNotificationEvent) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        switch event.kind {
        case .needsAttention:
            content.title = String(
                localized: "\(event.agentKind.shortName) needs attention",
                comment:
                    "Notification title shown when a background agent workspace transitions to needs-attention. Argument is the agent product name (e.g. Claude, Codex, Shell)."
            )
            content.body = String(
                localized: "A background workspace is waiting for you.",
                comment: "Notification body for workspace-needs-attention banners."
            )
        case .turnDone:
            content.title = String(
                localized: "\(event.agentKind.shortName) finished your turn",
                comment:
                    "Notification title shown when a background agent finishes its turn and is waiting for the user's next message. Argument is the agent product name (e.g. Claude, Codex)."
            )
            content.body = String(
                localized: "It's your turn — \(event.agentKind.shortName) is waiting for your next message.",
                comment: "Notification body for turn-done banners. Argument is the agent product name."
            )
        }
        return content
    }
    func postAuthorizedWorkspaceNotification(_ event: WorkspaceNotificationEvent) {
        let preferences = preferencesProvider()
        guard Self.shouldDeliver(event, preferences: preferences) else {
            return
        }

        let content = notificationContent(for: event)
        content.subtitle = notificationSubtitle(for: event, preferences: preferences)
        content.categoryIdentifier = Category.workspaceNeedsAttention
        content.interruptionLevel = preferences.needsAttentionInterruptionLevel.userNotificationLevel
        let playsSound: Bool =
            switch event.kind {
            case .needsAttention: preferences.shouldPlaySoundForNeedsAttention()
            case .turnDone: preferences.shouldDeliverTurnDone() && preferences.sound
            }
        content.sound = playsSound ? .default : nil
        content.threadIdentifier = event.sessionID.uuidString
        var userInfo: [String: String] = [
            WorkspaceNotificationUserInfoKey.sessionID: event.sessionID.uuidString
        ]
        if event.kind == .turnDone {
            userInfo[WorkspaceNotificationUserInfoKey.kind] =
                WorkspaceNotificationUserInfoKey.turnDoneKindValue
        }
        content.userInfo = userInfo

        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )

        center.add(request) { [weak self] error in
            Task { @MainActor in
                if let error {
                    self?.logger.error("failed to post workspace notification: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    private func notificationSubtitle(
        for event: WorkspaceNotificationEvent,
        preferences: NotificationPreferences
    ) -> String {
        event.notificationSubtitle(
            showWorkspaceDetails: preferences.shouldShowWorkspaceDetails()
        )
    }

}

private extension NotificationPreferences.InterruptionLevel {
    var userNotificationLevel: UNNotificationInterruptionLevel {
        switch self {
        case .active:
            .active
        case .timeSensitive:
            .timeSensitive
        }
    }
}
