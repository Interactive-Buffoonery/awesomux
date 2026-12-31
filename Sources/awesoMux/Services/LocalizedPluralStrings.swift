import AwesoMuxCore
import Foundation

enum LocalizedPluralStrings {
    private static let dockBadgeSessionsNeedAttentionKey = "accessibility.dockBadge.sessionsNeedAttention"
    private static let sidebarNotificationsKey = "accessibility.sidebar.notifications"
    private static let sidebarPanesKey = "accessibility.sidebar.panes"
    private static let fontSizeAppliedKey = "accessibility.appearance.fontSizeApplied"
    private static let keyboardCheatsheetMatchingShortcutsKey = "keyboard.cheatsheet.matchingShortcuts"
    private static let closeGroupRiskyWorkspacesKey = "alert.closeGroup.riskyWorkspaces"
    private static let closeGroupWorkspacesClosedKey = "accessibility.closeGroup.workspacesClosed"
    private static let clearWorkspaceSessionsMayBeRunningKey = "notice.clearWorkspace.sessionsMayBeRunning"
    private static let quitOverflowSuffixKey = "alert.quit.overflowSuffix"
    private static let quitSessionsAtRiskKey = "alert.quit.sessionsAtRisk"
    private static let footerAgentsInStateKey = "accessibility.footer.agentsInState"
    private static let footerAgentsTotalKey = "accessibility.footer.agentsTotal"
    private static let documentTaskProgressKey = "accessibility.document.taskProgress"
    private static let branchMenuMoreBranchesKey = "pathbar.branchMenu.moreBranches"
    private static let agentPluginInstalledFoldersKey = "settings.agents.installedFolders"
    static let documentRevisionIndicatorKey = "document.revisionIndicator"
    static let diagnosticsProcessesKey = "accessibility.diagnostics.processes"
    static let diagnosticsEventsKey = "accessibility.diagnostics.events"
    static let diagnosticsMatchingEventsKey = "accessibility.diagnostics.matchingEvents"
    static let diagnosticsShowingMatchingEventsKey = "diagnostics.showingMatchingEvents"
    static let bridgePermissionQueuedCountKey = "accessibility.bridge.permissionQueued"
    static let commandPaletteResultsKey = "accessibility.commandPalette.results"
    static let surfaceSearchMatchesKey = "accessibility.search.matches"
    static let pathbarUncommittedChangesKey = "accessibility.pathbar.uncommittedChanges"
    static let sessionManagerDaemonsKey = "accessibility.sessionManager.daemons"
    static let sessionManagerSessionsKey = "accessibility.sessionManager.sessions"
    static let sessionManagerClientsKey = "accessibility.sessionManager.clients"
    static let sessionManagerAutoCleanupDaysKey = "accessibility.sessionManager.autoCleanupDays"
    static let settingsFontSizePointsKey = "accessibility.settings.fontSizePoints"
    static let terminalCapDaysKey = "settings.terminal.capDays"
    static let terminalCapHoursKey = "settings.terminal.capHours"
    static let terminalCapMinutesKey = "settings.terminal.capMinutes"
    static let sidebarGroupWorkspacesKey = "accessibility.sidebar.groupWorkspaces"
    static let sidebarAgentsNeedInputKey = "accessibility.sidebar.agentsNeedInput"
    static let sidebarErrorsKey = "accessibility.sidebar.errors"

    static func format(for key: String, bundle: Bundle, comment: StaticString) -> String {
        let format = String(localized: String.LocalizationValue(key), bundle: bundle, comment: comment)
        guard format == key, bundle !== Bundle.main else { return format }
        return String(localized: String.LocalizationValue(key), bundle: .main, comment: comment)
    }

    static func dockBadgeSessionsNeedAttention(
        total: Int,
        bundle: Bundle = .main
    ) -> String {
        localizedPlural(
            key: dockBadgeSessionsNeedAttentionKey,
            count: total,
            bundle: bundle,
            comment: "VoiceOver announcement; argument is the count of sessions awaiting attention."
        )
    }

    static func sidebarNotifications(
        count: Int,
        bundle: Bundle = .main
    ) -> String {
        localizedPlural(
            key: sidebarNotificationsKey,
            count: count,
            bundle: bundle,
            comment: "Accessibility label component; argument is the unread notification count."
        )
    }

    static func sidebarPanes(
        count: Int,
        bundle: Bundle = .main
    ) -> String {
        localizedPlural(
            key: sidebarPanesKey,
            count: count,
            bundle: bundle,
            comment: "Accessibility label component; argument is the visible pane count in a workspace."
        )
    }

    static func fontSizeApplied(
        points: Int,
        bundle: Bundle = .main
    ) -> String {
        localizedPlural(
            key: fontSizeAppliedKey,
            count: points,
            bundle: bundle,
            comment: "VoiceOver announcement after committing a terminal font size change; argument is the new point size."
        )
    }

    static func keyboardCheatsheetMatchingShortcuts(
        count: Int,
        bundle: Bundle = .main
    ) -> String {
        localizedPlural(
            key: keyboardCheatsheetMatchingShortcutsKey,
            count: count,
            bundle: bundle,
            comment: "Keyboard shortcuts overlay count; argument is the number of shortcuts matching the current search."
        )
    }

    static func closeGroupRiskyWorkspaces(
        count: Int,
        bundle: Bundle = .main
    ) -> String {
        localizedPlural(
            key: closeGroupRiskyWorkspacesKey,
            count: count,
            bundle: bundle,
            comment: "Body of the close-group confirmation dialog; argument is the count of workspaces with running activity."
        )
    }

    static func closeGroupWorkspacesClosed(
        count: Int,
        bundle: Bundle = .main
    ) -> String {
        localizedPlural(
            key: closeGroupWorkspacesClosedKey,
            count: count,
            bundle: bundle,
            comment:
                "VoiceOver announcement after a group close that closed the confirmed workspaces but left the group populated; argument is the closed-workspace count."
        )
    }

    static func clearWorkspaceSessionsMayBeRunning(
        count: Int,
        bundle: Bundle = .main
    ) -> String {
        localizedPlural(
            key: clearWorkspaceSessionsMayBeRunningKey,
            count: count,
            bundle: bundle,
            comment:
                "Notice and VoiceOver announcement after Clear Workspace could not confirm some of its sessions ended; argument is that count."
        )
    }

    static func quitOverflowSuffix(
        count: Int,
        bundle: Bundle = .main
    ) -> String {
        localizedPlural(
            key: quitOverflowSuffixKey,
            count: count,
            bundle: bundle,
            comment:
                "Suffix appended to the quit dialog body when more than three at-risk sessions exist. Argument is the count of sessions beyond the first three."
        )
    }

    /// Quit-dialog body. Unlike the other plural helpers this sentence's
    /// *shape* changes with count (singular names one session directly;
    /// plural leads with the count and appends a title-preview list), so the
    /// stringsdict "one"/"other" forms hold full sentences rather than just
    /// an inflected noun.
    static func quitSessionsAtRisk(
        titlePreview: String,
        activityNoun: String,
        count: Int,
        overflowSuffix: String,
        bundle: Bundle = .main
    ) -> String {
        let format = format(
            for: quitSessionsAtRiskKey,
            bundle: bundle,
            comment: "Body of the quit dialog. Arguments: quoted title previews, activity noun, at-risk session count, overflow suffix."
        )
        return String.localizedStringWithFormat(format, titlePreview, activityNoun, count, overflowSuffix)
    }

    /// Footer chip label, e.g. "2 thinking agents". Two-argument plural (count +
    /// lowercased state label) so it can't route through the count-only
    /// `localizedPlural`; modeled on `quitSessionsAtRisk`.
    static func footerAgentsInState(
        count: Int,
        stateLabel: String,
        bundle: Bundle = .main
    ) -> String {
        let format = format(
            for: footerAgentsInStateKey,
            bundle: bundle,
            comment: "Footer chip accessibility label. Arguments: agent count, lowercased state label (e.g. \"thinking\")."
        )
        return String.localizedStringWithFormat(format, count, stateLabel)
    }

    static func footerAgentsTotal(
        count: Int,
        bundle: Bundle = .main
    ) -> String {
        localizedPlural(
            key: footerAgentsTotalKey,
            count: count,
            bundle: bundle,
            comment: "Footer total accessibility label; argument is the total count of agent panes."
        )
    }

    static func documentTaskProgress(
        done: Int,
        total: Int,
        bundle: Bundle = .main
    ) -> String {
        let format = format(
            for: documentTaskProgressKey,
            bundle: bundle,
            comment: "Accessibility label component; arguments are completed task count and total task count."
        )
        return String.localizedStringWithFormat(format, done, total)
    }

    static func agentPluginInstalledFolders(
        installed: Int,
        total: Int,
        bundle: Bundle = .main
    ) -> String {
        let format = format(
            for: agentPluginInstalledFoldersKey,
            bundle: bundle,
            comment: "Agent plugin card summary; arguments are installed folder count and total folder count."
        )
        return String.localizedStringWithFormat(format, installed, total)
    }

    static func branchMenuMoreBranches(
        count: Int,
        bundle: Bundle = .main
    ) -> String {
        localizedPlural(
            key: branchMenuMoreBranchesKey,
            count: count,
            bundle: bundle,
            comment:
                "Non-clickable overflow row at the bottom of the branch foldout; argument is the count of branches beyond the visible cap."
        )
    }
}
