import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

struct SSHWorkspaceConnectionSubmission {
    private(set) var isConnecting = false
    private(set) var errorMessage: String?

    /// `isCommandBridgeEnabled` / `enableCommandBridge` gate local-amx
    /// submissions only. A remote-owned session runs with no local `amx` daemon
    /// in front of it, so it must neither require the global command-bridge
    /// setting nor turn it on behind the user's back.
    @discardableResult
    mutating func submit(
        execution: SSHExecution?,
        isCommandBridgeEnabled: Bool,
        enableCommandBridge: () -> Bool,
        connect: (SSHExecution) -> Bool,
        announce: (String) -> Void
    ) -> Bool {
        guard !isConnecting, let execution else { return false }
        if execution.persistenceOwner == .localAmx, !isCommandBridgeEnabled, !enableCommandBridge() {
            return false
        }
        isConnecting = true
        errorMessage = nil
        guard connect(execution) else {
            isConnecting = false
            let message = String(
                localized: "Couldn’t connect. The workspace is no longer available.",
                comment: "Error shown when a managed SSH connection request targets a workspace that no longer exists"
            )
            errorMessage = message
            announce(message)
            return false
        }
        return true
    }
}

struct SSHWorkspaceConnectSheet: View {
    let groupName: String?
    let initialDestination: String?
    let origin: SSHWorkspaceConnectOrigin
    let openSessions: [SSHExecution]
    let onCancel: () -> Void
    let onConnect: (SSHExecution) -> Bool

    @Environment(AppSettingsStore.self) private var appSettingsStore
    @State private var destination: String
    @State private var sessionName = ""
    @State private var chosenSession: SSHSessionInventory.Session?
    @State private var finder = SSHSessionFinderState()
    @State private var submission = SSHWorkspaceConnectionSubmission()
    @State private var preferenceErrorMessage: String?
    @FocusState private var isFocused: Bool
    @FocusState private var isNameFocused: Bool

    init(
        groupName: String?,
        initialDestination: String? = nil,
        origin: SSHWorkspaceConnectOrigin,
        openSessions: [SSHExecution],
        onCancel: @escaping () -> Void,
        onConnect: @escaping (SSHExecution) -> Bool
    ) {
        self.groupName = groupName
        self.initialDestination = initialDestination
        self.origin = origin
        self.openSessions = openSessions
        self.onCancel = onCancel
        self.onConnect = onConnect
        _destination = State(initialValue: initialDestination ?? "")
    }

    var body: some View {
        let execution = SSHWorkspaceConnectFields.execution(
            destination: destination,
            sessionName: sessionName
        )
        let validationMessage = fieldValidationMessage
        VStack(alignment: .leading, spacing: 16) {
            Text(sheetTitle)
                .dialogTitle()
            Text("Destination")
                .awFont(AwFont.UI.label)
                .foregroundStyle(Color.aw.text2)
            TextField("my-server", text: destinationField)
                .dialogField()
                .autocorrectionDisabled(true)
                .focused($isFocused)
                .disabled(finder.isEnding)
                .accessibilityLabel("SSH destination")
                .onSubmit { connect(execution) }
            if initialDestination == nil {
                SSHSessionFinderSection(
                    finder: finder,
                    destination: rememberedDestination,
                    openSessions: openSessions,
                    selectedName: execution?.sessionName,
                    choose: { session in
                        chosenSession = session
                        sessionName = session?.name.rawValue ?? ""
                    }
                )
            }
            Text("Remote session name (optional)")
                .awFont(AwFont.UI.label)
                .foregroundStyle(Color.aw.text2)
            TextField(Self.sessionNamePlaceholder, text: sessionNameField)
                .dialogField()
                .autocorrectionDisabled(true)
                .focused($isNameFocused)
                .accessibilityLabel("Remote session name")
                .accessibilityHint(
                    String(
                        localized: "Optional. Names a session the remote host keeps running with its own amx or zmx",
                        comment: "Accessibility hint for the remote session name field in the Connect via SSH sheet"
                    )
                )
                .onSubmit { connect(execution) }
            // A name is a persistence-owner switch, not a label, and the sheet
            // used to say so only by revealing a path field. Now that the
            // backend resolves itself, this caption is the only disclosure —
            // and it has to arrive before Connect, not after a failed attach.
            if declaresRemoteSession {
                Text(remoteSessionExplanation)
                    .awFont(AwFont.UI.label)
                    .foregroundStyle(Color.aw.text2)
                    .fixedSize(horizontal: false, vertical: true)
                Label(
                    String(
                        localized:
                            "With a remote session name, awesoMux won’t show agent activity in the sidebar, update the Path Bar’s working folder, or warn before closing a pane with a command still running.",
                        comment: "Disclosure listing features unavailable when the remote host owns the named session"
                    ),
                    systemImage: "info.circle"
                )
                .awFont(AwFont.UI.label)
                .foregroundStyle(Color.aw.text2)
                .fixedSize(horizontal: false, vertical: true)
            }
            // `preferenceErrorMessage` first: it reports the outcome of an
            // action the user just took, while `validationMessage` is ambient
            // state. Behind validation it could be announced to VoiceOver and
            // never rendered — a refusal that was mute for everyone else.
            if let message = preferenceErrorMessage ?? validationMessage ?? settingsErrorMessage ?? submission.errorMessage {
                Text(message)
                    .awFont(AwFont.UI.label)
                    .foregroundStyle(Color.aw.text2)
            }
            Text(explanation)
                .awFont(AwFont.UI.label)
                .foregroundStyle(Color.aw.text2)
                .fixedSize(horizontal: false, vertical: true)
            if !backgroundSessionsEnabled, !declaresRemoteSession {
                Label(
                    "Managed SSH requires background terminal sessions. awesoMux will turn them on when you connect.",
                    systemImage: "info.circle"
                )
                .awFont(AwFont.UI.label)
                .foregroundStyle(Color.aw.text2)
                .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if origin.showsRememberActions {
                    rememberMenu(execution: execution)
                }
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .awButtonStyle(.ghost)
                Button(primaryButtonLabel) {
                    connect(execution)
                }
                .keyboardShortcut(.defaultAction)
                .awButtonStyle(.primary)
                .disabled(execution == nil || submission.isConnecting || isCheckingSession)
                .accessibilityHint(
                    validationMessage
                        ?? String(
                            localized: "Enter a destination to enable Connect",
                            comment: "Accessibility hint for the disabled Connect button in the Connect via SSH sheet"
                        ),
                    isEnabled: execution == nil
                )
            }
        }
        .dialogSurface(width: 460)
        .accessibilityLabel(sheetTitle)
        .onAppear { isFocused = true }
        .onDisappear { finder.reset() }
        .onChange(of: finder.isEnding) { _, isEnding in
            // Disabling the field and removing the row both drop keyboard focus.
            if !isEnding, !isNameFocused { isFocused = true }
        }
        .onChange(of: finder.inventory?.sessions) { _, sessions in
            // Connecting with an ended session's name would create a new one.
            if let sessions, let chosenSession, !sessions.contains(where: chosenSession.matches) { clearChosenSession() }
        }
    }

    private var isCheckingSession: Bool {
        finder.isEnding || (finder.isBusy && chosenSession != nil)
    }

    private var destinationField: Binding<String> {
        Binding(
            get: { destination },
            set: { value in
                guard value != destination else { return }
                finder.reset()
                clearChosenSession()
                destination = value
            })
    }

    private var sessionNameField: Binding<String> {
        Binding(
            get: { sessionName },
            set: { value in
                if value != sessionName { chosenSession = nil }
                sessionName = value
            })
    }
}

extension SSHWorkspaceConnectSheet {

    private func clearChosenSession() {
        guard chosenSession != nil else { return }
        chosenSession = nil
        sessionName = ""
    }

    /// Placeholder example, deliberately not localized: a session name is
    /// restricted to `[A-Za-z0-9._-]`, so it does not change by language.
    private static let sessionNamePlaceholder = "my-session"

    private var remoteSessionExplanation: String {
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
    private func connect(_ execution: SSHExecution?) -> Bool {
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
    private var rememberedDestination: String? {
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

    private func rememberMenu(execution: SSHExecution?) -> some View {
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

    private var declaresRemoteSession: Bool {
        SSHWorkspaceConnectFields.declaresRemoteSession(sessionName: sessionName)
    }

    private var fieldValidationMessage: String? {
        SSHWorkspaceDestinationValidation.message(for: destination)
            ?? SSHWorkspaceConnectFields.sessionNameMessage(for: sessionName)
    }

    private var backgroundSessionsEnabled: Bool {
        appSettingsStore.terminal.value.commandBridgeEnabled
    }

    /// A remote-owned session never turns background sessions on, so its button
    /// must not promise to.
    private var primaryButtonLabel: String {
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

    private var sheetTitle: String {
        if initialDestination == nil {
            return String(localized: "Connect via SSH", comment: "Title of the Connect via SSH sheet")
        }
        return String(
            localized: "Make This Workspace Managed?",
            comment: "Title of the prompt to reconnect an ordinary SSH pane as managed"
        )
    }

    private var explanation: String {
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

    private var settingsErrorMessage: String? {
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
