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
    /// Persist the session store, gated on `general.restoreWorkspaces`.
    /// When restore is disabled the user has opted out of session
    /// persistence — saving a fresh, empty store on every onAppear /
    /// onChange would clobber the previous session-state.json and make
    /// re-enabling restore unable to recover the prior state.
    func saveSessionIfRestoreEnabled() {
        Self.saveSessionIfRestoreEnabled(
            sessionStore,
            settings: appSettingsStore,
            failure: $sessionSaveFailure
        )
    }

    /// The same save, reachable without an `AwesoMuxApp` value. The store holds
    /// `onDisplayOnlyTitleWrite` for its whole lifetime, so that closure
    /// captures these three references rather than a copy of the App struct —
    /// a struct copy carries the Scene's `@State` boxes, one of which owns the
    /// store, and would close the cycle back onto it.
    @MainActor
    static func saveSessionIfRestoreEnabled(
        _ store: SessionStore,
        settings: AppSettingsStore,
        failure: Binding<SessionPersistence.RecoverySnapshotReplacementError?>,
        reason: SessionPersistence.SaveReason = .structural
    ) {
        guard settings.general.value.restoreWorkspaces else {
            failure.wrappedValue = nil
            return
        }
        SessionPersistence.save(store, reason: reason) { result in
            recordSessionSaveResult(result, in: failure)
        }
    }

    func notificationPrimeInputs(isLaunchEvaluation: Bool) -> NotificationPrimePolicy.Inputs {
        let preferences = NotificationPreferences(config: appSettingsStore.notifications.value)
        return .init(
            // A group can hold `sessions: []`, so group count is not workspace
            // count — priming for a user with no terminal is the same class of
            // bug as priming at launch.
            hasEligibleSession: sessionStore.groups.contains { !$0.sessions.isEmpty },
            isLaunchEvaluation: isLaunchEvaluation,
            tourIsVisible: firstRunTourController.isVisible,
            anyChannelEnabled: preferences.shouldDeliverNeedsAttention()
                || preferences.shouldDeliverTurnDone(),
            requestInFlight: appDelegate.isNotificationRequestInFlight,
            // Deliberately permissive: the bridge re-checks real authorization
            // status asynchronously before showing anything. This policy's
            // job here is ordering (don't ask before the tour/workspace
            // exist), not authorization state.
            isNotDetermined: true)
    }

    private func handleSessionSaveResult(
        _ result: Result<Void, SessionPersistence.RecoverySnapshotReplacementError>
    ) {
        Self.recordSessionSaveResult(result, in: $sessionSaveFailure)
    }

    static func recordSessionSaveResult(
        _ result: Result<Void, SessionPersistence.RecoverySnapshotReplacementError>,
        in failure: Binding<SessionPersistence.RecoverySnapshotReplacementError?>
    ) {
        switch result {
        case .success:
            failure.wrappedValue = nil
        case let .failure(error):
            failure.wrappedValue = error
        }
    }

    /// Display-only title writes do not trigger `.onChange(of: sessionStore.groups)`.
    /// Install this once on the Scene-owned store to schedule their saves.
    func installDisplayOnlyTitleSaveHandler() {
        sessionStore.onDisplayOnlyTitleWrite = {
            [weak sessionStore, appSettingsStore, failure = $sessionSaveFailure] in
            guard let sessionStore else { return }
            Self.saveSessionIfRestoreEnabled(
                sessionStore,
                settings: appSettingsStore,
                failure: failure,
                reason: .displayOnlyTitle
            )
        }
    }

    /// The setting's two edges are not symmetric. Turning it ON is a chance to
    /// tell the user that the snapshot on disk is unreadable before a save
    /// attempts the same validation. Turning it OFF has to drop
    /// a write the debouncer already captured, which no longer re-reads the
    /// setting, and re-arm validation so a later opt-in re-inspects a file that
    /// may have changed while nothing was watching it.
    func restoreWorkspacesSettingDidChange(isEnabled: Bool) {
        guard isEnabled else {
            SessionPersistence.restoreWorkspacesDidTurnOff()
            return
        }
        guard !isRecoveryReplacementInProgress else { return }
        let warning = SessionPersistence.validateSnapshotForNewlyEnabledRestore()
        // Only a warning that actually paused saving is worth raising. The
        // restored store is discarded, so a sanitization notice would be
        // describing workspaces the user is never going to see.
        //
        // Deliberately no catch-up save on the clean path. Launching with
        // restore off builds a bare `SessionStore`, so saving here would write
        // that empty store over a healthy saved session inside the debounce
        // window — the exact clobber `saveSessionIfRestoreEnabled`'s own doc
        // comment exists to prevent. The next real mutation persists.
        guard warning?.preventsInitialSave == true else { return }
        recoveryWarning = warning
        recoveryWarningAppearedMidSession = true
        didPresentRecoveryWarning = false
        // Hopped off the view update: `presentRecoveryWarningIfNeeded` spins a
        // nested modal runloop, and the replacement path re-enters `runModal` in
        // a retry loop. Running that inside a SwiftUI change body is a wedge.
        Task { @MainActor in
            presentRecoveryWarningIfNeeded()
        }
    }

    func presentRecoveryWarningIfNeeded() {
        guard let warning = recoveryWarning, !didPresentRecoveryWarning else {
            return
        }

        didPresentRecoveryWarning = true

        let decision: RecoveryWarningDecision
        switch warning.kind {
        case .archivedSnapshot:
            decision = presentArchiveRecoveryWarning(warning)
        case .snapshotConflict:
            decision = presentSnapshotConflictWarning(warning)
        case .sanitizedRestore:
            decision = presentSanitizedRestoreWarning(warning)
        }

        guard decision == .replaceSavedFile else {
            if shouldAcknowledgeRecoveryWarning(
                decision: decision,
                allowsAutomaticWritesAfterAcknowledgement:
                    SessionPersistence.canAcknowledgeRecoveryWarning(warning)
            ) {
                Self.acknowledgeRecoveryWarning(
                    warning,
                    thenSaving: appSettingsStore.general.value.restoreWorkspaces
                        ? sessionStore : nil,
                    recoveryWarning: $recoveryWarning,
                    failure: $sessionSaveFailure
                )
            } else if !warning.preventsInitialSave {
                recoveryWarning = nil
            }
            return
        }

        beginRecoveryReplacement(warning)
    }

    @MainActor
    static func acknowledgeRecoveryWarning(
        _ warning: SessionPersistence.SessionRecoveryWarning,
        thenSaving store: SessionStore?,
        recoveryWarning: Binding<SessionPersistence.SessionRecoveryWarning?>,
        failure: Binding<SessionPersistence.RecoverySnapshotReplacementError?>
    ) {
        guard
            SessionPersistence.acknowledgeRecoveryWarning(
                warning,
                thenSaving: store,
                completion: { recordSessionSaveResult($0, in: failure) }
            )
        else { return }
        // The catch-up save can synchronously revalidate the file and raise a new gate.
        recoveryWarning.wrappedValue = SessionPersistence.activeRecoveryWarning
        if recoveryWarning.wrappedValue == nil {
            failure.wrappedValue = nil
        }
    }

    private func beginRecoveryReplacement(
        _ warning: SessionPersistence.SessionRecoveryWarning
    ) {
        guard !isRecoveryReplacementInProgress else { return }
        recoveryReplacementSuccessID = nil
        isRecoveryReplacementInProgress = true
        postAccessibilityAnnouncement(
            String(
                localized: "Replacing saved workspace data",
                comment: "VoiceOver announcement when a recovery replacement starts"
            )
        )
        Task { @MainActor in
            await completeRecoveryReplacement(warning)
            isRecoveryReplacementInProgress = false
        }
    }

    private func completeRecoveryReplacement(
        _ warning: SessionPersistence.SessionRecoveryWarning
    ) async {
        var replacementDecision = RecoveryWarningDecision.replaceSavedFile
        while replacementDecision == .replaceSavedFile {
            switch await SessionPersistence.replaceSnapshotAfterRecovery(
                with: sessionStore,
                warning: warning,
                catchUpSaveCompletion: handleSessionSaveResult
            ) {
            case .success:
                recoveryWarning = nil
                showRecoveryReplacementSuccess()
                return
            case let .failure(error):
                replacementDecision = presentRecoveryReplacementFailure(error)
            }
        }
    }

    private func showRecoveryReplacementSuccess() {
        let successID = UUID()
        recoveryReplacementSuccessID = successID
        postAccessibilityAnnouncement(
            String(
                localized: "Saved workspace data replaced",
                comment: "VoiceOver announcement after a recovery replacement succeeds"
            )
        )
        Task { @MainActor in
            try? await ContinuousClock().sleep(for: .seconds(5))
            if recoveryReplacementSuccessID == successID {
                recoveryReplacementSuccessID = nil
            }
        }
    }

    private func presentRecoveryReplacementFailure(
        _ error: SessionPersistence.RecoverySnapshotReplacementError
    ) -> RecoveryWarningDecision {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(
            localized: "Couldn't replace saved workspace data",
            comment: "Title for a failed explicit session recovery replacement"
        )
        switch error {
        case .snapshotTooLarge:
            alert.informativeText = String(
                localized:
                    "The workspaces currently open in awesoMux are too large to save safely. The existing saved file was kept and automatic session saving remains paused. Close or simplify workspaces, then choose Review Recovery Options in the main window to try again.",
                comment: "Recovery replacement failure shown when current workspace data exceeds the snapshot size limit"
            )
        case .warningNotActive, .writeFailed:
            alert.informativeText = String(
                localized:
                    "awesoMux couldn't replace the saved workspace file. The existing file was kept and automatic session saving remains paused.",
                comment: "Recovery replacement failure shown after an owner-only snapshot write fails"
            )
        }
        if recoveryReplacementFailurePresentation(for: error) == .reviewAfterStateChange {
            alert.addButton(
                withTitle: String(
                    localized: "Keep Saved File",
                    comment: "Safe action after an oversized session recovery replacement"
                )
            )
            alert.buttons[0].keyEquivalent = "\r"
            alert.runModal()
            return .keepSavedFile
        }

        alert.addButton(
            withTitle: String(
                localized: "Keep Saved File",
                comment: "Safe action after a failed session recovery replacement"
            )
        )
        alert.addButton(
            withTitle: String(
                localized: "Try Replace Again",
                comment: "Retry action after a failed session recovery replacement"
            )
        )
        alert.buttons[0].keyEquivalent = "\r"
        alert.buttons[1].hasDestructiveAction = true

        switch alert.runModal() {
        case .alertSecondButtonReturn:
            return .replaceSavedFile
        default:
            return .keepSavedFile
        }
    }

    func reviewRecoveryWarning() {
        guard
            !isRecoveryReplacementInProgress,
            let didPresent = RecoveryWarningPresentationPolicy.didPresentAfterReviewRequest(
                hasWarning: recoveryWarning != nil
            )
        else {
            return
        }
        didPresentRecoveryWarning = didPresent
        presentRecoveryWarningIfNeeded()
    }

    private func presentArchiveRecoveryWarning(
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

    private func presentSnapshotConflictWarning(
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

    private func presentSanitizedRestoreWarning(
        _ warning: SessionPersistence.SessionRecoveryWarning
    ) -> RecoveryWarningDecision {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Some workspace data was adjusted"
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
        alert.informativeText = informativeLines.joined(separator: "\n\n")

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

enum WorkspaceCommandShortcutPolicy {
    static func canRun(
        isAnySheetPresented: Bool,
        isCommandPaletteVisible: Bool,
        hasTarget: Bool
    ) -> Bool {
        !isAnySheetPresented && !isCommandPaletteVisible && hasTarget
    }
}
