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

    @Environment(AppSettingsStore.self) var appSettingsStore
    @State var destination: String
    @State var sessionName = ""
    @State var chosenSession: SSHSessionInventory.Session?
    @State private var finder = SSHSessionFinderState()
    @State var submission = SSHWorkspaceConnectionSubmission()
    @State var preferenceErrorMessage: String?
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
                .awFont(AwFont.Interface.label)
                .foregroundStyle(Color.awesoMux.text2)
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
                .awFont(AwFont.Interface.label)
                .foregroundStyle(Color.awesoMux.text2)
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
                    .awFont(AwFont.Interface.label)
                    .foregroundStyle(Color.awesoMux.text2)
                    .fixedSize(horizontal: false, vertical: true)
                Label(
                    String(
                        localized:
                            "With a remote session name, awesoMux won’t show agent activity in the sidebar, update the Path Bar’s working folder, or warn before closing a pane with a command still running.",
                        comment: "Disclosure listing features unavailable when the remote host owns the named session"
                    ),
                    systemImage: "info.circle"
                )
                .awFont(AwFont.Interface.label)
                .foregroundStyle(Color.awesoMux.text2)
                .fixedSize(horizontal: false, vertical: true)
            }
            // `preferenceErrorMessage` first: it reports the outcome of an
            // action the user just took, while `validationMessage` is ambient
            // state. Behind validation it could be announced to VoiceOver and
            // never rendered — a refusal that was mute for everyone else.
            if let message = preferenceErrorMessage ?? validationMessage ?? settingsErrorMessage ?? submission.errorMessage {
                Text(message)
                    .awFont(AwFont.Interface.label)
                    .foregroundStyle(Color.awesoMux.text2)
            }
            Text(explanation)
                .awFont(AwFont.Interface.label)
                .foregroundStyle(Color.awesoMux.text2)
                .fixedSize(horizontal: false, vertical: true)
            if !backgroundSessionsEnabled, !declaresRemoteSession {
                Label(
                    "Managed SSH requires background terminal sessions. awesoMux will turn them on when you connect.",
                    systemImage: "info.circle"
                )
                .awFont(AwFont.Interface.label)
                .foregroundStyle(Color.awesoMux.text2)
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

    var isCheckingSession: Bool {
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
