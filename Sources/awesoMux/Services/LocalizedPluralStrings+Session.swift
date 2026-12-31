import AwesoMuxCore
import Foundation

extension LocalizedPluralStrings {
    static func documentRevisionIndicator(
        added: Int,
        removed: Int,
        bundle: Bundle = .main
    ) -> String {
        let changed = added + removed
        // The document title bar reports lines added, lines removed and total lines changed after an external edit.
        let format = format(for: documentRevisionIndicatorKey, bundle: bundle)
        return String.localizedStringWithFormat(format, added, removed, changed)
    }

    static func diagnosticsProcesses(count: Int, bundle: Bundle = .main) -> String {
        // VoiceOver process count in Diagnostics.
        localizedPlural(key: diagnosticsProcessesKey, count: count, bundle: bundle)
    }

    static func diagnosticsEvents(count: Int, bundle: Bundle = .main) -> String {
        // VoiceOver event count in Diagnostics.
        localizedPlural(key: diagnosticsEventsKey, count: count, bundle: bundle)
    }

    static func diagnosticsMatchingEvents(count: Int, bundle: Bundle = .main) -> String {
        // VoiceOver filtered event count in Diagnostics.
        localizedPlural(key: diagnosticsMatchingEventsKey, count: count, bundle: bundle)
    }

    static func diagnosticsShowingMatchingEvents(
        visible: Int,
        total: Int,
        bundle: Bundle = .main
    ) -> String {
        // The truncation notice takes visible matches followed by total matches.
        let format = format(for: diagnosticsShowingMatchingEventsKey, bundle: bundle)
        return String.localizedStringWithFormat(format, visible, total)
    }

    /// Accessibility label for the banner's queue badge — how many remote
    /// permission prompts wait behind the active one. The visible badge is just
    /// the number; assistive tech gets the counted noun via the stringsdict
    /// plural (never a `count == 1 ? …` switch).
    static func bridgePermissionQueuedCount(
        count: Int,
        bundle: Bundle = .main
    ) -> String {
        // Prompts waiting behind the active remote permission request.
        localizedPlural(key: bridgePermissionQueuedCountKey, count: count, bundle: bundle)
    }

    static func commandPaletteResults(count: Int, bundle: Bundle = .main) -> String {
        // VoiceOver announces the match count before the selected command.
        localizedPlural(key: commandPaletteResultsKey, count: count, bundle: bundle)
    }

    static func surfaceSearchMatches(count: Int, bundle: Bundle = .main) -> String {
        // The find bar announces the match count before a match is selected.
        localizedPlural(key: surfaceSearchMatchesKey, count: count, bundle: bundle)
    }

    static func pathbarUncommittedChanges(count: Int, bundle: Bundle = .main) -> String {
        // Uncommitted changes in the path bar help and accessibility label.
        localizedPlural(key: pathbarUncommittedChangesKey, count: count, bundle: bundle)
    }

    static func sessionManagerDaemons(count: Int, bundle: Bundle = .main) -> String {
        // Daemon rows in the Session Manager header.
        localizedPlural(key: sessionManagerDaemonsKey, count: count, bundle: bundle)
    }

    static func sessionManagerSessions(count: Int, bundle: Bundle = .main) -> String {
        // Sessions in the lifecycle group accessibility label.
        localizedPlural(key: sessionManagerSessionsKey, count: count, bundle: bundle)
    }

    static func sessionManagerClients(count: Int, bundle: Bundle = .main) -> String {
        // Clients attached to this session.
        localizedPlural(key: sessionManagerClientsKey, count: count, bundle: bundle)
    }

    static func sshSessionsSkipped(count: Int, bundle: Bundle = .main) -> String {
        // Remote sessions unavailable in the SSH session finder.
        localizedPlural(key: "ssh.sessionsSkipped", count: count, bundle: bundle)
    }

    static func sessionManagerAutoCleanupDays(count: Int, bundle: Bundle = .main) -> String {
        // Idle days before automatic cleanup in the Session Manager footer.
        localizedPlural(key: sessionManagerAutoCleanupDaysKey, count: count, bundle: bundle)
    }

    static func settingsFontSizePoints(count: Int, bundle: Bundle = .main) -> String {
        // Point size announced for the Appearance slider.
        localizedPlural(key: settingsFontSizePointsKey, count: count, bundle: bundle)
    }

    static func terminalCapAge(minutes: Int, bundle: Bundle = .main) -> String {
        // The settings stepper writes whole days, but config.toml accepts minutes.
        let units = [
            (key: terminalCapDaysKey, count: minutes / 1440),
            (key: terminalCapHoursKey, count: minutes % 1440 / 60),
            (key: terminalCapMinutesKey, count: minutes % 60),
        ]
        let parts = units.compactMap { unit -> String? in
            guard unit.count > 0 else { return nil }
            // Minimum age for cleanup in days, hours or minutes.
            return localizedPlural(key: unit.key, count: unit.count, bundle: bundle)
        }
        return ListFormatter.localizedString(byJoining: parts)
    }

    static func sidebarGroupWorkspaces(count: Int, bundle: Bundle = .main) -> String {
        // Workspaces in the sidebar group header accessibility label.
        localizedPlural(key: sidebarGroupWorkspacesKey, count: count, bundle: bundle)
    }

    static func sidebarAgentsNeedInput(count: Int, bundle: Bundle = .main) -> String {
        // Agents waiting for input in a collapsed group.
        localizedPlural(key: sidebarAgentsNeedInputKey, count: count, bundle: bundle)
    }

    static func sidebarErrors(count: Int, bundle: Bundle = .main) -> String {
        // Agents reporting an error in a collapsed group.
        localizedPlural(key: sidebarErrorsKey, count: count, bundle: bundle)
    }

    /// Counts are recorded adjustments, not unique objects: one name can be
    /// adjusted more than once, and each pane keeps its own working directory.
    static func recoverySummaryLines(
        _ summary: SessionRestoreSanitizationSummary,
        bundle: Bundle = .main
    ) -> [String] {
        let nameAdjustments =
            summary.groupNameAdjustments
            + summary.sessionTitleAdjustments + summary.paneTitleAdjustments
        let directoryAdjustments =
            summary.sessionWorkingDirectoryAdjustments
            + summary.paneWorkingDirectoryAdjustments
        let categories: [(count: Int, key: String)] = [
            (summary.droppedGroups, "alert.recovery.removedGroups"),
            (summary.collapsedLayouts, "alert.recovery.replacedLayouts"),
            (summary.droppedDocumentTabs, "alert.recovery.skippedDocumentTabs"),
            (nameAdjustments, "alert.recovery.nameAdjustments"),
            (summary.mergedGroups, "alert.recovery.mergedGroups"),
            (directoryAdjustments, "alert.recovery.workingDirectories"),
            (summary.activePaneFallbacks, "alert.recovery.paneSelections"),
            (summary.selectedSessionFallbacks, "alert.recovery.workspaceSelections"),
        ]
        return categories.compactMap { category in
            guard category.count > 0 else { return nil }
            // Adjustments of this kind during workspace recovery.
            return localizedPlural(key: category.key, count: category.count, bundle: bundle)
        }
    }

    static func issueComments(count: Int, bundle: Bundle = .main) -> String {
        // VoiceOver announces the total comment count in the issue discussion heading.
        localizedPlural(key: "issue.discussion.comments", count: count, bundle: bundle)
    }

    static func localizedPlural(
        key: String,
        count: Int,
        bundle: Bundle
    ) -> String {
        String.localizedStringWithFormat(format(for: key, bundle: bundle), count)
    }
}
