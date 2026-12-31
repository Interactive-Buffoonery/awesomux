import AppKit
import AwesoMuxConfig
import DesignSystem
import SwiftUI

struct SetupWizardAgentsStep: View {
    let store: AppSettingsStore
    let agents: SetupWizardAgentsModel
    let notifications: NotificationAuthorizationModel
    let isMeasuring: Bool
    let presentationToken: Int
    let requestNotifications: () -> Void

    private var notificationStatus: String {
        switch notifications.status {
        case .unknown:
            String(localized: "Checking…", comment: "Setup wizard notification permission status while it loads")
        case .notDetermined:
            String(localized: "Not requested yet", comment: "Setup wizard notification permission status")
        case .authorized:
            String(localized: "Allowed", comment: "Setup wizard notification permission status")
        case .denied:
            String(localized: "Denied", comment: "Setup wizard notification permission status")
        }
    }

    private var notificationStatusColor: Color {
        switch notifications.status {
        case .unknown, .notDetermined: Color.awesoMux.textFaint
        case .authorized: Color.awesoMux.green
        case .denied: Color.awesoMux.red
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            WizardBeat(
                heading: String(localized: "agents, watched", comment: "Welcome tour heading for the agents beat"),
                visible: String(
                    localized:
                        "Run an agent you've already installed, such as Claude Code or Codex. Set up its integration below for more reliable activity updates. Allow notifications for alerts while you're in another app; delivery follows your notification settings.",
                    comment: "Setup wizard agents step, introducing agent awareness and notifications."))

            VStack(alignment: .leading, spacing: 0) {
                ForEach(AgentIntegrationDisplayProvider.allCases, id: \.self) { display in
                    WizardRow(isFirst: display == AgentIntegrationDisplayProvider.allCases.first) {
                        SetupWizardAgentRow(display: display, agents: agents)
                    }
                }
                WizardRow {
                    HStack(spacing: 10) {
                        WizardLabel(
                            title: String(
                                localized: "Notifications", comment: "Setup wizard label for notification permission")
                        )
                        // The status element carries the same name.
                        .accessibilityHidden(true)
                        WizardStatus(
                            label: notificationStatus, color: notificationStatusColor,
                            accessibilityLabel: String(
                                localized: "Notifications",
                                comment: "Setup wizard label for notification permission"))
                        // macOS shows its prompt once per app; after that the
                        // choice lives in System Settings.
                        if notifications.status == .notDetermined {
                            Button(
                                String(
                                    localized: "Allow…",
                                    comment: "Setup wizard button that shows the macOS notification prompt"),
                                action: requestNotifications
                            )
                            .awButtonStyle(.primary)
                        }
                    }
                }
                WizardRow {
                    let isAvailable = notifications.status == .authorized
                    let isDenied = notifications.status == .denied
                    let hint =
                        isDenied
                        ? String(
                            localized: "Notifications are off.",
                            comment: "Setup wizard hint under the needs-input switch while notifications are denied")
                        : String(
                            localized: "Allow notifications first",
                            comment:
                                "Setup wizard hint under the needs-input switch while notifications are not allowed")
                    VStack(alignment: .leading, spacing: 4) {
                        WizardSwitch(
                            title: String(
                                localized: "Notify when an agent needs input",
                                comment: "Setup wizard switch for needs-input notifications"),
                            isOn: store.notifications.binding(\.notifyOnNeedsAttention)
                        )
                        .disabled(!isAvailable)
                        .accessibilityHint(isAvailable ? "" : hint)
                        if !isAvailable {
                            let caption = WizardCaption(text: hint).accessibilityHidden(true)
                            // macOS asks once; after a denial only System Settings can change it.
                            if isDenied {
                                let link = Button("Open System Settings") {
                                    notifications.openSystemNotificationSettings()
                                }
                                .awButtonStyle(.link)
                                .accessibilityHint("Opens the macOS Notifications settings pane for awesoMux.")
                                ViewThatFits(in: .horizontal) {
                                    HStack(spacing: 8) {
                                        caption; link
                                    }
                                    VStack(alignment: .leading, spacing: 4) {
                                        caption; link
                                    }
                                }
                            } else {
                                caption
                            }
                        }
                    }
                }
            }
        }
        // Also per presentation: the page outlives a dismiss, and dismissing
        // cancelled the probes a reopen on this step must restart.
        .onChange(of: presentationToken, initial: true) { _, _ in
            guard !isMeasuring else { return }
            notifications.refresh()
            agents.refreshAll()
        }
        .onChange(of: store.agentIntegrations.value) { previous, current in
            guard !isMeasuring else { return }
            agents.reconcileSetups(from: previous, to: current)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard !isMeasuring else { return }
            notifications.refresh()
        }
    }
}

// MARK: - Agents

private struct SetupWizardAgentRow: View {
    let display: AgentIntegrationDisplayProvider
    let agents: SetupWizardAgentsModel

    private struct PendingInstall {
        let setup: AgentIntegrationSetup
        let confirmation: AgentPluginConfirmation
    }

    @State private var pendingInstall: PendingInstall?

    var body: some View {
        let setup = agents.setup(for: display)
        let isEnabled = setup.enabled
        let installError = agents.installError(for: display, setup: setup)
        if let provider = display.pluginProvider {
            let state = agents.pluginState(provider)
            let isBusy = state.isBusy || agents.isPluginTaskRunning(provider)
            row(title: state.title, isEnabled: isEnabled, isBusy: isBusy) {
                if isEnabled {
                    WizardStatus(
                        label: state.statusLabel,
                        color: AgentPluginStatusBadge.color(for: state.status),
                        accessibilityLabel: statusAccessibilityLabel(state.title),
                        accessibilityHint: state.statusDetail)
                    // A failed install stays retryable even when its status
                    // (lock contention reports needsRepair) offers no Install.
                    if !isBusy && (state.allowsEnable || installError != nil) {
                        installButton(title: state.title) {
                            pendingInstall = PendingInstall(setup: setup, confirmation: agents.confirmation(provider, setup: setup))
                        }
                    }
                }
            } detail: {
                if isEnabled {
                    detailText(state.distWarning)
                    if let installError {
                        detailText(installError, isFailure: true)
                    } else {
                        detailText(
                            state.failureSummary ?? state.guidance ?? (state.needsAttention ? state.statusDetail : nil))
                    }
                }
            }
            .onChange(of: setup) { _, _ in pendingInstall = nil }
            .sheet(isPresented: Binding(get: { pendingInstall != nil }, set: { if !$0 { pendingInstall = nil } })) {
                if let pending = pendingInstall {
                    DecisionSheet(
                        title: pending.confirmation.title, detail: pending.confirmation.message,
                        action: String(localized: "Install"), destructive: false, cancel: { pendingInstall = nil },
                        accept: {
                            pendingInstall = nil
                            agents.installPlugin(provider, confirmedSetup: pending.setup)
                        })
                }
            }
        } else if let provider = display.installable {
            let state = agents.installableState(provider)
            row(title: state.title, isEnabled: isEnabled, isBusy: false) {
                if isEnabled {
                    WizardStatus(
                        label: state.isAuthoritative
                            ? state.status.label
                            : String(
                                localized: "Checking…",
                                comment: "Agent integration status badge while a check is in flight"),
                        color: state.status.badgeColor,
                        accessibilityLabel: statusAccessibilityLabel(state.title),
                        accessibilityHint: state.status.detail)
                    if state.canInstall {
                        installButton(title: state.title) { agents.install(provider) }
                    }
                }
            } detail: {
                if isEnabled {
                    if let installError {
                        detailText(installError, isFailure: true)
                    } else {
                        detailText(Self.needsAttention(state.status) ? state.status.detail : nil)
                    }
                }
            }
        }
    }

    private static func needsAttention(_ status: AgentIntegrationSettingsStatus) -> Bool {
        switch status {
        case .needsRepair, .updateAvailable, .installStateRepairRequired, .timedOut, .blocked: true
        default: false
        }
    }

    private func statusAccessibilityLabel(_ title: String) -> String {
        String(
            localized: "\(title) status",
            comment: "Accessibility label for an agent plugin status badge; argument is the provider name.")
    }

    private func row(
        title: String,
        isEnabled: Bool,
        isBusy: Bool,
        @ViewBuilder status: () -> some View,
        @ViewBuilder detail: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                // The row's spare width toggles too. Hidden from VoiceOver:
                // the switch and status already carry the name.
                WizardLabel(title: title)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard !isBusy else { return }
                        agents.setEnabled(!isEnabled, for: display)
                    }
                    .accessibilityHidden(true)
                status()
                // Enabling only opts in to status checks; Install is its own click.
                Toggle(
                    isOn: Binding(
                        get: { isEnabled },
                        set: { agents.setEnabled($0, for: display) })
                ) {
                    EmptyView()
                }
                .toggleStyle(AwToggleStyle())
                .disabled(isBusy)
                .help(isEnabled ? "Disable \(title)" : "Enable \(title)")
                .accessibilityLabel(
                    String(
                        localized: "\(title) integration",
                        comment: "Accessibility label for an agent integration switch; argument is the provider name.")
                )
                .accessibilityValue(
                    isEnabled
                        ? String(localized: "Enabled", comment: "Accessibility value of an agent integration switch")
                        : String(localized: "Disabled", comment: "Accessibility value of an agent integration switch"))
            }
            detail()
        }
    }

    private func installButton(title: String, action: @escaping () -> Void) -> some View {
        Button(String(localized: "Install", comment: "Setup wizard button installing an agent integration"), action: action)
            .awButtonStyle(.primary)
            .accessibilityLabel(
                String(
                    localized: "Install \(title) integration",
                    comment: "Accessibility label for a setup wizard install button; argument is the provider name."))
    }

    /// Install failures read in the error color (4.8:1 on the Latte window);
    /// other notes use the corrected secondary text.
    @ViewBuilder
    private func detailText(_ text: String?, isFailure: Bool = false) -> some View {
        if let text, !text.isEmpty {
            Text(text)
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(isFailure ? Color.awesoMux.red : Color.awesoMux.railText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
