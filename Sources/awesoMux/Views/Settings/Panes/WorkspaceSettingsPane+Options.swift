import AppKit
import AwesoMuxConfig
import DesignSystem
import SwiftUI
import UniformTypeIdentifiers

extension WorkspaceSettingsPane {

    @ViewBuilder
    var managedSSHSection: some View {
        SettingsSection(
            index: 3,
            title: String(localized: "Managed SSH", comment: "Workspace settings title."),
            subtitle: String(
                localized:
                    "Choose how SSH connections become managed, approve helper installation, and control links opened on your Mac.",
                comment: "Managed SSH settings section description"
            )
        ) {
            SettingsField(
                label: String(localized: "Always make SSH managed without asking", comment: "Workspace settings label."),
                hint: String(
                    localized:
                        "Every SSH connection you start reconnects through awesoMux as a managed workspace instead of showing a prompt, except destinations on the don’t-ask list below. Turning this on needs background terminal sessions; awesoMux asks before switching them on.",
                    comment: "Workspace settings hint."),
                isFirst: true,
                forwardsAccessibilityToControl: true
            ) {
                Toggle("Always make SSH managed without asking", isOn: alwaysManageAllDestinations)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            SettingsField(
                label: String(localized: "Always manage these destinations", comment: "Workspace settings label."),
                hint: String(
                    localized:
                        "SSH to a destination below reconnects as managed without asking. Destinations added here persist locally; to have the remote host own the session, answer the prompt on a live connection instead. Removing one restores the usual prompt for it.",
                    comment: "Workspace settings hint.")
            ) {
                alwaysManagedDestinationsControl
            }

            SettingsField(
                label: String(localized: "Never ask to make SSH managed", comment: "Workspace settings label."),
                hint: String(
                    localized:
                        "Stops awesoMux offering to convert SSH connections. Destinations on the always-manage list above keep converting — remove them there to stop that too.",
                    comment: "Workspace settings hint."),
                forwardsAccessibilityToControl: true
            ) {
                Toggle("Never ask to make SSH managed", isOn: neverAskForManagedSSH)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            // Also gated on the always-list being empty: the notice tells the
            // user their SSH connections stay ordinary, which is false for
            // every destination on that list.
            if !appSettingsStore.workspaces.value.managedSSHOffersEnabled,
                appSettingsStore.workspaces.value.managedSSHAlwaysManaged.isEmpty
            {
                managedSSHHelperNotice
            }

            SettingsField(
                label: String(localized: "Don’t ask for these destinations", comment: "Workspace settings label."),
                hint: String(
                    localized: "Removing an alias from below restores automatic offers for it.", comment: "Workspace settings hint.")
            ) {
                managedSSHIgnoredDestinationsControl
            }

            SettingsField(
                label: String(localized: "Open remote web links on your Mac", comment: "Managed SSH browser forwarding setting label"),
                hint: String(
                    localized:
                        "Ask when a remote program requests your browser. Requires a supported helper in a managed SSH workspace. Turning this off stops new requests immediately; reconnect after turning it on.",
                    comment: "Explains remote browser forwarding requirements and the effect of changing the switch"
                ),
                forwardsAccessibilityToControl: true
            ) {
                Toggle(
                    String(localized: "Open remote web links on your Mac", comment: "Managed SSH browser forwarding setting label"),
                    isOn: appSettingsStore.workspaces.binding(\.remoteBrowserEnabled)
                )
                .labelsHidden()
                .toggleStyle(.switch)
            }

            if !appSettingsStore.workspaces.value.remoteBrowserAllowedOrigins.isEmpty {
                SettingsField(
                    label: String(localized: "Websites allowed without asking", comment: "Saved remote browser permissions section title"),
                    hint: String(
                        localized: "Each permission applies to one SSH host and one website address. Remove it to ask again.",
                        comment: "Explains the scope and revocation of saved remote browser permissions"
                    )
                ) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(appSettingsStore.workspaces.value.remoteBrowserAllowedOrigins.keys.sorted(), id: \.self) { host in
                            ForEach(appSettingsStore.workspaces.value.remoteBrowserAllowedOrigins[host, default: []], id: \.self) {
                                origin in
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(host).awFont(AwFont.Interface.body)
                                        Text(origin).awFont(AwFont.Interface.meta).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button(String(localized: "Remove", comment: "Revoke a saved remote browser permission")) {
                                        appSettingsStore.workspaces.update {
                                            $0.remoteBrowserAllowedOrigins[host]?.removeAll { $0 == origin }
                                            if $0.remoteBrowserAllowedOrigins[host]?.isEmpty == true {
                                                $0.remoteBrowserAllowedOrigins.removeValue(forKey: host)
                                            }
                                        }
                                    }
                                    .accessibilityLabel(
                                        String(
                                            localized: "Remove browser permission for \(host) and \(origin)",
                                            comment:
                                                "Revoke permission accessibility label; arguments are the SSH destination and exact website origin"
                                        ))
                                }
                            }
                        }
                    }
                }
            }

            SettingsField(
                label: String(localized: "Remote helper", comment: "Remote helper installation preference label"),
                hint: String(
                    localized:
                        "Choose whether to install or update the helper on supported hosts. Never Ask keeps existing compatible helpers available.",
                    comment: "Remote helper installation preference description"
                ),
                forwardsAccessibilityToControl: true
            ) {
                AppDropdownPicker(
                    title: String(localized: "Remote helper", comment: "Remote helper installation preference label"),
                    selection: Binding(
                        get: { appSettingsStore.workspaces.value.remoteHelperInstallPolicy },
                        set: { policy in
                            guard policy != appSettingsStore.workspaces.value.remoteHelperInstallPolicy else { return }
                            appSettingsStore.workspaces.update {
                                $0.rememberHelperInstallPolicy(policy)
                            }
                        }
                    ),
                    options: [
                        (
                            WorkspaceConfig.RemoteHelperInstallPolicy.ask,
                            String(
                                localized: "Ask Before Installing", comment: "Remote helper policy: request permission before installation")
                        ),
                        (.alwaysInstall, String(localized: "Always Install", comment: "Remote helper policy: install automatically")),
                        (.neverAsk, String(localized: "Never Ask", comment: "Remote helper policy: do not offer installation")),
                    ])
            }

            if !appSettingsStore.workspaces.value.remoteHelperHostPolicies.isEmpty {
                SettingsField(
                    label: String(localized: "Host helper choices", comment: "Remembered SSH helper choices section title"),
                    hint: String(
                        localized:
                            "These hosts have their own choice. Remove one to use the setting above. Changing the setting above replaces all host choices.",
                        comment: "Explains how per-host helper preferences override and reset to the global preference"
                    )
                ) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(appSettingsStore.workspaces.value.remoteHelperHostPolicies.keys.sorted(), id: \.self) { host in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(host).awFont(AwFont.Interface.body)
                                    Group {
                                        switch appSettingsStore.workspaces.value.remoteHelperHostPolicies[host, default: .ask] {
                                        case .ask: Text("Ask Before Installing")
                                        case .alwaysInstall: Text("Always Install")
                                        case .neverAsk: Text("Never Ask")
                                        }
                                    }
                                    .awFont(AwFont.Interface.meta)
                                    .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Remove") {
                                    appSettingsStore.workspaces.update {
                                        $0.remoteHelperHostPolicies.removeValue(forKey: host)
                                    }
                                    guard appSettingsStore.workspaces.value.remoteHelperHostPolicies[host] == nil else { return }
                                    TerminalAccessibilityAnnouncer.announce(
                                        String(
                                            localized: "Removed helper choice for \(host)",
                                            comment:
                                                "Announces successful removal of a remembered SSH helper choice; argument is the SSH destination"
                                        )
                                    )
                                }
                                .accessibilityLabel(
                                    String(
                                        localized: "Remove helper choice for \(host)",
                                        comment: "Revoke a saved SSH helper choice; argument is the SSH destination")
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    private var neverAskForManagedSSH: Binding<Bool> {
        Binding(
            get: { !appSettingsStore.workspaces.value.managedSSHOffersEnabled },
            set: { neverAsk in
                appSettingsStore.workspaces.update {
                    $0.managedSSHOffersEnabled = !neverAsk
                    // Keep the two blanket switches from reading as both-on.
                    // The decline would win, so the always-toggle would sit
                    // there enabled and inert — which is the state that made
                    // this pane lie about what it was doing.
                    if neverAsk {
                        $0.managedSSHAlwaysManageAllDestinations = false
                    }
                }
            }
        )
    }

    private var alwaysManageAllDestinations: Binding<Bool> {
        Binding(
            get: { appSettingsStore.workspaces.value.managedSSHAlwaysManageAllDestinations },
            set: { alwaysManage in
                appSettingsStore.workspaces.update {
                    $0.managedSSHAlwaysManageAllDestinations = alwaysManage
                    // The mirror of the never-ask binding: a blanket grant
                    // cannot coexist with the blanket decline that outranks it.
                    if alwaysManage {
                        $0.managedSSHOffersEnabled = true
                    }
                }
            }
        )
    }
}
