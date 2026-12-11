import AppKit
import AwesoMuxCore
import AwesoMuxLocalAPI
import AwesoMuxLocalAPIAccess
import DesignSystem
import SwiftUI

struct AssistantAccessSettingsSection: View {
    @Environment(LocalAPIAccessStore.self) private var accessStore
    @Environment(SessionStore.self) private var sessionStore
    @State private var editor: ConnectionEditorRequest?
    @State private var editorErrorMessage: String?
    @State private var revoking: LocalAPIConnectionGrant?
    @State private var errorMessage: String?
    @State private var copyErrorMessage: String?

    var body: some View {
        SettingsSection(
            index: 3,
            title: String(localized: "Outside app access", comment: "Agents settings title."),
            subtitle: String(
                localized:
                    "Choose what an outside app can do and which workspaces it can access.",
                comment: "Outside app access settings subtitle."
            )
        ) {
            SettingsField(
                label: String(localized: "Allow outside apps", comment: "Outside app access toggle label."),
                hint: String(
                    localized:
                        "Only add apps you trust. Anything running under your Mac account can use an app's key once it knows it. Remove apps you stop using.",
                    comment: "Outside app access same-user boundary disclosure."),
                isFirst: true,
                forwardsAccessibilityToControl: true
            ) {
                Toggle(
                    String(localized: "Allow outside apps", comment: "Outside app access toggle accessibility label."),
                    isOn: Binding(
                        get: { accessStore.state.globallyEnabled },
                        set: setGloballyEnabled
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(!accessStore.ownsAuthority || accessStore.loadFailure != nil)
            }

            SettingsField(
                label: String(localized: "Apps", comment: "Outside app access app list label."),
                hint: String(
                    localized: "Each app gets its own key. Removing one doesn't affect the others.",
                    comment: "Outside app access app list hint."
                ),
                isFirst: false
            ) {
                VStack(alignment: .leading, spacing: 12) {
                    if outsideAppConnections.isEmpty {
                        Text(String(localized: "No apps added yet.", comment: "Empty outside app list."))
                            .foregroundStyle(Color.aw.text2)
                    } else {
                        ForEach(outsideAppConnections) { connection in
                            connectionCard(connection)
                        }
                    }

                    Button(String(localized: "Add App…", comment: "Add outside app button.")) {
                        presentEditor()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canMutate)
                }
            }

            if let visibleErrorMessage {
                SettingsField(
                    label: visibleErrorLabel,
                    hint: visibleErrorMessage,
                    hintColor: Color.aw.peach
                ) {
                    HStack(spacing: 8) {
                        if accessStore.persistenceFailureMessage != nil {
                            Button(String(localized: "Retry Save", comment: "Retry assistant access metadata save.")) {
                                retryPersistence()
                            }
                        } else {
                            Button(String(localized: "Dismiss", comment: "Dismiss assistant access error.")) {
                                errorMessage = nil
                                copyErrorMessage = nil
                            }
                        }
                    }
                }
            }
        }
        .sheet(item: $editor) { request in
            AssistantConnectionEditor(
                request: request, workspaces: workspaces, errorMessage: editorErrorMessage, save: save
            )
        }
        .confirmationDialog(
            String(localized: "Remove app?", comment: "Remove outside app confirmation title."),
            isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }),
            titleVisibility: .visible,
            presenting: revoking
        ) { connection in
            Button(
                String(format: String(localized: "Remove %@", comment: "Remove named outside app."), connection.label),
                role: .destructive
            ) {
                revoke(connection)
            }
        } message: { connection in
            Text(
                String(
                    format: String(
                        localized: "%@ will lose access right away. Other apps keep their access.",
                        comment: "Remove outside app confirmation message."
                    ), connection.label
                )
            )
        }
    }

    private var canMutate: Bool {
        accessStore.ownsAuthority && accessStore.loadFailure == nil
    }

    private var outsideAppConnections: [LocalAPIConnectionGrant] {
        accessStore.state.connections
    }

    private var visibleErrorMessage: String? {
        accessStore.persistenceFailureMessage ?? errorMessage ?? copyErrorMessage
    }

    private var visibleErrorLabel: String {
        if accessStore.persistenceFailureMessage == nil, errorMessage == nil, copyErrorMessage != nil {
            return String(localized: "Copy failed", comment: "Outside app setup-command copy error label.")
        }
        return String(localized: "Access change failed", comment: "Assistant access error label.")
    }

    private var workspaces: [AssistantAccessWorkspace] {
        sessionStore.groups.flatMap(\.sessions).map {
            AssistantAccessWorkspace(id: $0.id, title: $0.title)
        }
    }

    private func presentEditor(_ connection: LocalAPIConnectionGrant? = nil) {
        editorErrorMessage = nil
        editor = ConnectionEditorRequest(
            connectionID: connection?.id,
            label: connection?.label ?? "",
            level: connection?.level ?? .observe,
            scope: connection?.statusScope ?? (sessionStore.selectedSessionID ?? workspaces.first?.id).map(LocalAPITargetScope.workspace)
        )
    }

    private func connectionCard(_ connection: LocalAPIConnectionGrant) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(connection.label)
                .awFont(AwFont.UI.label)
                .foregroundStyle(Color.aw.text)

            Text("\(connection.level.title) · \(scopeSummary(connection.statusScope))")
                .awFont(AwFont.UI.meta)
                .foregroundStyle(Color.aw.text2)

            Text(helperCommand(connection))
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { connectionActions(connection) }
                VStack(alignment: .leading, spacing: 8) { connectionActions(connection) }
            }
            .buttonStyle(.bordered)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: AwRadius.button).fill(Color.aw.surface.elevated))
        .overlay(RoundedRectangle(cornerRadius: AwRadius.button).stroke(Color.aw.border, lineWidth: 0.5))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func connectionActions(_ connection: LocalAPIConnectionGrant) -> some View {
        Button(String(localized: "Copy Setup Command")) { copyHelperCommand(connection) }
        Button(String(localized: "Change Access…")) { presentEditor(connection) }
            .disabled(!canMutate)
        Button(String(localized: "Remove"), role: .destructive) { revoking = connection }
            .disabled(!canMutate)
    }

    private func scopeSummary(_ scope: LocalAPITargetScope) -> String {
        switch scope {
        case .allWorkspaces: String(localized: "All workspaces")
        case .workspace(let id): workspaces.first { $0.id == id }?.title ?? String(localized: "Closed workspace")
        }
    }

    private func helperCommand(_ connection: LocalAPIConnectionGrant) -> String {
        let helper = Bundle.main.bundleURL.appending(path: "Contents/MacOS/awesomux-agent").path
        return
            "\(helper.shellQuoted) --profile \(accessStore.state.profile.shellQuoted) --agent \(connection.label.shellQuoted) list"
    }

    private func copyHelperCommand(_ connection: LocalAPIConnectionGrant) {
        copyErrorMessage = nil
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(helperCommand(connection), forType: .string) else {
            let message = String(localized: "awesoMux couldn't copy the setup command.")
            copyErrorMessage = message
            TerminalAccessibilityAnnouncer.announce(message)
            return
        }
    }

    private func setGloballyEnabled(_ enabled: Bool) {
        do {
            try accessStore.setGloballyEnabled(enabled)
            errorMessage = nil
        } catch {
            errorMessage =
                accessStore.persistenceFailureMessage
                ?? String(localized: "awesoMux couldn't save the access setting.")
        }
    }

    private func save(_ request: ConnectionEditorRequest) {
        guard let scope = request.scope else { return }
        do {
            if let connectionID = request.connectionID {
                try accessStore.updateAgentGrant(connectionID: connectionID, level: request.level, scope: scope)
            } else {
                try accessStore.registerAgent(name: request.label, level: request.level, scope: scope)
            }
            editor = nil
            errorMessage = nil
        } catch LocalAPIAccessFailure.invalidLabel {
            editorErrorMessage = String(
                localized:
                    "Use up to 80 letters A–Z, numbers, spaces, periods, hyphens, or underscores. Start with a character other than a period."
            )
        } catch LocalAPIAccessFailure.duplicateName {
            editorErrorMessage = String(localized: "An app with this name already has access.")
        } catch {
            editorErrorMessage = accessStore.persistenceFailureMessage ?? String(localized: "awesoMux couldn't save this app's access.")
        }
    }

    private func retryPersistence() {
        do {
            try accessStore.retryPersistence()
            errorMessage = nil
        } catch {
            errorMessage =
                accessStore.persistenceFailureMessage
                ?? String(localized: "awesoMux couldn't save the access setting.")
        }
    }

    private func revoke(_ connection: LocalAPIConnectionGrant) {
        revoking = nil
        errorMessage = nil
        do {
            try accessStore.revoke(connectionID: connection.id)
        } catch {
            errorMessage =
                accessStore.persistenceFailureMessage
                ?? String(localized: "awesoMux couldn't finish removing this app.")
        }
    }
}

private struct AssistantAccessWorkspace: Identifiable {
    let id: UUID
    let title: String
}

private extension LocalAPIAccessLevel {
    var title: String {
        switch self {
        case .observe: String(localized: "Observe")
        case .control: String(localized: "Control")
        }
    }
}

private struct ConnectionEditorRequest: Identifiable {
    let id = UUID()
    let connectionID: UUID?
    var label: String
    var level: LocalAPIAccessLevel
    var scope: LocalAPITargetScope?
}

private struct AssistantConnectionEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ConnectionEditorRequest
    let workspaces: [AssistantAccessWorkspace]
    let errorMessage: String?
    let save: (ConnectionEditorRequest) -> Void

    init(
        request: ConnectionEditorRequest,
        workspaces: [AssistantAccessWorkspace],
        errorMessage: String?,
        save: @escaping (ConnectionEditorRequest) -> Void
    ) {
        _draft = State(initialValue: request)
        self.workspaces = workspaces
        self.errorMessage = errorMessage
        self.save = save
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(draft.connectionID == nil ? String(localized: "Add App") : String(localized: "Change Access"))
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)

            if draft.connectionID == nil {
                TextField(String(localized: "App name"), text: $draft.label)
            } else {
                Text(draft.label).font(.headline)
            }

            Picker(String(localized: "Level"), selection: $draft.level) {
                ForEach(LocalAPIAccessLevel.allCases, id: \.self) { level in
                    Text(level.title).tag(level)
                }
            }
            .pickerStyle(.segmented)

            Text(
                String(
                    localized:
                        "Both levels allow reading transcripts and terminal history in scope. Control also allows changes to panes and workspaces.",
                    comment: "Explains both access levels in the agent access editor.")
            )
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            Picker(String(localized: "Scope"), selection: $draft.scope) {
                if draft.scope == nil { Text(String(localized: "Choose a workspace")).tag(nil as LocalAPITargetScope?) }
                ForEach(workspaces) { workspace in
                    Text(workspace.title).tag(Optional(LocalAPITargetScope.workspace(workspace.id)))
                }
                if case .workspace(let id)? = draft.scope, !workspaces.contains(where: { $0.id == id }) {
                    Text(String(localized: "Closed workspace")).tag(Optional(LocalAPITargetScope.workspace(id)))
                }
                Text(String(localized: "All workspaces")).tag(Optional(LocalAPITargetScope.allWorkspaces))
            }

            if let errorMessage {
                Text(errorMessage).foregroundStyle(Color.aw.peach)
            }

            HStack {
                Spacer()
                Button(String(localized: "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(draft.connectionID == nil ? String(localized: "Add App") : String(localized: "Save")) {
                    save(draft)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(draft.scope == nil || draft.label.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 440)
    }
}

private extension String {
    var shellQuoted: String {
        "'" + replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
