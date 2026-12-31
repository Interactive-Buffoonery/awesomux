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

    // Plural keys come from Localizable.stringsdict, outside the string catalog.
    static func format(for key: String, bundle: Bundle) -> String {
        let format = bundle.localizedString(forKey: key, value: nil, table: nil)
        guard format == key, bundle !== Bundle.main else { return format }
        return Bundle.main.localizedString(forKey: key, value: nil, table: nil)
    }

    static func dockBadgeSessionsNeedAttention(
        total: Int,
        bundle: Bundle = .main
    ) -> String {
        // VoiceOver announces the number of sessions awaiting attention.
        localizedPlural(key: dockBadgeSessionsNeedAttentionKey, count: total, bundle: bundle)
    }

    static func sidebarNotifications(
        count: Int,
        bundle: Bundle = .main
    ) -> String {
        // Unread notifications in the sidebar accessibility label.
        localizedPlural(key: sidebarNotificationsKey, count: count, bundle: bundle)
    }

    static func sidebarPanes(
        count: Int,
        bundle: Bundle = .main
    ) -> String {
        // Visible panes in the workspace accessibility label.
        localizedPlural(key: sidebarPanesKey, count: count, bundle: bundle)
    }

    static func fontSizeApplied(
        points: Int,
        bundle: Bundle = .main
    ) -> String {
        // VoiceOver announces the new terminal font size in points.
        localizedPlural(key: fontSizeAppliedKey, count: points, bundle: bundle)
    }

    static func keyboardCheatsheetMatchingShortcuts(
        count: Int,
        bundle: Bundle = .main
    ) -> String {
        // Shortcuts that match the current search in the keyboard overlay.
        localizedPlural(key: keyboardCheatsheetMatchingShortcutsKey, count: count, bundle: bundle)
    }

    static func closeGroupRiskyWorkspaces(
        count: Int,
        bundle: Bundle = .main
    ) -> String {
        // Workspaces with running activity in the close-group confirmation.
        localizedPlural(key: closeGroupRiskyWorkspacesKey, count: count, bundle: bundle)
    }

    static func closeGroupWorkspacesClosed(
        count: Int,
        bundle: Bundle = .main
    ) -> String {
        // VoiceOver announces how many workspaces closed when the group still has others.
        localizedPlural(key: closeGroupWorkspacesClosedKey, count: count, bundle: bundle)
    }

    static func clearWorkspaceSessionsMayBeRunning(
        count: Int,
        bundle: Bundle = .main
    ) -> String {
        // Clear Workspace reports how many sessions it could not confirm had ended.
        localizedPlural(key: clearWorkspaceSessionsMayBeRunningKey, count: count, bundle: bundle)
    }

    static func quitOverflowSuffix(
        count: Int,
        bundle: Bundle = .main
    ) -> String {
        // The quit dialog lists three titles. This suffix counts the remaining sessions at risk.
        localizedPlural(key: quitOverflowSuffixKey, count: count, bundle: bundle)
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
        // The quit dialog takes quoted titles, the activity noun, the session count and the overflow suffix.
        let format = format(for: quitSessionsAtRiskKey, bundle: bundle)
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
        // The footer badge takes the agent count and a lowercased state such as "thinking".
        let format = format(for: footerAgentsInStateKey, bundle: bundle)
        return String.localizedStringWithFormat(format, count, stateLabel)
    }

    static func footerAgentsTotal(
        count: Int,
        bundle: Bundle = .main
    ) -> String {
        // The footer announces the total number of agent panes.
        localizedPlural(key: footerAgentsTotalKey, count: count, bundle: bundle)
    }

    static func documentTaskProgress(
        done: Int,
        total: Int,
        bundle: Bundle = .main
    ) -> String {
        // The task progress label takes completed tasks followed by total tasks.
        let format = format(for: documentTaskProgressKey, bundle: bundle)
        return String.localizedStringWithFormat(format, done, total)
    }

    static func agentPluginInstalledFolders(
        installed: Int,
        total: Int,
        bundle: Bundle = .main
    ) -> String {
        // The plugin card takes installed folders followed by total folders.
        let format = format(for: agentPluginInstalledFoldersKey, bundle: bundle)
        return String.localizedStringWithFormat(format, installed, total)
    }

    static func branchMenuMoreBranches(
        count: Int,
        bundle: Bundle = .main
    ) -> String {
        // The last row of the branch menu counts branches beyond the visible limit.
        localizedPlural(key: branchMenuMoreBranchesKey, count: count, bundle: bundle)
    }
}
