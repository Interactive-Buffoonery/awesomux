import AwesoMuxConfig
import AppKit
import DesignSystem
import SwiftUI

// MARK: - AgentPluginCard

struct AgentPluginCard: View {
    /// The config field's folder; provider-wide fields come from it.
    let state: AgentPluginCardState
    let folders: [AgentPluginCardState]
    /// "Installed in N of M folders" once more than one folder is listed.
    let installSummary: String?
    var enabledSetupCount: Int = 0
    @Binding var isEnabled: Bool
    @Binding var binaryPath: String
    @Binding var configHome: String
    var focusedField: FocusState<AgentIntegrationSettingsFocusedField?>.Binding
    var onCommit: () -> Void
    /// Asks for confirmation copy for the given folder and action; the section
    /// stages it and shows the sheet. Returning the payload (not performing)
    /// keeps the card from owning the runner.
    var confirmation: (AgentPluginTarget, AgentPluginAction) -> AgentPluginConfirmation
    var onConfirmedAction: (AgentPluginTarget, AgentPluginAction) -> Void
    /// Triggers a manual read-only status re-probe of one folder.
    var onCheckStatus: (AgentPluginTarget) -> Void
    /// Cancels an in-flight probe. Only surfaced while a probe is running.
    var onCancel: () -> Void
    var onAddFolder: (String) -> Void
    var onForgetFolder: (AgentPluginTarget) -> Void

    var body: some View {
        AgentIntegrationDisclosureRow(
            title: state.title, subtitle: state.subtitle,
            needsAttention: folders.contains { $0.needsAttention }, enabledSetupCount: enabledSetupCount,
            headerNote: showsCodexPaneStatusNote ? AnyView(CodexPaneStatusNote.summary) : nil,
            introduction: showsCodexPaneStatusNote ? AnyView(CodexPaneStatusNote()) : nil
        ) {
            statusBadge
        } toggle: {
            enableToggle
        } content: {
            fieldGrid
                .disabled(!isEnabled || state.isBusy)
            if let distWarning = state.distWarning {
                warningBanner(distWarning)
            }
            if let note = state.note {
                warningBanner(note)
            }
            pathSummary
            ForEach(folders, id: \.target) { folder in
                AgentPluginFolderSection(
                    state: folder,
                    isEnabled: isEnabled,
                    showsFolderHeader: folders.count > 1,
                    confirmation: { confirmation(folder.target, $0) },
                    onConfirmedAction: { onConfirmedAction(folder.target, $0) },
                    onCheckStatus: { onCheckStatus(folder.target) },
                    onCancel: onCancel,
                    onForget: { onForgetFolder(folder.target) }
                )
            }
            addFolderButton
        }
        .accessibilityElement(children: .contain)
        .onChange(of: folders) { previous, current in
            // The card survives disclosure collapse; folder content does not.
            for folder in current {
                guard let old = previous.first(where: { $0.target == folder.target }),
                    old.statusLabel != folder.statusLabel || old.failureSummary != folder.failureSummary
                else { continue }
                announceStatusChange(folder)
            }
        }
    }

    private func announceStatusChange(_ state: AgentPluginCardState) {
        let statusLabel = state.statusLabel
        let failureSummary = state.failureSummary
        // Several folders can change at once, so every announcement names the
        // provider and folder it is about.
        let provider = state.title
        let folder = state.folderPath
        let message: String
        let priority: NSAccessibilityPriorityLevel
        if let failureSummary {
            let detail =
                failureSummary.hasPrefix("Error:")
                ? String(failureSummary.dropFirst("Error:".count)).trimmingCharacters(in: .whitespaces)
                : failureSummary
            message = String(
                localized: "\(provider) error in \(folder): \(detail)",
                comment:
                    "VoiceOver announcement when an agent plugin check or action fails; arguments are the provider name, the config folder path, and the failure detail"
            )
            // A failure is more urgent than a routine status flip: raise it so
            // VoiceOver interrupts rather than queueing it behind other chatter.
            priority = .high
        } else {
            priority = .medium
            let detail = state.statusDetail
            // Speak operator guidance for any status that carries distinct detail
            // (needs review/repair/unsupported), not only needsReview — otherwise
            // VoiceOver only hears the short badge label on status flips.
            if !detail.isEmpty, detail != statusLabel {
                message = String(
                    localized: "\(provider) status in \(folder): \(statusLabel). \(detail)",
                    comment:
                        "VoiceOver announcement when an agent plugin folder status changes; arguments are the provider name, the config folder path, the status, and its guidance"
                )
            } else {
                message = String(
                    localized: "\(provider) status in \(folder): \(statusLabel).",
                    comment:
                        "VoiceOver announcement when an agent plugin folder status changes; arguments are the provider name, the config folder path, and the status"
                )
            }
        }

        NSAccessibility.post(
            element: NSApplication.shared,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: priority.rawValue,
            ]
        )
    }

    private var addFolderButton: some View {
        Button {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.allowsMultipleSelection = false
            // Provider config folders such as ~/.claude-work are hidden.
            panel.showsHiddenFiles = true
            panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
            panel.prompt = String(localized: "Add", comment: "Confirm button for the agent config folder picker.")
            guard panel.runModal() == .OK, let url = panel.url else { return }
            onAddFolder(url.path)
        } label: {
            Label(
                String(localized: "Add folder…", comment: "Button that opens a picker for another agent config folder."),
                systemImage: "folder.badge.plus"
            )
        }
        .buttonStyle(.bordered)
        .disabled(!isEnabled || state.isBusy)
        .help(
            String(
                localized: "Manage the \(state.title) status plugin in another \(state.configHomeLabel) folder",
                comment: "Help for adding a config folder; arguments are the provider name and config home label.")
        )
        .accessibilityLabel(String(localized: "Add folder", comment: "Accessibility label for the agent config folder picker button."))
        .accessibilityHint(
            String(
                localized: "Manage the \(state.title) status plugin in another \(state.configHomeLabel) folder",
                comment: "Help for adding a config folder; arguments are the provider name and config home label."))
    }

    private var showsCodexPaneStatusNote: Bool {
        state.provider == .codex && isEnabled
    }
}

extension AgentPluginCard {

    // MARK: Header

    @ViewBuilder private var statusBadge: some View {
        if let installSummary {
            AgentPluginStatusBadge(
                label: installSummary,
                color: Color.awesoMux.textFaint,
                accessibilityLabel: String(
                    localized: "\(state.title) status",
                    comment: "Accessibility label for an agent plugin status badge; argument is the provider name."),
                accessibilityHint: ""
            )
        } else {
            AgentPluginStatusBadge(state: state)
        }
    }

    private var enableToggle: some View {
        Toggle("Enable \(state.title)", isOn: $isEnabled)
            .labelsHidden()
            .toggleStyle(.switch)
            .disabled(state.isBusy)
            .help(isEnabled ? "Disable \(state.title)" : "Enable \(state.title)")
            .accessibilityLabel("\(state.title) integration")
            .accessibilityValue(isEnabled ? "Enabled" : "Disabled")
            .accessibilityHint(toggleAccessibilityHint)
    }

    private var toggleAccessibilityHint: String {
        if state.isBusy {
            return String(
                localized: "Unavailable while \(state.title) is checking or updating",
                comment: "Accessibility hint for a busy agent integration toggle; argument is the provider name.")
        }
        return isEnabled
            ? String(
                localized: "Disabling stops awesoMux from probing this provider",
                comment: "Accessibility hint for an enabled agent integration toggle.")
            : String(
                localized: "Enabling allows status probes; installing the plugin is a separate step",
                comment: "Accessibility hint for a disabled agent integration toggle.")
    }

    // MARK: Fields

    private var fieldGrid: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 12) {
                binaryField
                configHomeField
            }
            VStack(alignment: .leading, spacing: 10) {
                binaryField
                configHomeField
            }
        }
    }

    private var binaryField: some View {
        pathEditor(
            label: "Binary path",
            accessibilityLabel: "\(state.title) binary path",
            placeholder: state.binaryPlaceholder,
            text: $binaryPath,
            focusedFieldValue: .binaryPath(AgentIntegrationDisplayProvider(state.provider))
        )
    }

    private var configHomeField: some View {
        pathEditor(
            label: state.configHomeLabel,
            accessibilityLabel: "\(state.title) \(state.configHomeLabel)",
            placeholder: state.configHomePlaceholder,
            text: $configHome,
            focusedFieldValue: .configHome(AgentIntegrationDisplayProvider(state.provider))
        )
    }

    private func pathEditor(
        label: String,
        accessibilityLabel: String,
        placeholder: String,
        text: Binding<String>,
        focusedFieldValue: AgentIntegrationSettingsFocusedField
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .awFont(AwFont.Interface.meta)
                .foregroundStyle(Color.awesoMux.text2)
                .accessibilityHidden(true)
            TextField(placeholder, text: text, prompt: Text(placeholder))
                .textFieldStyle(.roundedBorder)
                .awFont(AwFont.Mono.meta)
                .focused(focusedField, equals: focusedFieldValue)
                .onSubmit(onCommit)
                .accessibilityLabel(accessibilityLabel)
        }
        .frame(minWidth: 220, maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Path summary

    private var pathSummary: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let renderedSourcePath = state.renderedSourcePath {
                pathRow(label: "Plugin source", path: renderedSourcePath)
            }
            if let helperPath = state.helperPath {
                pathRow(label: "Helper", path: helperPath)
            }
        }
    }

    private func pathRow(label: String, path: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .awFont(AwFont.Interface.meta)
                .foregroundStyle(Color.awesoMux.text3)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(width: 92, alignment: .leading)
            Text(path)
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(Color.awesoMux.text2)
                .lineLimit(2)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: "\(label) \(path)"))
    }

    private func warningBanner(_ message: String) -> some View {
        AgentPluginWarningBanner(message: message)
    }
}
