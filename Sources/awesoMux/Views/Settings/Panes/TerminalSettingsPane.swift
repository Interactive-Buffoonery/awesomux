import AwesoMuxConfig
import DesignSystem
import SwiftUI

struct TerminalSettingsPane: View {
    @Environment(AppSettingsStore.self) private var appSettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSection(index: 1, title: String(localized: "Cursor", comment: "Terminal settings title.")) {
                SettingsField(
                    label: String(localized: "Cursor style", comment: "Terminal settings label."),
                    hint: String(localized: "Style picker lands once the runtime exposes a setter.", comment: "Terminal settings hint."),
                    isFirst: true
                ) {
                    Text("Block (libghostty default)")
                        .awFont(AwFont.Interface.label)
                        .foregroundStyle(Color.awesoMux.text2)
                }

                SettingsField(
                    label: String(localized: "Cursor glow", comment: "Terminal settings label."),
                    hint: String(
                        localized: "Adds an accent halo to the chrome cursor indicator. Does not affect the libghostty surface cursor.",
                        comment: "Terminal settings hint."),
                    // Bare .labelsHidden() Toggle — let the field supply its name.
                    forwardsAccessibilityToControl: true
                ) {
                    Toggle("Cursor glow", isOn: appSettingsStore.appearance.binding(\.cursorGlow))
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
            }

            SettingsSection(
                index: 2,
                title: String(localized: "Clipboard", comment: "Terminal settings title."),
                subtitle: String(
                    localized:
                        "What terminal programs may read or write, and whether selecting text copies it. These controls are independent.",
                    comment: "Terminal settings subtitle.")
            ) {
                SettingsField(
                    label: String(localized: "Program writes (OSC 52)", comment: "Terminal settings label."),
                    hint: String(
                        localized:
                            "Applies when terminal output asks awesoMux to replace the clipboard, including SSH and agent sessions. Commands like pbcopy write to macOS directly.",
                        comment: "Terminal settings hint."),
                    isFirst: true
                ) {
                    SettingsSegmented(
                        options: clipboardWritePolicyOptions,
                        selection: appSettingsStore.terminal.binding(\.clipboardWritePolicy)
                    )
                }

                SettingsField(
                    label: String(localized: "Program reads (OSC 52)", comment: "Terminal settings label."),
                    hint: String(
                        localized:
                            "Asks before terminal escape sequences can read the clipboard. Turning this off denies those reads without prompting.",
                        comment: "Terminal settings hint."),
                    forwardsAccessibilityToControl: true
                ) {
                    Toggle(
                        "Ask before terminal programs read the clipboard",
                        isOn: appSettingsStore.terminal.binding(\.confirmClipboardRead)
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                }

                SettingsField(
                    label: String(localized: "Highlight to copy", comment: "Terminal settings label."),
                    // Independent of the policy above on purpose: this is your own
                    // selection, not a program write, so it copies even when
                    // program writes are denied. Name the privacy blast radius —
                    // the people most likely to enable it have secrets on screen.
                    hint: String(
                        localized:
                            "Copies text you select to the clipboard. Because it's your own selection it copies regardless of the program-writes setting above, and may sync to your other devices via Universal Clipboard. \"System default\" defers to Ghostty (on, for macOS).",
                        comment: "Terminal settings hint.")
                ) {
                    SettingsSegmented(
                        options: copyOnSelectOptions,
                        selection: appSettingsStore.terminal.binding(\.copyOnSelect)
                    )
                }
            }

            SettingsSection(
                index: 3,
                title: String(localized: "Background sessions", comment: "Terminal settings title."),
                subtitle: String(
                    localized:
                        "Terminal sessions can keep running in the background through the command bridge, surviving a closed pane and reattaching later — including agent sessions.",
                    comment: "Terminal settings subtitle.")
            ) {
                SettingsField(
                    label: String(localized: "Keep sessions running in the background", comment: "Terminal settings label."),
                    hint: String(
                        localized:
                            "Runs new terminal panes through the amx command bridge so a session keeps running when its pane closes and can reattach later. Takes effect when a pane opens or recreates its terminal; already-open panes keep their current mode until they close or awesoMux relaunches.",
                        comment: "Terminal settings hint."),
                    isFirst: true,
                    forwardsAccessibilityToControl: true
                ) {
                    Toggle(
                        "Keep terminal sessions running in the background", isOn: appSettingsStore.terminal.binding(\.commandBridgeEnabled)
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                }

                if appSettingsStore.terminal.value.commandBridgeEnabled || appSettingsStore.terminal.value.daemonIdleCapEnabled {
                    SettingsField(
                        label: String(localized: "Auto-clean up at launch", comment: "Terminal settings label."),
                        hint: String(
                            localized:
                                "At launch, remove idle, disconnected sessions outside your workspaces and reopen history. Pinned sessions are kept.",
                            comment: "Terminal settings hint."),
                        forwardsAccessibilityToControl: true
                    ) {
                        Toggle(
                            "Auto-clean up idle background sessions at launch",
                            isOn: appSettingsStore.terminal.binding(\.daemonIdleCapEnabled)
                        )
                        .labelsHidden()
                        .toggleStyle(.switch)
                    }

                    SettingsField(
                        label: String(localized: "Minimum session age", comment: "Terminal settings label."),
                        hint: String(
                            localized:
                                "Age is measured from when the session started. It must also be idle at launch.",
                            comment: "Terminal settings hint.")
                    ) {
                        // A custom age can fall between whole days. Step to the
                        // next day boundary in either direction.
                        let minutes = max(1, appSettingsStore.terminal.value.daemonIdleCapMinutes)
                        Stepper(
                            cleanupAgeLabel,
                            onIncrement: setCleanupAgeAction(days: minutes / 1440 + 1),
                            onDecrement: setCleanupAgeAction(days: min(90, (minutes - 1) / 1440))
                        )
                        .disabled(!appSettingsStore.terminal.value.daemonIdleCapEnabled)
                        .accessibilityLabel("Minimum session age")
                        .accessibilityValue(cleanupAgeLabel)
                        .accessibilityHint("A session must be at least this old and idle at launch to be cleaned up.")
                    }
                }
            }
        }
    }

    private func setCleanupAgeAction(days: Int) -> (() -> Void)? {
        guard (1...90).contains(days) else { return nil }
        return { appSettingsStore.terminal.update { $0.daemonIdleCapMinutes = days * 1440 } }
    }

    private var cleanupAgeLabel: String {
        guard let minutes = appSettingsStore.terminal.value.configuredDaemonAgeMinutes else {
            return String(localized: "Invalid age", comment: "Invalid session cleanup age in the configuration file.")
        }
        return LocalizedPluralStrings.terminalCapAge(minutes: minutes)
    }

    private var copyOnSelectOptions: [SettingsSegmented<TerminalConfig.CopyOnSelect>.Option] {
        [
            .init(
                value: .inherit,
                label: "System default",
                accessibilityLabel: "Defer to Ghostty's default highlight-to-copy behavior"
            ),
            .init(
                value: .off,
                label: "Off",
                accessibilityLabel: "Never copy selections automatically"
            ),
            .init(
                value: .enabled,
                label: "On",
                accessibilityLabel: "Always copy selections to the clipboard"
            ),
        ]
    }

    private var clipboardWritePolicyOptions: [SettingsSegmented<TerminalConfig.ClipboardWritePolicy>.Option] {
        [
            .init(
                value: .ask,
                label: "Ask",
                accessibilityLabel: "Ask before terminal clipboard writes"
            ),
            .init(
                value: .allow,
                label: "Allow",
                accessibilityLabel: "Always allow terminal clipboard writes"
            ),
            .init(
                value: .deny,
                label: "Deny",
                accessibilityLabel: "Always deny terminal clipboard writes"
            ),
        ]
    }
}
