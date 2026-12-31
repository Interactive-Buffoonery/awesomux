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
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        defer { quitWasCancelledWithNoWindowsOpen = false }
        return QuitTerminationPolicy.terminatesAfterLastWindowClosed(
            profile: AppRuntimeProfile.current,
            quitWasCancelledWithNoWindowsOpen: quitWasCancelledWithNoWindowsOpen
        )
    }

    // Dismissing a quit alert closes the app's last window, so AppKit asks
    // applicationShouldTerminateAfterLastWindowClosed again. Without this record,
    // Cancel would bring the same alert straight back on dev builds.
    func recordQuitCancellation(dismissing alert: NSAlert?) {
        quitWasCancelledWithNoWindowsOpen = !NSApp.windows.contains {
            $0.isVisible && $0 !== alert?.window
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let triggerDescription = currentEventDescription
        lastTerminateTrigger = triggerDescription
        let isSystemInitiated = isSystemInitiatedQuit
        guard PullRequestDraftCloseGuard.permitsQuit() else { return .terminateCancel }
        let hasUnsentDrafts = PullRequestDraftCloseGuard.hasUnsentDrafts

        // The synchronous risk walk (surface enumeration + libproc sampling)
        // also runs on system quit so risky sessions can be warned about. It
        // is bounded by the open surface count; the timeout below caps only
        // the work after it. Sample once and share across all stores to avoid
        // multiplying the scan by floating-slot count. The measured libproc
        // cost was ~17–75µs per surface; libghostty FFI reads, OSC-133 sampling,
        // and `SessionPersistence.flush` remain unmeasured.
        if let ghosttyRuntime {
            let snapshots = ghosttyRuntime.currentTerminalQuitConfirmationSnapshots()
            sessionStore?.updateTerminalQuitConfirmationRisks(snapshots)
            floatingPanelController?.applyTerminalQuitConfirmationSnapshots(snapshots)
            popUpTerminalController?.applyTerminalQuitConfirmationSnapshots(snapshots)
        }
        let riskySessions =
            (sessionStore?.sessionsAtRiskOnQuit ?? [])
            + (floatingPanelController?.sessionsAtRiskOnQuit ?? [])
            + (popUpTerminalController?.sessionsAtRiskOnQuit ?? [])
        logger.info(
            "applicationShouldTerminate event=\(triggerDescription, privacy: .public) systemInitiated=\(isSystemInitiated, privacy: .public) riskySessions=\(riskySessions.count, privacy: .public)"
        )

        switch QuitTerminationPolicy.decision(
            isSystemInitiatedQuit: isSystemInitiated,
            hasRiskySessions: !riskySessions.isEmpty || hasUnsentDrafts
        ) {
        case .terminateNow:
            return deferTerminationForBridgeDrain() ? .terminateLater : .terminateNow
        case .presentSystemQuitRiskWarning:
            guard !isSystemQuitWarningPresented else {
                logger.info(
                    "applicationShouldTerminate suppressedDuplicateSystemQuitWarning event=\(triggerDescription, privacy: .public)"
                )
                // .terminateCancel, not .terminateLater: the warning's resolve
                // closure replies exactly once for the FIRST deferral. A second
                // .terminateLater would never get its reply and hang the logout.
                return .terminateCancel
            }

            isSystemQuitWarningPresented = true
            presentSystemQuitRiskWarning(
                riskySessions: riskySessions,
                triggerDescription: triggerDescription,
                hasUnsentDrafts: hasUnsentDrafts
            )
            return .terminateLater
        case .presentUserQuitRiskAlert:
            guard !isQuitRiskAlertPresented else {
                logger.info(
                    "applicationShouldTerminate suppressedDuplicateQuitRiskAlert event=\(triggerDescription, privacy: .public)"
                )
                return .terminateCancel
            }

            isQuitRiskAlertPresented = true
            presentQuitRiskAlert(riskySessions: riskySessions, hasUnsentDrafts: hasUnsentDrafts)
            return .terminateLater
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        ghosttyRuntime?.terminalBrowserSettings?.stop()
        localAPIService?.stop()
        windowOrderDiagnostics.stop()
        let riskySessionCount =
            (sessionStore?.sessionsAtRiskOnQuitCount ?? 0)
            + (floatingPanelController?.sessionsAtRiskOnQuit.count ?? 0)
            + (popUpTerminalController?.sessionsAtRiskOnQuit.count ?? 0)
        logger.info(
            "applicationWillTerminate event=\(self.lastTerminateTrigger, privacy: .public) riskySessions=\(riskySessionCount, privacy: .public)"
        )

        // Land throttled titles first so the snapshot below carries them.
        ghosttyRuntime?.flushPendingTerminalTitleWrites()
        // Drain the persistence debouncer; otherwise a Cmd-Q within the
        // 500 ms window drops the latest snapshot. Gated on the same setting
        // every other save is: quitting with restore off used to write the
        // session anyway, clobbering the snapshot the opt-out exists to keep,
        // and it would now also leave a quit-time recovery archive behind.
        //
        // An outstanding recovery replacement overrides that gate. It is an
        // explicit, user-approved write of their current workspaces over a
        // protected file, and `flush` is the only thing that drains one. The
        // mid-session continuation already completes it regardless of the
        // setting, so honouring it at quit is the consistent behaviour rather
        // than a new exception. Narrow either way: the user has to disable
        // restore in the gap between dismissing the modal and the detached
        // write resolving.
        if let sessionStore, let appSettingsStore,
            appSettingsStore.general.value.restoreWorkspaces
                || SessionPersistence.hasOutstandingRecoveryReplacement
        {
            // The recovery gate can refuse this write. `flush` waits at most
            // two seconds for an approved replacement. On timeout it performs
            // no second write to the same slow directory, so termination does
            // not look hung indefinitely; other failures still use the
            // `session-state.unsaved-` archive safety net.
            if case let .failure(error) = SessionPersistence.flush(sessionStore) {
                logger.error(
                    "applicationWillTerminate sessionFlushFailed reason=\(String(describing: error), privacy: .public)"
                )
            }
        }
        // Flush the coalesced window-frame save so a Cmd-Q within the debounce
        // window still persists the final frame.
        pendingPrimaryWindowFrameSave?.cancel()
        pendingPrimaryWindowFrameSave = nil
        pendingSystemQuitWarningTimeout?.cancel()
        pendingSystemQuitWarningTimeout = nil
        persistPrimaryWindowFrame()
        for observer in focusObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        focusObservers.removeAll()
        for name in [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didDeminiaturizeNotification,
            Notification.Name.awesoMuxWindowRoleDidChange,
            NSApplication.didChangeScreenParametersNotification,
            NSWindow.didResizeNotification,
            NSWindow.didMoveNotification,
            NSWindow.didEndLiveResizeNotification,
            NSWindow.willCloseNotification,
        ] {
            NotificationCenter.default.removeObserver(self, name: name, object: nil)
        }
        remoteConnectivityObserver?.stop()
        remoteConnectivityObserver = nil
        popUpTerminalController?.tearDown()
        // Normally empty because applicationShouldTerminate defers its reply
        // until the async ordered drain completes. Retain the bounded sweep as
        // a defensive fallback for termination paths AppKit delivers without
        // first asking the delegate.
        ghosttyRuntime?.bridgeGenerationRegistry?.drainForTermination()
    }

    /// Starts the ordered bridge drain for an already-approved quit. Returns
    /// true when AppKit must remain in `.terminateLater`; the drain owns the one
    /// eventual affirmative reply.
    @discardableResult
    private func deferTerminationForBridgeDrain() -> Bool {
        guard !isBridgeTerminationDrainInProgress else { return true }
        guard let registry = ghosttyRuntime?.bridgeGenerationRegistry,
            registry.hasTerminationWork
        else {
            return false
        }
        isBridgeTerminationDrainInProgress = true
        Task { @MainActor [self] in
            await registry.drainForTerminationBeforeExit()
            isBridgeTerminationDrainInProgress = false
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return true
    }

    func replyToApprovedTermination() {
        if !deferTerminationForBridgeDrain() {
            NSApp.reply(toApplicationShouldTerminate: true)
        }
    }
}
