import AppKit
import AwesoMuxConfig
import DesignSystem
import SwiftUI

struct BrowserSettingsPane: View {
    @Environment(TerminalBrowserSettingsModel.self) private var model
    @Environment(AppSettingsStore.self) private var settings
    let window: @MainActor () -> NSWindow?

    var isSetup = false
    @State private var shortcutIssue: String?

    private let installCommand = "brew install --cask terminal-browser"

    var body: some View {
        SettingsSection(
            index: isSetup ? nil : 1,
            title: String(localized: "Terminal Browser"),
            subtitle: String(localized: "Open websites and local HTML files beside your terminal."),
            badge: statusLabel
        ) {
            Group {
                if model.status == .notInstalled {
                    installInstructions
                }
                executableRow
                if model.canEnable, model.status != .notInstalled {
                    enableAction
                }
                if model.canDisable, !isSetup {
                    SettingsField(
                        label: String(localized: "Integration"),
                        hint: String(localized: "Open browser panes keep running after you disable the integration.")
                    ) {
                        Button(String(localized: "Disable")) { Task { await model.disable() } }
                            .awButtonStyle(.ghost, wraps: true)
                    }
                }
            }
            .disabled(!model.canEdit || model.isApplying)

            if !isSetup {
                localLinksRow.disabled(!model.canEdit)
                shortcutRow
            }

            if model.status == .enabled, !isSetup {
                note(
                    String(
                        localized: "Terminal Browser closes when you quit awesoMux, even with background sessions enabled.",
                        comment: "Browser settings explanation of browser tab lifetime."
                    ))
                note(String(localized: "Open a new terminal to use the command."))
                if settings.terminal.value.commandBridgeEnabled {
                    note(TerminalBrowserSettingsModel.backgroundSessionsExplanation)
                }
            }

            if let issue = model.issue {
                note(issue)
            } else if model.status == .unavailable, model.canEdit {
                note(String(localized: "Terminal Browser is unavailable. Choose an executable to reconnect it."))
            }
        }
        .task { await model.refresh() }
        .onChange(of: statusLabel) { _, label in TerminalAccessibilityAnnouncer.announce(label) }
        .onChange(of: model.issue) { _, issue in
            if let issue { TerminalAccessibilityAnnouncer.announce(issue) }
        }
    }

    private var localLinksRow: some View {
        let title = String(localized: "Local links", comment: "Browser settings label for local terminal links.")
        return SettingsField(
            label: title,
            hint: String(
                localized:
                    "Applies to HTTP and HTTPS links to localhost, 127.0.0.1, and [::1]. Links in remote workspaces and the floating panel open in the default browser.",
                comment: "Addresses and workspaces eligible for the local link preference."),
            forwardsAccessibilityToControl: true
        ) {
            AppDropdownPicker(
                title: title,
                selection: Binding(
                    get: { model.localLinkDestination },
                    set: { model.rememberLocalLinkDestination($0) }),
                options: [
                    (
                        TerminalConfig.LocalLinkDestination.ask,
                        String(localized: "Ask Each Time", comment: "Prompt before opening a local link.")
                    ),
                    (.terminalBrowser, String(localized: "Terminal Browser", comment: "Open local links in Terminal Browser.")),
                    (.defaultBrowser, String(localized: "Default Browser", comment: "Open local links in the Mac’s default browser.")),
                ])
        }
    }

    private var shortcutRow: some View {
        let binding = KeyboardShortcutCatalog.resolved(KeyboardShortcutCatalog.openTerminalBrowser, keyboard: settings.keyboard.value)
        return SettingsField(
            label: String(localized: "Keyboard shortcut", comment: "Settings label for the Open Terminal Browser shortcut"),
            hint: shortcutIssue
        ) {
            if !binding.displaySymbol.isEmpty {
                Text(binding.displaySymbol).awFont(AwFont.Mono.kbd)
            }
            ShortcutCaptureButton(
                binding: binding,
                idleTitle: String(localized: "Set Shortcut…", comment: "Button to assign the Terminal Browser shortcut")
            ) { candidate in
                if let issue = KeyboardShortcutCatalog.validationMessage(for: candidate) {
                    shortcutIssue = issue
                } else if let collision = KeyboardShortcutCatalog.collision(
                    for: candidate, assigning: binding.id, keyboard: settings.keyboard.value
                ) {
                    shortcutIssue = String(
                        localized: "That shortcut is already used by \(collision.action).",
                        comment: "Shortcut collision in Browser settings")
                } else {
                    settings.keyboard.update { $0.shortcuts[binding.id] = candidate }
                    shortcutIssue = nil
                }
            }
        }
    }

    private var installInstructions: some View {
        VStack(alignment: .leading, spacing: 10) {
            TerminalBrowserDisclosure()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    commandText
                    copyCommandButton
                }
                VStack(alignment: .leading, spacing: 8) {
                    commandText
                    copyCommandButton
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, AwSettings.fieldVerticalPadding)
    }

    private var commandText: some View {
        Text(installCommand)
            .awFont(AwFont.Mono.meta)
            .foregroundStyle(Color.awesoMux.text)
            .textSelection(.enabled)
    }

    private var copyCommandButton: some View {
        Button(String(localized: "Copy")) {
            NSPasteboard.general.clearContents()
            if NSPasteboard.general.setString(installCommand, forType: .string) {
                TerminalAccessibilityAnnouncer.announce(String(localized: "Install command copied."))
            }
        }
        .awButtonStyle(.ghost, wraps: true)
        .accessibilityLabel(String(localized: "Copy installation command"))
    }

    private var enableAction: some View {
        VStack(alignment: .leading, spacing: 10) {
            TerminalBrowserDisclosure()
            if !isSetup {
                Button(String(localized: "Enable")) { Task { await model.enable() } }
                    .awButtonStyle(.primary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, AwSettings.fieldVerticalPadding)
    }

    private var executableRow: some View {
        SettingsField(
            label: model.isPreviewingChoice ? String(localized: "Selected executable") : String(localized: "Executable")
        ) {
            VStack(alignment: .leading, spacing: 6) {
                if let path = model.path {
                    Text(path)
                        .awFont(AwFont.Mono.meta)
                        .foregroundStyle(Color.awesoMux.text)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button(
                    model.path == nil ? String(localized: "Choose Executable…") : String(localized: "Choose…")
                ) {
                    chooseExecutable()
                }
                .awButtonStyle(.ghost, wraps: true)
                .accessibilityLabel(String(localized: "Choose Terminal Browser executable"))
            }
        }
    }

    private func chooseExecutable() {
        guard let settingsWindow = window() else { return }
        let picker = NSOpenPanel()
        picker.canChooseDirectories = false
        picker.canChooseFiles = true
        picker.allowsMultipleSelection = false
        picker.resolvesAliases = false
        picker.showsHiddenFiles = true
        if let path = model.path {
            picker.directoryURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).deletingLastPathComponent()
        } else {
            picker.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        }
        picker.prompt = String(localized: "Choose")
        picker.beginSheetModal(for: settingsWindow) { response in
            let path = response == .OK ? picker.url?.path : nil
            Task { await model.chooseExecutable(path) }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .awFont(AwFont.Interface.meta)
            .foregroundStyle(Color.awesoMux.text)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 6)
    }

    private var statusLabel: String {
        switch model.status {
        case .notInstalled: String(localized: "Not Installed")
        case .detected: String(localized: "Detected")
        case .enabled: String(localized: "Enabled")
        case .disabled: String(localized: "Disabled")
        case .unavailable: String(localized: "Unavailable")
        }
    }
}

struct TerminalBrowserSetupSheet: View {
    let model: TerminalBrowserSettingsModel
    let cancel: () -> Void
    let enabled: () -> Void
    @FocusState private var cancelFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: AwSpacing.sectionGap) {
            BrowserSettingsPane(window: { NSApp.keyWindow }, isSetup: true)
                .environment(model)
            if model.canEnable, model.status != .notInstalled {
                AwDecisionFooter(
                    action: String(localized: "Enable"),
                    hint: String(localized: "Press ⌘Return to confirm. Return or Esc cancels."),
                    disabled: !model.canEdit || model.isApplying, destructive: false,
                    cancel: cancel, accept: { Task { await model.enable() } })
            } else {
                Button(String(localized: "Cancel"), role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .awButtonStyle(.ghost)
                    .focused($cancelFocused)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .onAppear { cancelFocused = true }
            }
        }
        .dialogSurface()
        .onChange(of: model.status, initial: true) { _, status in
            if status == .enabled { enabled() }
        }
    }
}

struct TerminalBrowserDisclosure: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(
                String(
                    localized:
                        "Terminal Browser is a third-party app. During setup or first launch, it can add a skill for coding agents and turn on image support in compatible editors' terminals, even if you previously turned it off. Usage reporting and crash reports are on by default."
                )
            )
            .foregroundStyle(Color.awesoMux.text)
            Link(
                String(localized: "Review Terminal Browser's installation guide"),
                destination: URL(string: "https://github.com/zenbu-labs/terminal-browser#installation")!
            )
            Link(
                String(localized: "Privacy and reporting settings"),
                destination: URL(string: "https://github.com/zenbu-labs/terminal-browser#telemetry")!
            )
        }
        .awFont(AwFont.Interface.label)
        .fixedSize(horizontal: false, vertical: true)
    }
}
