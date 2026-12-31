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
    func presentArchiveRecoveryWarning(
        _ warning: SessionPersistence.SessionRecoveryWarning
    ) -> RecoveryWarningDecision {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText =
            recoveryWarningAppearedMidSession
            ? String(
                localized: "Couldn't read your saved workspace file",
                comment: "Title for the session snapshot recovery warning raised mid-session"
            )
            : String(
                localized: "Couldn't reopen your last workspaces",
                comment: "Title for the session snapshot recovery warning"
            )
        let wasArchived = warning.archivedSnapshotURL != nil && warning.archiveError == nil
        switch (recoveryWarningAppearedMidSession, wasArchived) {
        case (true, true):
            alert.informativeText = String(
                localized:
                    "awesoMux checked the saved workspace file and couldn't read it. An exact copy was archived for recovery. Your open workspaces are untouched, but automatic session saving is paused so the saved file is not replaced without your approval.",
                comment: "Recovery warning shown mid-session after unreadable workspace data was archived"
            )
        case (true, false):
            alert.informativeText = String(
                localized:
                    "awesoMux checked the saved workspace file and couldn't read it, and couldn't archive a copy either, so it was left untouched. Your open workspaces are unaffected. Automatic session saving is paused. Keep that file, or explicitly replace it with the workspaces currently open in awesoMux.",
                comment: "Recovery warning shown mid-session when unreadable workspace data could not be archived"
            )
        case (false, true):
            alert.informativeText = String(
                localized:
                    "We couldn't read your saved workspace data, so awesoMux opened with fresh workspaces. An exact copy was archived for recovery. Automatic session saving is paused so the live saved file is not replaced without your approval.",
                comment: "Recovery warning shown after unreadable workspace data was archived"
            )
        case (false, false):
            alert.informativeText = String(
                localized:
                    "We couldn't read your saved workspace data, so awesoMux opened with fresh workspaces and left the live saved file untouched. Automatic session saving is paused. Keep that file, or explicitly replace it with the workspaces currently open in awesoMux.",
                comment: "Recovery warning shown when unreadable workspace data could not be archived"
            )
        }

        alert.accessoryView = recoveryPathAccessoryField(for: warning)

        return runBlockedRecoveryAlert(alert, warning: warning)
    }

    func presentSnapshotConflictWarning(
        _ warning: SessionPersistence.SessionRecoveryWarning
    ) -> RecoveryWarningDecision {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText =
            recoveryWarningAppearedMidSession
            ? String(
                localized: "Saved workspace data changed while awesoMux was reading it",
                comment: "Title for a session snapshot path-conflict warning raised mid-session"
            )
            : String(
                localized: "Saved workspace data changed during restore",
                comment: "Title for a session snapshot path-conflict warning"
            )
        let wasArchived = warning.archivedSnapshotURL != nil && warning.archiveError == nil
        switch (recoveryWarningAppearedMidSession, wasArchived) {
        case (true, true):
            alert.informativeText = String(
                localized:
                    "Something replaced the saved workspace file while awesoMux was checking it. awesoMux preserved the version it had already read in a recovery file. Your open workspaces are untouched, but automatic session saving is paused. Keep the live file, or explicitly replace it with the workspaces currently open in awesoMux.",
                comment:
                    "Recovery warning shown mid-session when saved workspace data changed while being read and the opened bytes were archived"
            )
        case (true, false):
            alert.informativeText = String(
                localized:
                    "Something replaced the saved workspace file while awesoMux was checking it, and awesoMux could not preserve the version it had already read. Your open workspaces are untouched, but automatic session saving is paused. Keep the live file, or explicitly replace it with the workspaces currently open in awesoMux.",
                comment:
                    "Recovery warning shown mid-session when saved workspace data changed while being read and the opened bytes could not be archived"
            )
        case (false, true):
            alert.informativeText = String(
                localized:
                    "awesoMux reopened the version it had already read and preserved those bytes in a recovery file. The live saved file changed during restore, so automatic session saving is paused. Keep the live file, or explicitly replace it with the workspaces currently open in awesoMux.",
                comment: "Recovery warning shown when saved workspace data changed during restore and the opened bytes were archived"
            )
        case (false, false):
            alert.informativeText = String(
                localized:
                    "The live saved file changed while awesoMux was reopening it, and awesoMux could not preserve the version it had already read. Automatic session saving is paused. Keep the live file, or explicitly replace it with the workspaces currently open in awesoMux.",
                comment:
                    "Recovery warning shown when saved workspace data changed during restore and the opened bytes could not be archived"
            )
        }
        alert.accessoryView = recoveryPathAccessoryField(for: warning)

        return runBlockedRecoveryAlert(alert, warning: warning)
    }

    private func runBlockedRecoveryAlert(
        _ alert: NSAlert,
        warning: SessionPersistence.SessionRecoveryWarning
    ) -> RecoveryWarningDecision {
        alert.addButton(
            withTitle: String(
                localized: "Keep Saved File",
                comment: "Safe action that leaves conflicted session snapshot data untouched"
            )
        )
        alert.addButton(
            withTitle: String(
                localized: "Replace With Current Workspaces",
                comment: "Destructive action that replaces conflicted session snapshot data"
            )
        )
        alert.buttons[0].keyEquivalent = "\r"
        alert.buttons[1].hasDestructiveAction = true
        if warning.archivedSnapshotURL != nil {
            alert.addButton(
                withTitle: String(
                    localized: "Show in Finder",
                    comment: "Action that reveals a session snapshot recovery archive"
                )
            )
            alert.addButton(
                withTitle: String(
                    localized: "Copy Path",
                    comment: "Action that copies a session snapshot recovery archive path"
                )
            )
        }

        return resolveBlockedRecoveryWarningDecision(
            runModal: { alert.runModal() },
            showArchive: {
                guard let url = warning.archivedSnapshotURL, isSafeRecoveryArchiveURL(url) else {
                    return
                }
                NSWorkspace.shared.activateFileViewerSelecting([url])
            },
            copyPath: {
                guard let path = warning.archivedSnapshotURL?.path else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(path, forType: .string)
            }
        )
    }

    func presentSanitizedRestoreWarning(
        _ warning: SessionPersistence.SessionRecoveryWarning
    ) -> RecoveryWarningDecision {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Some workspace data was adjusted"
        alert.informativeText = sanitizedRestoreMessage(warning)

        if warning.archivedSnapshotURL != nil {
            alert.accessoryView = recoveryPathAccessoryField(for: warning)
        }

        if warning.preventsInitialSave {
            return runBlockedRecoveryAlert(alert, warning: warning)
        }

        alert.addButton(withTitle: "OK")
        if warning.archivedSnapshotURL != nil {
            alert.addButton(withTitle: "Show in Finder")
            alert.addButton(withTitle: "Copy Path")
        }
        alert.buttons[0].keyEquivalent = "\r"

        switch alert.runModal() {
        case .alertSecondButtonReturn:
            if let url = warning.archivedSnapshotURL,
                isSafeRecoveryArchiveURL(url)
            {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        case .alertThirdButtonReturn:
            if let path = warning.archivedSnapshotURL?.path {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(path, forType: .string)
            }
        default:
            break
        }
        return .dismissed
    }

    private func sanitizedRestoreMessage(_ warning: SessionPersistence.SessionRecoveryWarning) -> String {
        // Mid-session the restored store is discarded — only the warning
        // survives — so "reopened your saved workspaces" would describe
        // workspaces the user is never shown.
        var informativeLines = [
            recoveryWarningAppearedMidSession
                ? String(
                    localized:
                        "awesoMux checked the saved workspace file and found data that could not be restored safely. Your open workspaces are untouched.",
                    comment: "Lead line for a sanitized-restore warning raised mid-session"
                )
                : String(
                    localized:
                        "awesoMux reopened your saved workspaces, but cleaned up data that could not be restored safely.",
                    comment: "Lead line for a sanitized-restore warning raised at launch"
                )
        ]
        if let summary = warning.sanitizationSummary {
            let adjustments = LocalizedPluralStrings.recoverySummaryLines(summary)
            if !adjustments.isEmpty {
                informativeLines.append(
                    String(
                        localized: "Some saved data couldn't be restored as it was:",
                        comment: "Heading for adjustments to reconstructed saved data, not changes to open workspaces."
                    ) + "\n" + adjustments.joined(separator: "\n")
                )
            }
        }
        if warning.archivedSnapshotURL != nil {
            informativeLines.append("The original saved workspace file was copied for recovery.")
        }
        if let archiveError = warning.archiveError {
            informativeLines.append("awesoMux could not copy the original saved workspace file: \(archiveError)")
        }
        return informativeLines.joined(separator: "\n\n")
    }

    private func recoveryPathAccessoryField(
        for warning: SessionPersistence.SessionRecoveryWarning
    ) -> NSTextField {
        let pathField = NSTextField(labelWithString: recoveryPathText(for: warning))
        pathField.isSelectable = true
        pathField.lineBreakMode = .byTruncatingMiddle
        // Size the height to the (possibly larger, at increased system text
        // sizes) font rather than pinning 22pt, which would shear descenders
        // for the low-vision user who most needs to read this recovery path.
        pathField.frame = NSRect(
            x: 0,
            y: 0,
            width: 420,
            height: ceil(pathField.fittingSize.height)
        )
        // `.byTruncatingMiddle` is visual only — VoiceOver reads the field's
        // accessibility value — but a bare path is a context-free string of
        // slashes without a label naming what it is.
        pathField.setAccessibilityLabel(recoveryPathAccessibilityLabel(for: warning))
        pathField.setAccessibilityValue(recoveryPathAccessibilityValue(for: warning))
        return pathField
    }

    private func recoveryPathText(for warning: SessionPersistence.SessionRecoveryWarning) -> String {
        if let url = warning.archivedSnapshotURL {
            return displayPath(for: url)
        }

        if let archiveError = warning.archiveError {
            return "Archive failed: \(archiveError)"
        }

        return "Archive failed."
    }

    private func recoveryPathAccessibilityLabel(
        for warning: SessionPersistence.SessionRecoveryWarning
    ) -> String {
        warning.archivedSnapshotURL == nil
            ? "Snapshot archive status"
            : "Saved snapshot location"
    }

    private func recoveryPathAccessibilityValue(
        for warning: SessionPersistence.SessionRecoveryWarning
    ) -> String {
        if let url = warning.archivedSnapshotURL {
            return url.path
        }

        return recoveryPathText(for: warning)
    }

    private func displayPath(for url: URL) -> String {
        let homePath = FileManager.default.homeDirectoryForCurrentUser.path
        guard url.path == homePath || url.path.hasPrefix(homePath + "/") else {
            return url.path
        }

        let suffix = String(url.path.dropFirst(homePath.count))
        return suffix.isEmpty ? "~" : "~" + suffix
    }

    private func isSafeRecoveryArchiveURL(_ url: URL) -> Bool {
        guard ((try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile) == true else {
            return false
        }

        let archivePath = url.resolvingSymlinksInPath().standardized.path
        let supportPath = SessionPersistence.supportDirectoryURL
            .resolvingSymlinksInPath()
            .standardized
            .path
        return archivePath.hasPrefix(supportPath + "/")
    }
}
