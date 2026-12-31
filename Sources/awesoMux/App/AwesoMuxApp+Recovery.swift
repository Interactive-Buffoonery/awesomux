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
        alert.informativeText = recoveryReplacementFailureText(error)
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

    private func recoveryReplacementFailureText(
        _ error: SessionPersistence.RecoverySnapshotReplacementError
    ) -> String {
        switch error {
        case .snapshotTooLarge:
            return String(
                localized:
                    "The workspaces currently open in awesoMux are too large to save safely. The existing saved file was kept and automatic session saving remains paused. Close or simplify workspaces, then choose Review Recovery Options in the main window to try again.",
                comment: "Recovery replacement failure shown when current workspace data exceeds the snapshot size limit"
            )
        case .warningNotActive, .writeFailed:
            return String(
                localized:
                    "awesoMux couldn't replace the saved workspace file. The existing file was kept and automatic session saving remains paused.",
                comment: "Recovery replacement failure shown after an owner-only snapshot write fails"
            )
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
