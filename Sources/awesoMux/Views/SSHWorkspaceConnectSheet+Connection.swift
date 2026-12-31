import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension SSHWorkspaceConnectSheet {

    func clearChosenSession() {
        guard chosenSession != nil else { return }
        chosenSession = nil
        sessionName = ""
    }

    /// Placeholder example, deliberately not localized: a session name is
    /// restricted to `[A-Za-z0-9._-]`, so it does not change by language.
    static let sessionNamePlaceholder = "my-session"

    var remoteSessionExplanation: String {
        guard let host = SSHWorkspaceDestinationValidation.target(from: destination)?.host else {
            return String(
                localized:
                    "Named, the remote host keeps this session running with its own amx or zmx, and awesoMux finds it there. Leave empty to keep the session on this Mac instead.",
                comment: "Caption explaining what naming a remote session does, before a destination has been entered"
            )
        }
        return String(
            localized:
                "\(host) keeps this session running with its own amx or zmx, and awesoMux finds it there. Leave empty to keep the session on this Mac instead.",
            comment: "Caption explaining what naming a remote session does. The argument is the destination host"
        )
    }

    @discardableResult
    func connect(_ execution: SSHExecution?) -> Bool {
        guard !isCheckingSession else { return false }
        preferenceErrorMessage = nil
        return submission.submit(
            execution: execution,
            isCommandBridgeEnabled: backgroundSessionsEnabled,
            enableCommandBridge: enableBackgroundSessions,
            connect: onConnect,
            announce: {
                TerminalAccessibilityAnnouncer.announce($0, priority: .high)
            }
        )
    }

    /// The destination these actions will actually record — the edited field,
    /// not the one that raised the prompt. Both are spelled into the menu
    /// titles because "This Destination" reads as the host in front of you,
    /// and a typo in the field otherwise enrols a different one silently.
    var rememberedDestination: String? {
        SSHWorkspaceDestinationValidation.target(from: destination)?.sshDestination
    }

    private var alwaysManageThisTitle: String {
        guard let rememberedDestination else {
            return String(
                localized: "Always Manage This Destination",
                comment: "Remember-menu item in the managed SSH sheet when no valid destination is entered"
            )
        }
        return String(
            localized: "Always Manage “\(rememberedDestination)”",
            comment: "Remember-menu item naming the SSH destination that will be managed without asking"
        )
    }

    private var neverAskThisTitle: String {
        guard let rememberedDestination else {
            return String(
                localized: "Never Ask for This Destination",
                comment: "Remember-menu item in the managed SSH sheet when no valid destination is entered"
            )
        }
        return String(
            localized: "Never Ask for “\(rememberedDestination)”",
            comment: "Remember-menu item naming the SSH destination that will stop prompting"
        )
    }

    func rememberMenu(execution: SSHExecution?) -> some View {
        AppDropdown(
            String(localized: "Remember…"),
            items: [
                AppDropdownItem(
                    title: alwaysManageThisTitle, isEnabled: execution != nil,
                    accessibilityHint: execution == nil
                        ? fieldValidationMessage
                            ?? String(
                                localized: "Enter a valid destination and session name to remember this destination",
                                comment: "Accessibility hint on the disabled always-manage-this-destination menu item")
                        : nil
                ) {
                    alwaysManageThisDestination(execution: execution)
                },
                AppDropdownItem(
                    title: String(localized: "Always Manage Any Destination"), isEnabled: execution != nil,
                    accessibilityHint: execution == nil
                        ? fieldValidationMessage
                            ?? String(
                                localized: "Enter a valid destination and session name to always manage SSH",
                                comment: "Accessibility hint on the disabled always-manage-any-destination menu item")
                        : nil
                ) {
                    alwaysManageAnyDestination(execution: execution)
                },
                .separator,
                AppDropdownItem(
                    title: neverAskThisTitle, isEnabled: rememberedDestination != nil,
                    accessibilityHint: rememberedDestination == nil
                        ? SSHWorkspaceDestinationValidation.message(for: destination)
                            ?? String(
                                localized: "Enter a valid destination to stop asking about it",
                                comment: "Accessibility hint on the disabled never-ask-for-this-destination menu item")
                        : nil
                ) {
                    neverAskForThisDestination()
                },
                AppDropdownItem(title: String(localized: "Never Ask for Any Destination"), action: neverAskForAnyDestination),
                .separator,
                AppDropdownItem(title: String(localized: "Keep Asking"), action: {}),
            ])
    }

    private func alwaysManageThisDestination(execution: SSHExecution?) {
        rememberAndConnect(execution: execution, preference: .destination)
    }

    private func alwaysManageAnyDestination(execution: SSHExecution?) {
        rememberAndConnect(execution: execution, preference: .allDestinations)
    }

    private func rememberAndConnect(execution: SSHExecution?, preference: ManagedSSHConnectionPreference) {
        guard !submission.isConnecting, let execution else { return }
        preferenceErrorMessage = nil
        guard !rememberIsBlockedByInvalidConfig() else { return }
        switch preference.submit(execution: execution, store: appSettingsStore, connect: { connect(execution) }) {
        case .finished:
            break
        case .saveFailed:
            showPreferenceSaveError()
        case .rollbackFailed:
            preferenceErrorMessage = String(
                localized: "Couldn’t connect or undo the saved managed SSH preference. Review it in Settings.",
                comment: "Error when a failed SSH submission cannot roll back its remembered preference"
            )
            TerminalAccessibilityAnnouncer.announceSettingsError(preferenceErrorMessage)
        }
    }

    private func neverAskForThisDestination() {
        preferenceErrorMessage = nil
        guard !rememberIsBlockedByInvalidConfig() else { return }
        appSettingsStore.workspaces.update {
            _ = ManagedSSHOfferPolicy.addIgnoredDestination(destination, to: &$0)
        }
        guard
            let target = SSHWorkspaceDestinationValidation.target(from: destination),
            ManagedSSHOfferPolicy.isIgnored(
                target: target,
                config: appSettingsStore.workspaces.value
            )
        else {
            showPreferenceSaveError()
            return
        }
        onCancel()
    }

    private func neverAskForAnyDestination() {
        preferenceErrorMessage = nil
        guard !rememberIsBlockedByInvalidConfig() else { return }
        // Clear the blanket grant too. Without this the decline is outranked
        // by nothing, but the setting it contradicts stays on and shows in
        // Settings as if both were in force.
        appSettingsStore.workspaces.update {
            $0.managedSSHOffersEnabled = false
            $0.managedSSHAlwaysManageAllDestinations = false
        }
        guard !appSettingsStore.workspaces.value.managedSSHOffersEnabled else {
            showPreferenceSaveError()
            return
        }
        onCancel()
    }

    private func rememberIsBlockedByInvalidConfig() -> Bool {
        guard let reason = ManagedSSHPreferenceWriteGuard.blockedReason(store: appSettingsStore)
        else { return false }
        preferenceErrorMessage = reason
        TerminalAccessibilityAnnouncer.announceSettingsError(preferenceErrorMessage)
        return true
    }

    private func showPreferenceSaveError() {
        preferenceErrorMessage =
            appSettingsStore.latestError?.displayText
            ?? String(
                localized: "Couldn’t save the managed SSH setting.",
                comment: "Error shown when awesoMux cannot save a managed SSH offer preference"
            )
        TerminalAccessibilityAnnouncer.announceSettingsError(preferenceErrorMessage)
    }

    var declaresRemoteSession: Bool {
        SSHWorkspaceConnectFields.declaresRemoteSession(sessionName: sessionName)
    }

    var fieldValidationMessage: String? {
        SSHWorkspaceDestinationValidation.message(for: destination)
            ?? SSHWorkspaceConnectFields.sessionNameMessage(for: sessionName)
    }

    var backgroundSessionsEnabled: Bool {
        appSettingsStore.terminal.value.commandBridgeEnabled
    }

    /// A remote-owned session never turns background sessions on, so its button
    /// must not promise to.
    var primaryButtonLabel: String {
        if initialDestination != nil {
            if backgroundSessionsEnabled || declaresRemoteSession {
                return String(
                    localized: "Reconnect as Managed",
                    comment: "Button that reconnects an ordinary SSH pane as managed"
                )
            }
            return String(
                localized: "Enable and Reconnect",
                comment: "Button that enables background sessions and reconnects an SSH pane as managed"
            )
        }
        if backgroundSessionsEnabled || declaresRemoteSession {
            return String(localized: "Connect", comment: "Button that creates a managed SSH workspace")
        }
        return String(
            localized: "Enable and Connect",
            comment: "Button that enables background sessions and creates a managed SSH workspace"
        )
    }

    var sheetTitle: String {
        if initialDestination == nil {
            return String(localized: "Connect via SSH", comment: "Title of the Connect via SSH sheet")
        }
        return String(
            localized: "Make This Workspace Managed?",
            comment: "Title of the prompt to reconnect an ordinary SSH pane as managed"
        )
    }

    var explanation: String {
        if initialDestination != nil {
            return String(
                localized:
                    "Reconnects using the captured SSH destination through awesoMux. This workspace and its other panes stay open.",
                comment: "Explanation when offering to reconnect an ordinary SSH pane as managed"
            )
        }
        guard let groupName else { return "" }
        return String(
            localized: "Creates a managed SSH workspace in “\(groupName).”\nOpenSSH will use your existing config and credentials.",
            comment: "Explanation in the Connect via SSH sheet"
        )
    }

    var settingsErrorMessage: String? {
        backgroundSessionsEnabled || declaresRemoteSession ? nil : appSettingsStore.latestError?.displayText
    }

    private func enableBackgroundSessions() -> Bool {
        appSettingsStore.terminal.update { $0.commandBridgeEnabled = true }
        guard backgroundSessionsEnabled else {
            preferenceErrorMessage = settingsErrorMessage
            TerminalAccessibilityAnnouncer.announceSettingsError(preferenceErrorMessage)
            return false
        }
        return true
    }
}
