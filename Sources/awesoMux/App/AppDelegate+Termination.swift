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
    private func recordQuitCancellation(dismissing alert: NSAlert?) {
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

    private func replyToApprovedTermination() {
        if !deferTerminationForBridgeDrain() {
            NSApp.reply(toApplicationShouldTerminate: true)
        }
    }
}

extension AppDelegate {
    private var currentEventDescription: String {
        guard let event = NSApp.currentEvent else {
            return "nil"
        }

        return "type=\(event.type.rawValue) modifiers=\(event.modifierFlags.rawValue)"
    }

    private enum SystemQuitWarningOutcome: String {
        case timedOut
        case userCancelled
        case userConfirmed
    }

    private func presentSystemQuitRiskWarning(
        riskySessions: [TerminalSession],
        triggerDescription: String,
        hasUnsentDrafts: Bool
    ) {
        pendingSystemQuitWarningTimeout?.cancel()
        pendingSystemQuitWarningTimeout = nil

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(
            localized: "Quit awesoMux?",
            comment: "Title of the system quit warning dialog shown when sessions have running activity."
        )
        alert.informativeText =
            quitRiskDetails(riskySessions, hasUnsentDrafts: hasUnsentDrafts) + "\n\n"
            + (hasUnsentDrafts
                ? String(
                    localized: "Quit will be canceled unless you confirm.",
                    comment: "Quit warning with unsent pull request drafts and no timeout")
                : String(
                    localized: "macOS will quit awesoMux automatically in a few seconds unless you cancel.",
                    comment: "System quit warning body explaining the alert times out and defaults to quitting."
                ))

        // Cancel added first → NSAlert auto-makes it the Return-key default,
        // matching every other destructive alert in this file (accidental
        // Return must not destroy work). The timeout below — not the
        // keyboard default — is what makes this dialog resolve to quit if
        // the user doesn't respond in time.
        alert.addButton(
            withTitle: String(
                localized: "Cancel",
                comment: "Default button on the system quit warning dialog. Cancels the system-initiated quit."
            ))
        let quitButton = alert.addButton(
            withTitle: String(
                localized: "Quit Anyway",
                comment: "Destructive button on the system quit warning dialog. Quits the app despite running activity."
            ))
        quitButton.hasDestructiveAction = true

        var didResolve = false
        // Strong self on purpose: this closure owes NSApp a
        // reply(toApplicationShouldTerminate:) — a weak self that early-returns
        // would swallow it and hang the logout. No cycle: the closure lives
        // only in the timeout work item and the alert completion, both of
        // which are done once it fires. `alert` stays weak because the sheet
        // completion handler is retained by the alert itself.
        let resolve: (SystemQuitWarningOutcome) -> Void = { [self, weak alert] outcome in
            guard !didResolve else { return }
            didResolve = true
            pendingSystemQuitWarningTimeout?.cancel()
            pendingSystemQuitWarningTimeout = nil
            isSystemQuitWarningPresented = false
            logger.info(
                "applicationShouldTerminate systemQuitWarningResolved event=\(triggerDescription, privacy: .public) outcome=\(outcome.rawValue, privacy: .public) riskySessions=\(riskySessions.count, privacy: .public)"
            )
            // Only the timeout path still has the alert on screen; a button
            // click already dismissed it before its completion ran. End the
            // presentation the documented way for each mode: endSheet for
            // beginSheetModal, abortModal for runModal (the pending
            // reply/completion then no-ops via didResolve).
            if let alert {
                if let sheetParent = alert.window.sheetParent {
                    sheetParent.endSheet(alert.window)
                } else if alert.window.isVisible {
                    NSApp.abortModal()
                    alert.window.orderOut(nil)
                }
            }
            if outcome == .userCancelled
                || (outcome == .timedOut && PullRequestDraftCloseGuard.hasUnsentDrafts)
                || (!hasUnsentDrafts && PullRequestDraftCloseGuard.hasUnsentDrafts)
                || !PullRequestDraftCloseGuard.permitsQuit()
            {
                recordQuitCancellation(dismissing: alert)
                NSApp.reply(toApplicationShouldTerminate: false)
            } else {
                replyToApprovedTermination()
            }
        }

        let timeout = DispatchWorkItem {
            MainActor.assumeIsolated {
                resolve(.timedOut)
            }
        }
        pendingSystemQuitWarningTimeout = timeout
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.systemQuitWarningTimeout,
            execute: timeout
        )

        let reply: (NSApplication.ModalResponse) -> Void = { response in
            // Cancel = first button, Quit Anyway = second button (matches
            // presentQuitRiskAlert's convention).
            resolve(response == .alertSecondButtonReturn ? .userConfirmed : .userCancelled)
        }

        // Pattern adapted from ghostty-org/ghostty
        // macos/Sources/App/macOS/AppDelegate.swift (MIT): system shutdown gets
        // a short warning plus NSApp.reply(toApplicationShouldTerminate:), with
        // timeout defaulting to quit so loginwindow is not held indefinitely.
        switch quitAlertPresentationTarget() {
        case .sheet(let window):
            alert.beginSheetModal(for: window, completionHandler: reply)
        case .appModal:
            reply(alert.runModal())
        }
    }

    private func presentQuitRiskAlert(riskySessions: [TerminalSession], hasUnsentDrafts: Bool) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(
            localized: "Quit awesoMux?",
            comment: "Title of the quit confirmation dialog shown when sessions have running activity."
        )
        alert.informativeText = quitRiskDetails(riskySessions, hasUnsentDrafts: hasUnsentDrafts)

        // Cancel is intentionally first so it's the default (Return-key)
        // button — accidental Return on this dialog must NOT destroy work.
        // The destructive button is marked so VoiceOver announces it as
        // such and macOS renders it accordingly.
        alert.addButton(
            withTitle: String(
                localized: "Cancel",
                comment: "Default button on the quit confirmation dialog. Cancels the quit."
            ))
        let quitButton = alert.addButton(
            withTitle: String(
                localized: "Quit Anyway",
                comment: "Destructive button on the quit confirmation dialog. Quits the app despite running activity."
            ))
        quitButton.hasDestructiveAction = true
        alert.informativeText +=
            "\n\n"
            + String(
                localized: "Press ⌘Return to quit anyway. Esc cancels.",
                comment: "Keyboard hint line on the quit confirmation dialog."
            )

        let reply: (NSApplication.ModalResponse) -> Void = { [weak self, weak alert] response in
            self?.isQuitRiskAlertPresented = false
            // Cancel = first button, Quit Anyway = second button.
            guard response == .alertSecondButtonReturn,
                hasUnsentDrafts || !PullRequestDraftCloseGuard.hasUnsentDrafts,
                PullRequestDraftCloseGuard.permitsQuit()
            else {
                self?.recordQuitCancellation(dismissing: alert)
                NSApp.reply(toApplicationShouldTerminate: false)
                return
            }
            self?.replyToApprovedTermination()
        }

        switch quitAlertPresentationTarget() {
        case .sheet(let window):
            alert.beginSheetModal(
                for: window,
                keyboardAccept: quitButton,
                completionHandler: reply
            )
        case .appModal:
            // No suitable window: present app-modal. We're already on
            // @MainActor inside applicationShouldTerminate, so call runModal
            // directly — no Task hop, no reply race.
            reply(alert.runModal(keyboardAccept: quitButton))
        }
    }

    private func quitRiskDetails(_ riskySessions: [TerminalSession], hasUnsentDrafts: Bool) -> String {
        var details: [String] = []
        if !riskySessions.isEmpty { details.append(quitRiskInformativeText(for: riskySessions)) }
        if hasUnsentDrafts { details.append(PullRequestDraftCloseGuard.quitDetail) }
        return details.joined(separator: "\n\n")
    }

    private enum QuitAlertPresentationTarget {
        case sheet(NSWindow)
        case appModal
    }

    private func quitAlertPresentationTarget() -> QuitAlertPresentationTarget {
        let orderedWindows = NSApp.orderedWindows
        let focusedWindows = [NSApp.mainWindow, NSApp.keyWindow].compactMap { $0 }

        func candidate(
            for window: NSWindow?
        ) -> QuitAlertPresentationPolicy.WindowCandidate<ObjectIdentifier>? {
            guard let window else { return nil }
            return QuitAlertPresentationPolicy.WindowCandidate(
                id: ObjectIdentifier(window),
                isVisible: window.isVisible,
                canBecomeMain: window.canBecomeMain,
                hasAttachedSheet: window.attachedSheet != nil,
                isAttachedSheet: window.sheetParent != nil
            )
        }

        let target = QuitAlertPresentationPolicy.target(
            mainWindow: candidate(for: NSApp.mainWindow),
            keyWindow: candidate(for: NSApp.keyWindow),
            orderedWindows: orderedWindows.compactMap { candidate(for: $0) }
        )

        switch target {
        case .sheet(let id):
            guard
                let window = (focusedWindows + orderedWindows).first(where: {
                    ObjectIdentifier($0) == id
                })
            else {
                return .appModal
            }
            return .sheet(window)
        case .appModal:
            return .appModal
        }
    }

    private func quitRiskInformativeText(for sessions: [TerminalSession]) -> String {
        let titlePreview = sessions.prefix(3)
            .map { "“\(AwesoMuxApp.sanitizedAlertTitle($0.title))”" }
            .joined(separator: ", ")
        let extra =
            sessions.count > 3
            ? LocalizedPluralStrings.quitOverflowSuffix(count: sessions.count - 3)
            : ""
        // Tailor the noun to the actual cause. "Agent activity"
        // would lie to a user who is only running shell processes (vim, ssh,
        // npm) — VoiceOver users in particular have no other channel to
        // disambiguate why the prompt fired.
        let activityNoun: String
        let hasAgent = sessions.contains { $0.panes.contains { $0.agentKind != .shell } }
        let hasShell = sessions.contains {
            $0.panes.contains { $0.agentKind == .shell && $0.isQuitRisk() }
        }
        switch (hasAgent, hasShell) {
        case (true, true):
            activityNoun = String(
                localized: "running work",
                comment: "Activity noun in the quit dialog body when both agents and shell processes are at risk."
            )
        case (true, false):
            activityNoun = String(
                localized: "agent activity",
                comment: "Activity noun in the quit dialog body when only agents are at risk."
            )
        case (false, true), (false, false):
            // (false, true) is the shell-only case. (false, false) is
            // unreachable from the quit gate — any at-risk session has a risky
            // agent or shell pane — but fall back to the shell noun defensively.
            activityNoun = String(
                localized: "a running shell process",
                comment: "Activity noun in the quit dialog body when only shell processes are at risk."
            )
        }

        return LocalizedPluralStrings.quitSessionsAtRisk(
            titlePreview: titlePreview,
            activityNoun: activityNoun,
            count: sessions.count,
            overflowSuffix: extra
        )
    }
}
