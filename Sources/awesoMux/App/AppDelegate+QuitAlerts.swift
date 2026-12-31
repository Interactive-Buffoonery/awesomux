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
    var currentEventDescription: String {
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

    func presentSystemQuitRiskWarning(
        riskySessions: [TerminalSession],
        triggerDescription: String,
        hasUnsentDrafts: Bool
    ) {
        pendingSystemQuitWarningTimeout?.cancel()
        pendingSystemQuitWarningTimeout = nil

        let alert = makeSystemQuitAlert(riskySessions, hasUnsentDrafts: hasUnsentDrafts)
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

        presentSystemQuitAlert(alert, resolve: resolve)
    }

    private func presentSystemQuitAlert(_ alert: NSAlert, resolve: @escaping (SystemQuitWarningOutcome) -> Void) {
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

    private func makeSystemQuitAlert(_ riskySessions: [TerminalSession], hasUnsentDrafts: Bool) -> NSAlert {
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

        return alert
    }

    func presentQuitRiskAlert(riskySessions: [TerminalSession], hasUnsentDrafts: Bool) {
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
