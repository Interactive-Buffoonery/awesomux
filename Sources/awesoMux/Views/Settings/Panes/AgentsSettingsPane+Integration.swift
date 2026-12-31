import AwesoMuxConfig
import DesignSystem
import SwiftUI

enum AgentIntegrationSettingsFocusedField: Hashable {
    case binaryPath(AgentIntegrationDisplayProvider)
    case configHome(AgentIntegrationDisplayProvider)

    /// The install provider whose draft this field edits, or `nil` for a
    /// coming-soon placeholder (whose disabled fields never take focus).
    var installable: AgentIntegrationInstallProvider? {
        switch self {
        case .binaryPath(let display), .configHome(let display):
            display.installable
        }
    }

    var pluginProvider: AgentPluginProvider? {
        switch self {
        case .binaryPath(let display), .configHome(let display):
            display.pluginProvider
        }
    }
}

struct AgentIntegrationSettingsCard: View {
    let state: AgentIntegrationSettingsCardState
    var enabledSetupCount: Int = 0
    @Binding var isEnabled: Bool
    @Binding var binaryPath: String
    @Binding var configHome: String
    var focusedField: FocusState<AgentIntegrationSettingsFocusedField?>.Binding
    var actionResult: AgentIntegrationSettingsActionResult?
    var actionError: String?
    var onCommit: () -> Void
    var onInstall: () -> Void
    var onUninstall: () -> Void

    @State private var lastAnnouncedStatusLabel: String?

    var body: some View {
        AgentIntegrationDisclosureRow(
            title: state.title, subtitle: state.subtitle,
            needsAttention: needsAttention, enabledSetupCount: enabledSetupCount
        ) {
            statusBadge
        } toggle: {
            enableToggle
        } content: {
            fieldGrid
                .disabled(!isEnabled)
            // The action row is not gated on `isEnabled`: a file installed before
            // the provider was turned off must stay removable without re-enabling.
            // The per-button `canInstall`/`canUninstall` flags carry the gate.
            actionRow
            DisclosureGroup {
                pathSummary.padding(.top, 6)
            } label: {
                Text(String(localized: "Technical details", comment: "Agent integration paths disclosure."))
                    .awFont(AwFont.Interface.meta)
                    .foregroundStyle(Color.awesoMux.text2)
            }
        }
        .accessibilityElement(children: .contain)
        // Placeholder → authoritative (and advisory → re-authoritative)
        // transitions otherwise update an unfocused card silently; speak the
        // resolved status so assistive technology learns the check finished.
        //
        // Only when the resolved status is new. Every draft keystroke pause
        // withdraws and restores authority, so announcing each restoration
        // would repeat the same unchanged status at a VoiceOver user for the
        // whole time they are editing a path field.
        .onChange(of: state.isAuthoritative) { _, isAuthoritative in
            guard isAuthoritative, state.status.label != lastAnnouncedStatusLabel else { return }
            lastAnnouncedStatusLabel = state.status.label
            AccessibilityNotification.Announcement(
                String(
                    localized: "\(state.title) status: \(state.status.label)",
                    comment: "Announced when an agent integration card finishes checking and its status resolves"
                )
            ).post()
        }
    }

    private var needsAttention: Bool {
        if actionError != nil || state.binaryValidation.blockingMessage != nil || state.configHomeValidation.blockingMessage != nil {
            return true
        }
        switch state.status {
        case .needsRepair, .updateAvailable, .installStateRepairRequired, .timedOut, .blocked: return true
        default: return false
        }
    }

    private var enableToggle: some View {
        Toggle("Enable \(state.title)", isOn: $isEnabled)
            .labelsHidden()
            .toggleStyle(.switch)
            .help(isEnabled ? "Disable \(state.title)" : "Enable \(state.title)")
            .accessibilityLabel("\(state.title) integration")
            .accessibilityValue(isEnabled ? "Enabled" : "Disabled")
            .accessibilityHint(
                isEnabled
                    ? "Disabling stops awesoMux from checking paths or applying local status events"
                    : "Enabling allows checks and events; installing the provider plugin is a separate step")
    }

    /// Shown whenever the card has no confirmed observation — before the first
    /// probe and after a mutation withdraws authority. Reusing the settled
    /// status here is what let the badge read "Not installed" beside an
    /// "Installed." action message.
    private static let pendingStatusLabel = String(
        localized: "Checking…",
        comment: "Agent integration status badge while a check is in flight"
    )

    private var statusBadge: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(state.status.badgeColor)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(state.isAuthoritative ? state.status.label : Self.pendingStatusLabel)
                .awFont(AwFont.Interface.meta)
                .foregroundStyle(Color.awesoMux.text2)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.awesoMux.surface.chrome, in: RoundedRectangle(cornerRadius: AwRadius.pill))
        .overlay {
            RoundedRectangle(cornerRadius: AwRadius.pill)
                .stroke(Color.awesoMux.border, lineWidth: 0.5)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(state.title) status")
        .accessibilityValue(state.status.label)
        .accessibilityHint(state.status.detail)
    }

    private struct PathField {
        let label: String
        let accessibilityLabel: String
        let placeholder: String
    }

    private var fieldGrid: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 12) { pathEditors }
            VStack(alignment: .leading, spacing: 10) { pathEditors }
        }
    }

    @ViewBuilder
    private var pathEditors: some View {
        pathEditor(
            PathField(label: "Binary path", accessibilityLabel: "\(state.title) binary path", placeholder: state.binaryPlaceholder),
            text: $binaryPath, focusedField: .binaryPath(state.provider), validation: state.binaryValidation
        )
        pathEditor(
            PathField(label: "Config home", accessibilityLabel: "\(state.title) config home", placeholder: state.configHomePlaceholder),
            text: $configHome, focusedField: .configHome(state.provider), validation: state.configHomeValidation
        )
    }

    private func pathEditor(
        _ field: PathField,
        text: Binding<String>,
        focusedField: AgentIntegrationSettingsFocusedField,
        validation: AgentIntegrationPathValidation
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(field.label)
                .awFont(AwFont.Interface.meta)
                .foregroundStyle(Color.awesoMux.text2)
                .accessibilityHidden(true)

            TextField(field.placeholder, text: text, prompt: Text(field.placeholder))
                .textFieldStyle(.roundedBorder)
                .awFont(AwFont.Mono.meta)
                .focused(self.focusedField, equals: focusedField)
                .onSubmit(onCommit)
                .accessibilityLabel(field.accessibilityLabel)
                .accessibilityHint(validationText(validation))

            Text(validationText(validation))
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(validation.blockingMessage == nil ? Color.awesoMux.text3 : Color.awesoMux.red)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(minWidth: 220, maxWidth: .infinity, alignment: .leading)
    }

    private var pathSummary: some View {
        VStack(alignment: .leading, spacing: 6) {
            AgentIntegrationSettingsPathRow(label: "Template", path: state.templatePath)
            AgentIntegrationSettingsPathRow(label: "Staged", path: state.renderedPath)
            // Surface the installed file whenever one is on disk, including the
            // off-but-installed case where the status badge reads "Off" and no
            // longer names the path.
            if let installedPath = state.installedPath {
                AgentIntegrationSettingsPathRow(label: "Installed", path: installedPath)
            }
            AgentIntegrationSettingsPathRow(
                label: "Destination",
                path: state.globalInstallPath
            )
        }
    }

    private var actionRow: some View {
        AgentActionFlowLayout(spacing: 10) {
            Button(action: onInstall) {
                Label(state.actionTitle, systemImage: state.actionSystemImage)
            }
            .disabled(!state.canInstall)
            .buttonStyle(.bordered)
            .help(installHelp)
            .accessibilityHint(installHelp)

            Button(action: onUninstall) {
                Label("Remove", systemImage: "trash")
            }
            // Authority gates Remove as well as Install: between a file
            // mutation and its confirming probe, the pre-mutation observation
            // must not be actionable.
            .disabled(!state.isAuthoritative || !state.canUninstall)
            .buttonStyle(.bordered)
            .help(removeHelp)
            .accessibilityHint(removeHelp)

            Text(actionMessage)
                .awFont(AwFont.Interface.meta)
                .foregroundStyle(actionError == nil ? Color.awesoMux.text3 : Color.awesoMux.red)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

        }
    }

    private var installHelp: String {
        if !state.isAuthoritative {
            return String(
                localized: "Checking the current status…",
                comment: "Install button hint while the integration check is still in flight")
        }
        return state.canInstall ? state.actionTitle : state.status.detail
    }

    private var removeHelp: String {
        if !state.isAuthoritative {
            return String(
                localized: "Checking for an installed file…",
                comment: "Remove button hint while the integration check is still in flight")
        }
        if state.status == .timedOut {
            // A timed-out check leaves installed state unknown; a confident
            // "nothing to remove" would be false.
            return String(
                localized: "Couldn't check whether an installed file exists.",
                comment: "Remove button hint after checking timed out")
        }
        return state.canUninstall ? "Remove the installed awesoMux file" : "No installed file to remove"
    }

    /// Marks path validations as describing the previous input while a fresh
    /// validation is still pending.
    private func validationText(_ validation: AgentIntegrationPathValidation) -> String {
        guard state.isValidating else { return validation.displayText }
        return String(
            localized: "\(validation.displayText) (checking…)",
            comment: "Path validation text suffixed while a re-validation of the edited field is still in flight")
    }

    private var actionMessage: String {
        if let actionError {
            return actionError
        }
        if actionResult != nil {
            return AgentIntegrationSettingsStatus.installed.detail
        }
        return state.status.detail
    }
}

private struct AgentIntegrationSettingsPathRow: View {
    let label: String
    let path: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .awFont(AwFont.Interface.meta)
                .foregroundStyle(Color.awesoMux.text3)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(width: 72, alignment: .leading)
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
}

extension AgentIntegrationSettingsStatus {
    var badgeColor: Color {
        switch self {
        case .disabled, .checking, .notInstalled:
            Color.awesoMux.textFaint
        case .staged:
            Color.awesoMux.sky
        case .installed:
            Color.awesoMux.green
        case .needsRepair, .updateAvailable, .installStateRepairRequired, .timedOut:
            Color.awesoMux.peach
        case .blocked:
            Color.awesoMux.red
        }
    }
}
