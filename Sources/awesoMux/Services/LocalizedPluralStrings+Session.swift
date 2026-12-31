import AwesoMuxCore
import Foundation

extension LocalizedPluralStrings {
    static func documentRevisionIndicator(
        added: Int,
        removed: Int,
        bundle: Bundle = .main
    ) -> String {
        let changed = added + removed
        let format = format(
            for: documentRevisionIndicatorKey,
            bundle: bundle,
            comment:
                "Document title-bar status after an external plan-file edit. Arguments are added lines, removed lines, and total changed lines."
        )
        return String.localizedStringWithFormat(format, added, removed, changed)
    }

    static func diagnosticsProcesses(count: Int, bundle: Bundle = .main) -> String {
        localizedPlural(
            key: diagnosticsProcessesKey,
            count: count,
            bundle: bundle,
            comment: "VoiceOver Diagnostics process count."
        )
    }

    static func diagnosticsEvents(count: Int, bundle: Bundle = .main) -> String {
        localizedPlural(
            key: diagnosticsEventsKey,
            count: count,
            bundle: bundle,
            comment: "VoiceOver Diagnostics event count."
        )
    }

    static func diagnosticsMatchingEvents(count: Int, bundle: Bundle = .main) -> String {
        localizedPlural(
            key: diagnosticsMatchingEventsKey,
            count: count,
            bundle: bundle,
            comment: "VoiceOver Diagnostics filtered event count."
        )
    }

    static func diagnosticsShowingMatchingEvents(
        visible: Int,
        total: Int,
        bundle: Bundle = .main
    ) -> String {
        let format = format(
            for: diagnosticsShowingMatchingEventsKey,
            bundle: bundle,
            comment: "Diagnostics truncation notice; arguments are visible and total matching event counts."
        )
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
        localizedPlural(
            key: bridgePermissionQueuedCountKey,
            count: count,
            bundle: bundle,
            comment:
                "Accessibility label for the remote permission banner's queue badge; argument is the number of prompts waiting behind the active one."
        )
    }

    static func commandPaletteResults(count: Int, bundle: Bundle = .main) -> String {
        localizedPlural(
            key: commandPaletteResultsKey,
            count: count,
            bundle: bundle,
            comment: "VoiceOver prefix when the command palette announces a selected result; argument is the match count."
        )
    }

    static func surfaceSearchMatches(count: Int, bundle: Bundle = .main) -> String {
        localizedPlural(
            key: surfaceSearchMatchesKey,
            count: count,
            bundle: bundle,
            comment:
                "Spoken find-bar summary before any match is selected; argument is the match count."
        )
    }

    static func pathbarUncommittedChanges(count: Int, bundle: Bundle = .main) -> String {
        localizedPlural(
            key: pathbarUncommittedChangesKey,
            count: count,
            bundle: bundle,
            comment: "Path-bar dirty-chip help and accessibility label; argument is the uncommitted change count."
        )
    }

    static func sessionManagerDaemons(count: Int, bundle: Bundle = .main) -> String {
        localizedPlural(
            key: sessionManagerDaemonsKey,
            count: count,
            bundle: bundle,
            comment: "Session Manager header summary; argument is the daemon row count."
        )
    }

    static func sessionManagerSessions(count: Int, bundle: Bundle = .main) -> String {
        localizedPlural(
            key: sessionManagerSessionsKey,
            count: count,
            bundle: bundle,
            comment: "Session Manager lifecycle group accessibility label; argument is the session count."
        )
    }

    static func sessionManagerClients(count: Int, bundle: Bundle = .main) -> String {
        localizedPlural(
            key: sessionManagerClientsKey,
            count: count,
            bundle: bundle,
            comment: "Session Manager client-count label; argument is the attached client count."
        )
    }

    static func sshSessionsSkipped(count: Int, bundle: Bundle = .main) -> String {
        localizedPlural(
            key: "ssh.sessionsSkipped",
            count: count,
            bundle: bundle,
            comment: "Number of remote sessions unavailable in the SSH session finder."
        )
    }

    static func sessionManagerAutoCleanupDays(count: Int, bundle: Bundle = .main) -> String {
        localizedPlural(
            key: sessionManagerAutoCleanupDaysKey,
            count: count,
            bundle: bundle,
            comment: "Session Manager footer accessibility policy sentence; argument is the idle-cap day count."
        )
    }

    static func settingsFontSizePoints(count: Int, bundle: Bundle = .main) -> String {
        localizedPlural(
            key: settingsFontSizePointsKey,
            count: count,
            bundle: bundle,
            comment: "Appearance settings font-size slider accessibility value; argument is the point size."
        )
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
            return localizedPlural(
                key: unit.key,
                count: unit.count,
                bundle: bundle,
                comment: "Minimum age for session cleanup in days, hours or minutes."
            )
        }
        return ListFormatter.localizedString(byJoining: parts)
    }

    static func sidebarGroupWorkspaces(count: Int, bundle: Bundle = .main) -> String {
        localizedPlural(
            key: sidebarGroupWorkspacesKey,
            count: count,
            bundle: bundle,
            comment: "Sidebar group header accessibility label component; argument is the workspace count in the group."
        )
    }

    static func sidebarAgentsNeedInput(count: Int, bundle: Bundle = .main) -> String {
        localizedPlural(
            key: sidebarAgentsNeedInputKey,
            count: count,
            bundle: bundle,
            comment: "Collapsed group accessibility phrase; argument is the needs-input agent count."
        )
    }

    static func sidebarErrors(count: Int, bundle: Bundle = .main) -> String {
        localizedPlural(
            key: sidebarErrorsKey,
            count: count,
            bundle: bundle,
            comment: "Collapsed group accessibility phrase; argument is the error-state agent count."
        )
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
            return localizedPlural(
                key: category.key,
                count: category.count,
                bundle: bundle,
                comment: "Saved workspace recovery adjustment; argument is the recorded adjustment count."
            )
        }
    }

    static func issueComments(count: Int, bundle: Bundle = .main) -> String {
        localizedPlural(
            key: "issue.discussion.comments", count: count, bundle: bundle,
            comment: "VoiceOver heading for GitHub issue discussion with its total comment count."
        )
    }

    static func localizedPlural(
        key: String,
        count: Int,
        bundle: Bundle,
        comment: StaticString
    ) -> String {
        String.localizedStringWithFormat(format(for: key, bundle: bundle, comment: comment), count)
    }
}
