import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

struct RemoteWorkspaceGroupCreateSheet: View {
    let existingGroupNames: [String]
    let onCancel: () -> Void
    let onCreate: (_ name: String, _ target: RemoteTarget) -> Void

    @Environment(AppSettingsStore.self) private var appSettingsStore
    @State private var draftName = ""
    @State private var draftHost = ""
    @State private var adjustmentAnnouncementGate = GroupNameAdjustmentAnnouncementGate()
    @FocusState private var isHostFocused: Bool

    var body: some View {
        // Shared validator, not bare RemoteTarget(parsing:): option-like
        // destinations must be rejected at every creation boundary, and the
        // store guard returning nil would otherwise leave a dead Create button.
        let target = SSHWorkspaceDestinationValidation.target(from: draftHost)
        let nameDraft = WorkspaceGroupNameDraft(
            typedName: draftName,
            existingGroupNames: existingGroupNames,
            allowsEmptyName: true
        )
        let canCreate = target != nil && nameDraft.canSubmit

        return VStack(alignment: .leading, spacing: 16) {
            Text("New Remote Workspace Group")
                .dialogTitle()

            Text("Name")
                .awFont(AwFont.Interface.label)
                .foregroundStyle(Color.awesoMux.text2)

            TextField(
                "Group name (optional)",
                text: Binding(
                    get: { draftName },
                    set: { draftName = WorkspaceGroupNameDraft.clampedInput($0) }
                )
            )
            .dialogField()
            .autocorrectionDisabled(true)
            .accessibilityLabel("Workspace group name")
            .onSubmit { submit(nameDraft: nameDraft, target: target) }
            .onChange(of: draftName) { _, _ in
                adjustmentAnnouncementGate.editingChanged()
            }

            WorkspaceGroupNameFeedback(draft: nameDraft)

            Text("Host")
                .awFont(AwFont.Interface.label)
                .foregroundStyle(Color.awesoMux.text2)

            TextField("user@host", text: $draftHost)
                .dialogField()
                .autocorrectionDisabled(true)
                .focused($isHostFocused)
                .accessibilityLabel("Remote host")
                .onSubmit { submit(nameDraft: nameDraft, target: target) }

            if let message = SSHWorkspaceDestinationValidation.message(for: draftHost) ?? settingsErrorMessage {
                Text(message)
                    .awFont(AwFont.Interface.label)
                    .foregroundStyle(Color.awesoMux.text2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !backgroundSessionsEnabled {
                Label(
                    "Managed SSH requires background terminal sessions. awesoMux will turn them on when you create the group.",
                    systemImage: "info.circle"
                )
                .awFont(AwFont.Interface.label)
                .foregroundStyle(Color.awesoMux.text2)
                .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()

                Button("Cancel", role: .cancel) {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)
                .awButtonStyle(.ghost)

                Button(primaryButtonLabel) {
                    submit(nameDraft: nameDraft, target: target)
                }
                .keyboardShortcut(.defaultAction)
                .awButtonStyle(.primary)
                .disabled(!canCreate)
                // Conditional hint on one stable button identity — an if/else
                // over two button copies resets focus mid-edit.
                .accessibilityHint(
                    nameDraft.validationMessage
                        ?? SSHWorkspaceDestinationValidation.message(for: draftHost)
                        ?? String(
                            localized: "Enter a host to enable Create",
                            comment: "Accessibility hint for the disabled Create button in the New Remote Workspace Group sheet"),
                    isEnabled: !canCreate
                )
            }
        }
        .dialogSurface(width: 460)
        .accessibilityLabel("New Remote Workspace Group")
        .onAppear {
            isHostFocused = true
        }
    }

    private func submit(nameDraft: WorkspaceGroupNameDraft, target: RemoteTarget?) {
        guard nameDraft.canSubmit, let target else {
            return
        }
        guard backgroundSessionsEnabled || enableBackgroundSessions() else { return }
        adjustmentAnnouncementGate.announceIfNeeded(for: nameDraft)
        onCreate(nameDraft.sanitizedName, target)
    }

    private var backgroundSessionsEnabled: Bool {
        appSettingsStore.terminal.value.commandBridgeEnabled
    }

    private var primaryButtonLabel: String {
        if backgroundSessionsEnabled {
            return String(localized: "Create", comment: "Button that creates a remote workspace group")
        }
        return String(
            localized: "Enable and Create",
            comment: "Button that enables background sessions and creates a remote workspace group"
        )
    }

    private var settingsErrorMessage: String? {
        backgroundSessionsEnabled ? nil : appSettingsStore.latestError?.displayText
    }

    private func enableBackgroundSessions() -> Bool {
        appSettingsStore.terminal.update { $0.commandBridgeEnabled = true }
        guard backgroundSessionsEnabled else {
            TerminalAccessibilityAnnouncer.announceSettingsError(settingsErrorMessage)
            return false
        }
        return true
    }
}
