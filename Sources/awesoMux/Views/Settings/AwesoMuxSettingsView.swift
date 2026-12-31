import AppKit
import AwesoMuxConfig
import DesignSystem
import SwiftUI

struct AwesoMuxSettingsView: View {
    @Environment(AppSettingsStore.self) private var appSettingsStore
    @Environment(SettingsSectionRequest.self) private var sectionRequest
    @State private var selection: SettingsSectionID = .general
    @State private var escapeMonitor = SettingsEscapeMonitor()

    var body: some View {
        SettingsShell(
            selection: $selection,
            sidebar: { sidebar },
            banner: { configBanner },
            detail: { detail }
        )
        // Escape closes the window, matching the macOS convention for a
        // settings/preferences window. `.onExitCommand` / `@Environment(\.dismiss)`
        // don't fire here because the `Settings` scene has nothing in its
        // responder chain when no control is focused, so Escape falls through to
        // the system beep. A scoped local key-down monitor catches it instead,
        // acting only on the window captured by the accessor below.
        .background(WindowAccessor { escapeMonitor.window = $0 })
        .onAppear { escapeMonitor.start() }
        .onDisappear { escapeMonitor.stop() }
        // Two paths, both required: onAppear covers "Settings was closed",
        // onChange covers "Settings already open on another section".
        //
        // The `if let` gate on `consume()` is load-bearing, not defensive
        // filler: `consume()` clears `pending` back to nil as a side effect,
        // and @Observable's generated setter notifies on every write
        // regardless of value equality, so that clear re-fires `.onChange`
        // a second time with `pending == nil`. The gate makes that second
        // firing a no-op. Assign unconditionally here and every Settings
        // open would silently reset the user's selected section back to
        // whatever `consume()` returns on the phantom second call.
        .onAppear {
            if let target = sectionRequest.consume() { selection = target }
        }
        .onChange(of: sectionRequest.pending) { _, _ in
            if let target = sectionRequest.consume() { selection = target }
        }
    }

    @ViewBuilder
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(SettingsSectionID.allCases) { section in
                SettingsSidebarItem(
                    section: section,
                    title: section.title,
                    systemImage: section.systemImage,
                    selection: $selection
                )
            }
        }
    }

    @ViewBuilder
    private var configBanner: some View {
        if selection != .advanced {
            if appSettingsStore.isDiskConfigInvalid {
                configErrorBanner(
                    String(
                        localized: "The config file on disk is invalid. Changes made here won't be saved until it's fixed.",
                        comment: "Settings warning when the config file cannot be loaded."
                    ))
            } else if selection == .browser, appSettingsStore.loadSource == .unreadableExistingFile {
                configErrorBanner(
                    String(localized: "Couldn’t read the config file. Review it in Advanced before changing Browser settings."))
            } else if case .save = appSettingsStore.latestError {
                configErrorBanner(
                    String(
                        localized: "Couldn’t save settings. Your previous settings are still in effect.",
                        comment: "Settings warning after a write failure."
                    ))
            }
        }
    }

    private func configErrorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color.awesoMux.peach)
                .accessibilityHidden(true)
            Text(message)
                .awFont(AwFont.Interface.label)
                .foregroundStyle(Color.awesoMux.text)
            Spacer()
            Button("Review in Advanced") { selection = .advanced }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: AwRadius.button)
                .fill(Color.awesoMux.surface.elevated)
        )
        .overlay {
            RoundedRectangle(cornerRadius: AwRadius.button)
                .stroke(Color.awesoMux.border, lineWidth: 0.5)
        }
        .padding([.horizontal, .top], 12)
    }

    @ViewBuilder
    private var detail: some View {
        switch selection {
        case .general:
            GeneralSettingsPane()
        case .appearance:
            AppearanceSettingsPane()
        case .terminal:
            TerminalSettingsPane()
        case .browser:
            BrowserSettingsPane(window: { escapeMonitor.window })
        case .agents:
            AgentsSettingsPane()
        case .notifications:
            NotificationSettingsPane()
        case .workspaces:
            WorkspaceSettingsPane()
        case .sourceControl:
            SourceControlSettingsPane()
        case .keys:
            KeysSettingsPane()
        case .advanced:
            AdvancedSettingsPane()
        case .diagnostics:
            DiagnosticsSettingsPane()
        }
    }
}

enum SettingsSectionID: String, CaseIterable, Identifiable, Hashable {
    case general
    case appearance
    case terminal
    case browser
    case agents
    case notifications
    case workspaces
    case sourceControl
    case keys
    case advanced
    case diagnostics

    var id: Self { self }

    var title: String {
        switch self {
        case .general: "General"
        case .appearance: "Appearance"
        case .terminal: "Terminal"
        case .browser: String(localized: "Browser")
        case .agents: "Agents"
        case .notifications: "Notifications"
        case .workspaces: "Workspaces"
        case .sourceControl: String(localized: "Source Control")
        case .keys: "Keys"
        case .advanced: "Advanced"
        case .diagnostics: "Diagnostics"
        }
    }

    var systemImage: String {
        switch self {
        case .general: "gearshape"
        case .appearance: "paintpalette"
        case .terminal: "terminal"
        case .browser: "globe"
        case .agents: "person.2"
        case .notifications: "bell"
        case .workspaces: "sidebar.left"
        case .sourceControl: "arrow.triangle.branch"
        case .keys: "keyboard"
        case .advanced: "wrench.and.screwdriver"
        case .diagnostics: "waveform.path.ecg"
        }
    }
}
