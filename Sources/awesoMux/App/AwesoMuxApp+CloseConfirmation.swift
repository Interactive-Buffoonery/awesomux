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
    enum CloseConfirmDecision {
        case proceed
        case userCancelled
        case suppressed
    }

    /// Snapshot risk when opening the dialog. A confirmed close still proceeds
    /// if the agent finishes while the dialog is open.
    ///
    /// Closing also destroys a bridged daemon session that would survive quit.
    /// Use `isCloseRisk(at:)` so foreground work such as Vim can trigger the
    /// warning even when the agent is idle.
    ///
    /// - Parameter alsoGateOnPaneActionConfirm: Also honor
    ///   `confirmDestructivePaneActionWithRunningAgent` for the ⌘W single-pane
    ///   route; see `closeWorkspace(_:alsoGateOnPaneActionConfirm:)`.
    @MainActor
    func confirmCloseIfNeeded(
        _ session: TerminalSession,
        displayedTitle: String,
        alsoGateOnPaneActionConfirm: Bool = false
    ) -> CloseConfirmDecision {
        let workspaces = appSettingsStore.workspaces.value
        // Check both the main session AND any backgrounded floating-panel
        // session bound to this workspace. `evictFloatingSlot` tears down
        // floating sessions unconditionally as part of close, so a workspace
        // with an idle sidebar pane but a running agent in its floating slot
        // would otherwise be killed silently. Close-scoped (see doc above),
        // unlike the ⌘Q path's `floatingPanelController.sessionsAtRiskOnQuit`.
        let now = Date()
        let mainAtRisk = session.isCloseRisk(at: now)
        let floatingAtRisk = floatingPanelController.hasRiskyFloatingSessionsOnClose(for: session.id)
        let confirmEnabled =
            workspaces.confirmCloseWithRunningAgent
            || (alsoGateOnPaneActionConfirm && workspaces.confirmDestructivePaneActionWithRunningAgent)
        guard confirmEnabled,
            mainAtRisk || floatingAtRisk
        else {
            return .proceed
        }

        guard !isCloseConfirmAlertPresented else { return .suppressed }
        isCloseConfirmAlertPresented = true
        defer { isCloseConfirmAlertPresented = false }

        logCloseRiskConfirmation(
            trigger: "close-workspace",
            session: session,
            at: now,
            floatingPanelAtRisk: floatingAtRisk
        )

        let displayTitle = Self.sanitizedAlertTitle(displayedTitle)

        let inputs = Self.closeWorkspaceConfirmationInputs(
            session: session,
            floatingAtRisk: floatingAtRisk,
            at: now
        )

        let body = DestructivePaneActionConfirmationPolicy.confirmationBody(
            action: .closeWorkspace,
            displayTitle: displayTitle,
            agentKind: inputs.singlePane?.agentKind,
            sampledComm: inputs.singlePane?.sampledComm,
            riskReason: inputs.riskReason,
            riskyPaneCount: inputs.riskyPaneCount
        )

        let oneLineTitle = displayedTitle.components(separatedBy: .newlines).joined(separator: " ")
        let target = String(oneLineTitle.unicodeScalars.filter { !UnicodeHygiene.isUnsafePathScalar($0) })
        return confirmClose(
            .closeWorkspace, title: String(localized: "Close workspace?", comment: "Title of the close-workspace confirmation dialog."),
            body: body,
            target: "\u{2068}\(target)\u{2069}"
        )
    }

    @MainActor
    private func confirmClose(
        _ action: DestructivePaneActionConfirmationPolicy.Action,
        title: String,
        body: String,
        target: String
    ) -> CloseConfirmDecision {
        let panel = AppDialog.confirmation(
            AwModalConfiguration(
                title: title, body: body, confirmTitle: action.destructiveButtonTitle,
                cancelTitle: String(localized: "Cancel"), keyboardHint: action.keyboardHint)
        ) {
            ViewThatFits(in: .vertical) {
                closeConfirmationTarget(target)
                ScrollView { closeConfirmationTarget(target) }
            }
            .frame(maxHeight: 180)
            .fixedSize(horizontal: false, vertical: true)
        }
        panel.setAccessibilitySubrole(.dialog)
        panel.setAccessibilityModal(true)
        return switch panel.runAppModal() {
        case .OK: .proceed
        case .cancel: .userCancelled
        default: .suppressed
        }
    }

    private func closeConfirmationTarget(_ target: String) -> some View {
        Text(verbatim: target)
            .awFont(AwFont.Mono.body)
            .foregroundStyle(Color.aw.text)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    @MainActor
    func confirmDestructivePaneActionIfNeeded(
        _ action: DestructivePaneActionConfirmationPolicy.Action,
        in session: TerminalSession,
        displayedTitle: String,
        risk: (reason: QuitRiskReason?, at: Date),
        targetPane: TerminalPane
    ) -> CloseConfirmDecision {
        let (riskReason, now) = risk
        guard !isCloseConfirmAlertPresented else { return .suppressed }
        isCloseConfirmAlertPresented = true
        defer { isCloseConfirmAlertPresented = false }

        if riskReason != nil {
            logCloseRiskConfirmation(
                trigger: action == .closePane ? "close-pane" : "restart-shell",
                session: session,
                at: now
            )
        }

        let displayTitle = Self.sanitizedAlertTitle(displayedTitle)

        switch action {
        case .closePane:
            // Match the path bar: an unreported remote directory is `~`, never
            // the local directory kept from before the connection.
            let path =
                if let host = targetPane.remotePresentationHost {
                    "\(host):\(targetPane.remoteWorkingDirectory ?? "~")"
                } else {
                    targetPane.workingDirectory
                }
            return confirmClose(
                .closePane, title: String(localized: "Close pane?", comment: "Title of the close-pane confirmation dialog."),
                body: DestructivePaneActionConfirmationPolicy.confirmationBody(
                    action: .closePane,
                    displayTitle: displayTitle,
                    agentKind: targetPane.agentKind,
                    sampledComm: targetPane.sampledComm,
                    riskReason: riskReason
                ),
                target: UnifiedPatch.displayText(path)
            )
        case .closeWorkspace:
            assertionFailure("workspace close uses confirmCloseIfNeeded")
            return .suppressed
        case .restartShell:
            break
        }

        return confirmRestart(in: session, displayTitle: displayTitle, targetPane: targetPane, riskReason: riskReason)
    }

    private func confirmRestart(
        in session: TerminalSession, displayTitle: String, targetPane: TerminalPane, riskReason: QuitRiskReason?
    ) -> CloseConfirmDecision {
        let action = DestructivePaneActionConfirmationPolicy.Action.restartShell
        let title = String(
            localized: "Restart shell in \(displayTitle)?",
            comment:
                "Title of the restart-shell confirmation dialog when the active pane has running activity. Argument is the bidi-isolated workspace title."
        )
        let body = DestructivePaneActionConfirmationPolicy.confirmationBody(
            action: .restartShell,
            displayTitle: displayTitle,
            agentKind: targetPane.agentKind,
            sampledComm: targetPane.sampledComm,
            riskReason: riskReason
        )

        if let owner = AppDialog.primary {
            guard owner.attachedSheet == nil else {
                signalPaletteTargetUnavailable()
                return .suppressed
            }
            let panel = AppDialog.confirmation(
                AwModalConfiguration(
                    title: title, body: body, confirmTitle: action.destructiveButtonTitle,
                    cancelTitle: String(localized: "Cancel"), keyboardHint: action.keyboardHint))
            guard panel.runAppModal() == .OK,
                owner.isVisible, sessionStore.selectedSessionID == session.id,
                let live = sessionStore.session(id: session.id), live.activePaneID == session.activePaneID,
                live.activePane?.terminalSessionID == session.activePane?.terminalSessionID
            else { return .userCancelled }
            return .proceed
        }

        return NSAlert.confirmDestructive(
            title: title,
            body: body,
            keyboardHint: action.keyboardHint,
            destructiveTitle: action.destructiveButtonTitle
        ) ? .proceed : .userCancelled
    }

    private struct WorkspaceCloseInputs {
        let singlePane: TerminalPane?
        let riskReason: QuitRiskReason?
        let riskyPaneCount: Int
    }

    private static func closeWorkspaceConfirmationInputs(
        session: TerminalSession,
        floatingAtRisk: Bool,
        at now: Date
    ) -> WorkspaceCloseInputs {
        let riskyPanes = session.panes.filter { $0.isCloseRisk(at: now) }
        let riskyPaneCount = riskyPanes.count + (floatingAtRisk ? 1 : 0)
        let singlePane = riskyPanes.count == 1 && !floatingAtRisk ? riskyPanes.first : nil
        let riskReason =
            singlePane?.closeRiskReason(at: now)
            ?? (riskyPanes.contains { $0.closeRiskReason(at: now) == .indeterminate }
                ? .indeterminate : (riskyPaneCount > 0 ? .liveForegroundProcess : nil))
        return WorkspaceCloseInputs(singlePane: singlePane, riskReason: riskReason, riskyPaneCount: riskyPaneCount)
    }

    /// Log each risky pane's reason and raw quit-risk inputs when a dialog fires,
    /// so an incorrect activity warning can be diagnosed in the field.
    private static let closeRiskLogger = Logger(
        subsystem: "com.interactivebuffoonery.awesomux",
        category: "CloseRiskConfirm"
    )

    /// `now` must be the SAME timestamp the caller's risk gate used — a fresh
    /// clock read here can disagree with the gate at the 60s agent-staleness
    /// seam and record "no risky pane" for a dialog that just fired.
    func logCloseRiskConfirmation(
        trigger: String,
        session: TerminalSession,
        at now: Date,
        floatingPanelAtRisk: Bool = false
    ) {
        for pane in session.panes {
            guard let reason = pane.closeRiskReason(at: now) else { continue }
            Self.closeRiskLogger.info(
                "close-risk confirm (\(trigger, privacy: .public)): pane \(pane.id.uuidString, privacy: .public) agent=\(pane.agentKind.rawValue, privacy: .public) reason=\(String(describing: reason), privacy: .public) liveness=\(String(describing: pane.foregroundProcessLiveness), privacy: .public) promptObserved=\(pane.terminalPromptObserved, privacy: .public) awayFromPrompt=\(pane.needsTerminalQuitConfirmation, privacy: .public) exec=\(String(describing: pane.agentExecutionState), privacy: .public)"
            )
        }
        if floatingPanelAtRisk {
            // The floating-slot store isn't enumerable here; record its risk separately
            // or a floating-panel-only dialog would log no cause.
            Self.closeRiskLogger.info(
                "close-risk confirm (\(trigger, privacy: .public)): session \(session.id.uuidString, privacy: .public) risky floating-panel session (panes not enumerated)"
            )
        }
    }

    /// A bridged pane closed without a dialog destroys its daemon session on a
    /// single probe sample. Log the decision so a misclassification leaves a
    /// forensic trail.
    func logSilentBridgedCloseIfNeeded(for pane: TerminalPane, at now: Date) {
        switch pane.foregroundProcessLiveness {
        case .bridged, .bridgedBusy, .bridgedIndeterminate: break
        default: return
        }
        let decision = pane.closeRiskDecision(at: now)
        Self.closeRiskLogger.debug(
            "close-pane without confirm: pane \(pane.id.uuidString, privacy: .public) agent=\(pane.agentKind.rawValue, privacy: .public) risk=\(decision.isRisk, privacy: .public) reason=\(String(describing: decision.reason), privacy: .public) liveness=\(String(describing: pane.foregroundProcessLiveness), privacy: .public) promptObserved=\(pane.terminalPromptObserved, privacy: .public) awayFromPrompt=\(pane.needsTerminalQuitConfirmation, privacy: .public)"
        )
    }

    /// Newline-strip + truncate to 60 characters with ellipsis. The
    /// non-bidi-isolated form used for VoiceOver announcements so
    /// `U+2068`/`U+2069` codepoints don't show up as spoken artifacts.
    static func compactTitle(_ raw: String) -> String {
        let oneLine =
            raw
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        return oneLine.count > 60
            ? String(oneLine.prefix(60)) + "…"
            : oneLine
    }

    /// Dialog-text variant of `compactTitle` — wraps the compacted title
    /// in `U+2068` … `U+2069` so an RTL or control-character title can't
    /// reorder the surrounding LTR template.
    static func sanitizedAlertTitle(_ raw: String) -> String {
        // U+2068 FIRST STRONG ISOLATE … U+2069 POP DIRECTIONAL ISOLATE.
        "\u{2068}\(compactTitle(raw))\u{2069}"
    }

    func announceClosed(title: String) {
        let announcement = String(
            localized: "Closed workspace \(title)",
            comment: "VoiceOver announcement after a workspace is closed; argument is the workspace title."
        )
        postAccessibilityAnnouncement(announcement)
    }

    func announceCleared(title: String) {
        let announcement = String(
            localized: "Cleared workspace \(title)",
            comment: "VoiceOver announcement after a workspace is permanently closed with no reopen path; argument is the workspace title."
        )
        postAccessibilityAnnouncement(announcement)
    }

    func announceClearCancelled(title: String) {
        let announcement = String(
            localized: "Clear cancelled for \(title)",
            comment:
                "VoiceOver announcement when the user cancels the clear-workspace confirmation dialog; argument is the workspace title."
        )
        postAccessibilityAnnouncement(announcement)
    }

    func announceGroupClosed(name: String) {
        let announcement = String(
            localized: "Closed workspace group \(name)",
            comment: "VoiceOver announcement after a workspace group is closed; argument is the group name."
        )
        postAccessibilityAnnouncement(announcement)
    }

    func announceCloseCancelled(title: String) {
        let announcement = String(
            localized: "Close cancelled for \(title)",
            comment:
                "VoiceOver announcement when the user cancels a close confirmation dialog; argument is the workspace title or workspace group name."
        )
        postAccessibilityAnnouncement(announcement)
    }

    func postAccessibilityAnnouncement(_ announcement: String) {
        TerminalAccessibilityAnnouncer.announce(announcement)
    }
}
