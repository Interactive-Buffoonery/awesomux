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
    func runQuickRun(
        _ invocation: PaletteQuickRunInvocation,
        surface: PaletteQuickRunCommitSurface
    ) -> Bool {
        guard
            invocation.canResolveAgainstCurrentSelection(
                sessionID: sessionStore.selectedSessionID,
                paneID: sessionStore.selectedSession?.activePaneID
            )
        else {
            signalPaletteTargetUnavailable()
            return false
        }
        let quickRun = invocation.result
        switch surface {
        case .toast:
            runQuickRunToast(
                quickRun,
                workingDirectoryURL: selectedWorkingDirectoryURL()
            )
        case .floatingPanel:
            runQuickRunInFloatingPanel(quickRun)
        case .newTab:
            runQuickRunInNewTab(quickRun)
        }
        return true
    }

    private func runQuickRunToast(
        _ quickRun: PaletteQuickRunResult,
        workingDirectoryURL: URL?
    ) {
        let toastID = UUID()
        quickRunToast = QuickRunToast(
            id: toastID,
            command: quickRun.command,
            output: "",
            state: .running
        )
        announceQuickRun("Running \(quickRun.command).")

        Task {
            let runner = ProcessCommandRunner(timeout: .seconds(15))
            do {
                let result = try await runner.run(
                    executable: "/bin/zsh",
                    args: ["-fc", quickRun.command],
                    env: ["PATH": ProcessCommandRunner.defaultToolPath],
                    cwd: workingDirectoryURL
                )
                await MainActor.run {
                    let output = Self.quickRunToastOutput(stdout: result.stdout, stderr: result.stderr)
                    quickRunToast = QuickRunToast(
                        id: toastID,
                        command: quickRun.command,
                        output: output,
                        state: .finished(exitCode: result.exitCode)
                    )
                    announceQuickRun("Quick run finished with exit code \(result.exitCode). \(output)")
                    scheduleQuickRunToastDismissal(id: toastID)
                }
            } catch {
                await MainActor.run {
                    let message = error.localizedDescription
                    quickRunToast = QuickRunToast(
                        id: toastID,
                        command: quickRun.command,
                        output: message,
                        state: .failed(message)
                    )
                    announceQuickRun("Quick run failed. \(message)")
                    scheduleQuickRunToastDismissal(id: toastID)
                }
            }
        }
    }

    private func runQuickRunInFloatingPanel(_ quickRun: PaletteQuickRunResult) {
        let workspaceID = sessionStore.selectedSession?.id
        floatingPanelController.show(
            relativeTo: NSApp.mainWindow ?? NSApp.keyWindow,
            sessionStore: sessionStore,
            ghosttyRuntime: ghosttyRuntime,
            appSettingsStore: appSettingsStore,
            announcement: .concise
        )
        guard let paneID = floatingPanelController.activeFloatingPaneID(for: workspaceID) else {
            announceQuickRun("Could not run \(quickRun.command) in the floating panel.")
            return
        }
        sendQuickRunCommand(quickRun.command, toPane: paneID)
    }

    private func runQuickRunInNewTab(_ quickRun: PaletteQuickRunResult) {
        // Leave QuickRun's command-text title unpinned so Ghostty's live title
        // sync can take over.
        runCommandInNewTab(
            command: quickRun.command,
            tabTitle: quickRun.command,
            pinsTitle: false
        )
    }

    /// Opens a new tab titled `tabTitle` and sends `command` through the
    /// QuickRun retry path. `pinsTitle` marks the title user-edited (the
    /// `renameSession` pin) so Ghostty's live title sync can't overwrite a
    /// custom command's name; `addSession(title:)` alone leaves it unpinned.
    func runCommandInNewTab(
        command: String,
        tabTitle: String,
        pinsTitle: Bool,
        agentSetup: AgentSetup? = nil,
        workingDirectory: String? = nil
    ) {
        let sessionID = sessionStore.addSession(
            title: tabTitle,
            workingDirectory: workingDirectory ?? sessionStore.selectedSession?.workingDirectory,
            groupName: appSettingsStore.workspaces.value.defaultGroup
        )
        guard let session = sessionStore.session(id: sessionID) else {
            announceQuickRun(
                String(
                    localized: "Could not create a new tab for \(command).",
                    comment: "Accessibility announcement when opening a new tab for a palette command fails"
                ))
            return
        }
        if pinsTitle {
            sessionStore.renameSession(id: sessionID, title: tabTitle)
        }
        appDelegate.surfacePrimaryWindow()
        PrimaryContentFocusRouter.requestTerminalFocus(
            sessionID: sessionID, paneID: session.activePaneID, sessionStore: sessionStore
        )
        sendQuickRunCommand(command, toPane: session.activePaneID, agentSetup: agentSetup)
    }

    private func agentSetupError(_ message: String) {
        AppDialog.notice(String(localized: "Could not launch agent setup"), message)
    }

    func runAgentSetup(id: UUID) {
        guard ghosttyRuntime.supportsPromptReadiness else {
            agentSetupError(
                String(
                    localized:
                        "Agent setups require confirm-close-surface = true in Ghostty settings so awesoMux can wait for the shell prompt.",
                    comment: "Unsupported Ghostty setting prevents reliable agent setup launch"))
            return
        }
        guard let setup = agentSetupStore.setup(id: id), setup.enabled else {
            agentSetupError(String(localized: "That agent setup was removed or disabled."))
            return
        }
        do {
            let directory = try AgentSetup.launchDirectory(
                session: sessionStore.selectedSession, groups: sessionStore.groups,
                defaultGroup: appSettingsStore.workspaces.value.defaultGroup
            )
            runCommandInNewTab(
                command: try setup.launchCommand(), tabTitle: setup.name, pinsTitle: false,
                agentSetup: setup,
                workingDirectory: directory
            )
        } catch {
            agentSetupError(error.localizedDescription)
        }
    }

    /// Run closure target for custom-command palette entries. Re-resolves by
    /// id at run time so an edit or delete between palette-open and Enter is
    /// self-healing instead of running stale captured text.
    func runCustomCommand(id: UUID) {
        guard let customCommand = customCommandStore.command(id: id) else {
            let message = String(
                localized: "That custom command no longer exists.",
                comment: "Feedback when a palette custom command was deleted before it ran"
            )
            // Toast so sighted users get the same feedback as the VO
            // announcement — nothing else visible happens on this path.
            let toastID = UUID()
            quickRunToast = QuickRunToast(
                id: toastID,
                command: String(
                    localized: "Custom command",
                    comment: "Toast headline placeholder when the deleted custom command's text is unknown"
                ),
                output: message,
                state: .failed(message)
            )
            scheduleQuickRunToastDismissal(id: toastID)
            announceQuickRun(message)
            return
        }
        runCommandInNewTab(
            command: customCommand.command,
            tabTitle: customCommand.name,
            pinsTitle: true
        )
    }

    func runTerminalFile(_ request: TerminalFileOpenRequest) {
        guard ghosttyRuntime.supportsPromptReadiness else {
            AppDialog.notice(
                String(localized: "Could not run terminal file"),
                String(
                    localized:
                        "Opening executable files requires confirm-close-surface = true in Ghostty settings so awesoMux can wait for the shell prompt."
                ))
            return
        }
        // Explicitly local even when the selected workspace or default group uses SSH.
        let session = TerminalSession(title: request.fileURL.lastPathComponent, workingDirectory: request.workingDirectory)
        sessionStore.insertSession(session, groupName: appSettingsStore.workspaces.value.defaultGroup)
        appDelegate.surfacePrimaryWindow()
        PrimaryContentFocusRouter.requestTerminalFocus(
            sessionID: session.id, paneID: session.activePaneID, sessionStore: sessionStore
        )
        sendQuickRunCommand(request.command, toPane: session.activePaneID, requiresPromptReadiness: true)
    }

    private func sendQuickRunCommand(
        _ command: String,
        toPane paneID: TerminalPane.ID,
        deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(10)),
        agentSetup: AgentSetup? = nil,
        requiresPromptReadiness: Bool = false
    ) {
        let waitsForPrompt = agentSetup != nil || requiresPromptReadiness
        let foreground = waitsForPrompt ? ghosttyRuntime.foregroundComm(in: paneID) : nil
        // Startup commands may briefly own the foreground before the shell
        // reaches its prompt. Retry them without sending any command text.
        let setupShellIsReady =
            ghosttyRuntime.supportsPromptReadiness
            && AgentSetup.canSubmit(
                foreground: foreground,
                promptIsAway: ghosttyRuntime.cachedSurfaceView(for: paneID)?.promptMarkerIsAwayFromPrompt()
            )
        if .now < deadline, !waitsForPrompt || setupShellIsReady, ghosttyRuntime.submitCommand(command, toPane: paneID) {
            announceQuickRun("Running \(command).")
            return
        }

        guard .now < deadline else {
            if requiresPromptReadiness {
                AppDialog.notice(
                    String(localized: "Could not run terminal file"),
                    String(
                        localized:
                            "The shell was not ready. Use sh, bash, zsh, dash, ksh, or fish with shell integration enabled, then open the file again."
                    ))
                return
            }
            if let agentSetup {
                agentSetupError(
                    String(
                        format: String(
                            localized: "The shell was not ready to launch %@. Try again.", comment: "Shell startup timeout for named setup"),
                        agentSetup.name))
                return
            }
            announceQuickRun("Could not send \(command). The terminal surface was not ready.")
            return
        }

        ghosttyRuntime.scheduleCommandRetry(toPane: paneID) {
            sendQuickRunCommand(
                command, toPane: paneID, deadline: deadline, agentSetup: agentSetup, requiresPromptReadiness: requiresPromptReadiness)
        }
    }

    func scheduleQuickRunToastDismissal(id: UUID) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            if quickRunToast?.id == id {
                quickRunToast = nil
            }
        }
    }

    private func selectedWorkingDirectoryURL() -> URL? {
        guard let workingDirectory = sessionStore.selectedSession?.workingDirectory,
            !workingDirectory.isEmpty,
            let validated = WorkingDirectoryValidator.validatedStartupDirectory(workingDirectory)
        else {
            return nil
        }
        return URL(fileURLWithPath: validated, isDirectory: true)
    }

    private func announceQuickRun(_ message: String) {
        guard let window = NSApp.mainWindow ?? NSApp.keyWindow else { return }
        NSAccessibility.post(
            element: window,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ]
        )
    }

    private static func quickRunToastOutput(stdout: String, stderr: String) -> String {
        let combined = [stdout, stderr]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        guard combined.count > 280 else { return combined }
        let prefix = combined.prefix(280)
        return String(prefix) + "..."
    }
}
