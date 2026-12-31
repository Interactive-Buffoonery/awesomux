import AwesoMuxConfig
import DesignSystem
import SwiftUI

struct RemoteAdditionalSSHFeaturesSheet: View {
    @Environment(AppSettingsStore.self) private var appSettingsStore
    @State private var rememberChoice = false
    @State private var rememberAllHosts = false
    @State private var saveError: String?

    let request: RemoteSSHFeaturesSheetPresenter.Request
    let onContinue: () -> Void
    let onInstall: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(
                String(
                    localized: "Enable additional SSH features on \(request.destination)?",
                    comment: "Remote helper setup title. Argument is the declared SSH destination."
                )
            )
            .awFont(AwFont.Interface.title)
            .foregroundStyle(Color.awesoMux.text)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)

            RemoteAdditionalSSHFeaturesView(
                destination: request.destination,
                platform: request.platform,
                installPath: request.installPath
            )

            HStack {
                Toggle("Remember this choice", isOn: $rememberChoice)
                    .toggleStyle(.checkbox)
                AppDropdownPicker(
                    title: String(
                        localized: "Remember choice for",
                        comment: "Label for choosing whether a remembered SSH helper decision applies to one host or all hosts"),
                    selection: $rememberAllHosts,
                    options: [
                        (false, String(localized: "This Host", comment: "Remember an SSH helper decision only for the current host")),
                        (true, String(localized: "All Hosts", comment: "Remember an SSH helper decision for every host")),
                    ]
                )
                .fixedSize()
                .disabled(!rememberChoice)
            }

            if let saveError {
                Text(saveError)
                    .awFont(AwFont.Interface.label)
                    .foregroundStyle(Color.awesoMux.text)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if rememberChoice {
                Button("Never Ask") { choose(install: false) }
                    .awButtonStyle(.ghost)
            }
            AwDecisionFooter(
                action: confirmTitle,
                hint: String(localized: "Press ⌘Return to confirm. Return or Esc continues without installing."),
                destructive: false,
                cancelTitle: String(localized: "Continue Without Helper"),
                cancel: onContinue, accept: { choose(install: true) })
        }
        .dialogSurface()
        .interactiveDismissDisabled(true)
        .accessibilityElement(children: .contain)
    }

    private func choose(install: Bool) {
        saveError = nil
        if rememberChoice {
            saveError = Self.remember(
                install: install, destination: rememberAllHosts ? nil : request.destination, store: appSettingsStore
            )
            if saveError != nil {
                TerminalAccessibilityAnnouncer.announceSettingsError(saveError)
                return
            }
        }
        if install { onInstall() } else { onContinue() }
    }

    @MainActor
    static func remember(install: Bool, destination: String? = nil, store: AppSettingsStore) -> String? {
        if let reason = ManagedSSHPreferenceWriteGuard.blockedReason(store: store) { return reason }
        let policy: WorkspaceConfig.RemoteHelperInstallPolicy = install ? .alwaysInstall : .neverAsk
        store.workspaces.update {
            $0.rememberHelperInstallPolicy(policy, for: destination)
        }
        let saved = store.workspaces.value
        let persisted =
            destination.map { saved.remoteHelperHostPolicies[$0] == policy }
            ?? (saved.remoteHelperInstallPolicy == policy && saved.remoteHelperHostPolicies.isEmpty)
        guard persisted else {
            return store.latestError?.displayText
                ?? String(localized: "Couldn’t save the remote helper setting.", comment: "Remote helper preference save error")
        }
        return nil
    }

    private var confirmTitle: String {
        if rememberChoice {
            return String(localized: "Always Install", comment: "Remember approving remote helper installation")
        }
        return switch request.action {
        case .install:
            String(localized: "Install Helper", comment: "Approve remote helper installation button")
        case .update:
            String(localized: "Update Helper", comment: "Approve remote helper update button")
        }
    }
}
