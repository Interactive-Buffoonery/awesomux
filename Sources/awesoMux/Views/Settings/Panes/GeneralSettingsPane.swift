import AppKit
import AwesoMuxConfig
import DesignSystem
import SwiftUI

struct GeneralSettingsPane: View {
    private static let openAtLoginLabel = String(
        localized: "Open at Login",
        comment: "Settings field and VoiceOver label for controlling whether awesoMux opens when the user logs in."
    )

    @Environment(AppSettingsStore.self) private var appSettingsStore
    @State private var loginItemModel = LoginItemSettingsModel()
    @State private var defaultTerminalModel = DefaultTerminalSettingsModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSection(
                index: 1, title: String(localized: "Startup", comment: "General settings title."),
                subtitle: String(localized: "What awesoMux does the moment you launch it.", comment: "General settings subtitle.")
            ) {
                SettingsField(
                    label: String(localized: "Restore workspaces", comment: "General settings label."),
                    // The hint is forwarded as the toggle's VoiceOver hint, so
                    // "Applies on next launch" was actively wrong for screen
                    // reader users: turning this on now validates the saved
                    // file immediately, and can pause saving as a result.
                    hint: String(
                        localized:
                            "Reopen the sidebar groups and sessions from the previous launch. Restoring happens at the next launch; turning this on checks the saved file right away.",
                        comment: "General settings hint."),
                    isFirst: true,
                    forwardsAccessibilityToControl: true
                ) {
                    Toggle("Restore workspaces", isOn: appSettingsStore.general.binding(\.restoreWorkspaces))
                        .labelsHidden()
                        .toggleStyle(.switch)
                }

                SettingsField(
                    label: String(localized: "Refresh remote Markdown on launch", comment: "General settings label."),
                    hint: String(
                        localized:
                            "Fetch restored remote Markdown over SSH at the next launch. When off, use Refresh in a document to fetch its latest copy.",
                        comment: "General settings hint for optional remote document refresh."),
                    forwardsAccessibilityToControl: true
                ) {
                    Toggle("Refresh remote Markdown on launch", isOn: appSettingsStore.general.binding(\.refreshRemoteMarkdownOnLaunch))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .disabled(!appSettingsStore.general.value.restoreWorkspaces)
                }

                SettingsField(
                    label: Self.openAtLoginLabel,
                    hint: loginItemModel.statusHint,
                    forwardsAccessibilityToControl: true,
                    forwardsHintToControl: false
                ) {
                    VStack(alignment: .trailing, spacing: 4) {
                        Toggle(
                            isOn: Binding(
                                get: { loginItemModel.isRequested },
                                set: { loginItemModel.setRequested($0) }
                            )
                        ) {
                            Text(Self.openAtLoginLabel)
                        }
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .disabled(loginItemModel.status == .unknown)
                        .accessibilityLabel(Text(Self.openAtLoginLabel))
                        .accessibilityValue(Text(loginItemModel.accessibilityValue))
                        .accessibilityHint(Text(loginItemModel.statusHint))

                        Text(loginItemModel.statusLabel)
                            .awFont(AwFont.Interface.meta)
                            .foregroundStyle(Color.awesoMux.text2)
                            .accessibilityHidden(true)

                        if let errorMessage = loginItemModel.errorMessage {
                            Text(errorMessage)
                                .awFont(AwFont.Interface.meta)
                                .foregroundStyle(Color.awesoMux.status.needs)
                                .multilineTextAlignment(.trailing)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityHidden(true)
                        }
                    }
                }
            }

            SettingsSection(
                index: 2,
                title: String(localized: "Default terminal"),
                subtitle: String(localized: "Open executable files and .command scripts in awesoMux.")
            ) {
                SettingsField(
                    label: String(localized: "Default terminal"),
                    hint: String(
                        localized:
                            "Applies to executable files opened from Finder. Apps with their own terminal preference must be configured separately."
                    ),
                    isFirst: true
                ) {
                    VStack(alignment: .trailing, spacing: 4) {
                        Button {
                            Task { await defaultTerminalModel.makeDefault() }
                        } label: {
                            Text(
                                defaultTerminalModel.isDefault
                                    ? String(localized: "awesoMux is the default")
                                    : String(localized: "Make awesoMux the default terminal"))
                        }
                        .disabled(defaultTerminalModel.isDefault || defaultTerminalModel.isUpdating)
                        Text(defaultTerminalModel.applicationURL.path)
                            .awFont(AwFont.Interface.meta)
                            .foregroundStyle(Color.awesoMux.text2)
                            .textSelection(.enabled)
                        if let error = defaultTerminalModel.errorMessage {
                            Text(error)
                                .awFont(AwFont.Interface.meta)
                                .foregroundStyle(Color.awesoMux.status.needs)
                                .multilineTextAlignment(.trailing)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }

            SettingsSection(
                index: 3,
                title: String(localized: "Menu bar", comment: "General settings section title"),
                subtitle: String(
                    localized: "Choose when the awesoMux smile appears in the macOS menu bar.",
                    comment: "General settings menu bar section description"
                )
            ) {
                SettingsField(
                    label: String(localized: "Visibility", comment: "Menu bar visibility settings label"),
                    hint: String(
                        localized: "The badge uses your accent color when a workspace needs acknowledgement or has an unanswered turn.",
                        comment: "Menu bar attention badge settings hint"
                    ),
                    isFirst: true
                ) {
                    SettingsSegmented(
                        options: menuBarVisibilityOptions,
                        selection: appSettingsStore.general.binding(\.menuBarVisibility)
                    )
                }
            }
        }
        .onAppear {
            loginItemModel.refresh()
            defaultTerminalModel.refresh()
        }
        .onChange(of: defaultTerminalModel.errorMessage) { _, message in
            guard let message else { return }
            NSAccessibility.post(
                element: NSApplication.shared,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: message,
                    .priority: NSAccessibilityPriorityLevel.medium.rawValue,
                ]
            )
        }
        .onReceive(
            NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
        ) { _ in
            loginItemModel.refresh()
            defaultTerminalModel.refresh()
        }
    }

    private var menuBarVisibilityOptions: [SettingsSegmented<GeneralConfig.MenuBarVisibility>.Option] {
        [
            .init(
                value: .never,
                label: String(localized: "Never", comment: "Menu bar visibility choice"),
                accessibilityLabel: String(
                    localized: "Never show awesoMux in the menu bar",
                    comment: "Accessibility label for the never-visible menu bar choice"
                )
            ),
            .init(
                value: .needsInput,
                label: String(localized: "Needs input", comment: "Menu bar visibility choice"),
                accessibilityLabel: String(
                    localized: "Show awesoMux in the menu bar when a workspace needs input",
                    comment: "Accessibility label for the needs-input menu bar choice"
                )
            ),
            .init(
                value: .always,
                label: String(localized: "Always", comment: "Menu bar visibility choice"),
                accessibilityLabel: String(
                    localized: "Always show awesoMux in the menu bar",
                    comment: "Accessibility label for the always-visible menu bar choice"
                )
            ),
        ]
    }
}
