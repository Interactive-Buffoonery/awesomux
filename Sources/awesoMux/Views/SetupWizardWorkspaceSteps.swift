import AppKit
import AwesoMuxConfig
import DesignSystem
import SwiftUI

// MARK: - Steps

struct SetupWizardWelcomeStep: View {
    let store: AppSettingsStore

    @Environment(\.colorScheme) private var colorScheme

    private var mode: AppearanceConfig.TerminalBackgroundMode {
        store.appearance.value.terminalBackgroundMode
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            DaveMark().daveMarkGap()
            WizardKicker(text: SetupWizardCopy.welcomeTitle)
            VStack(alignment: .leading, spacing: 8) {
                WizardLabel(
                    title: String(
                        localized: "Terminal background",
                        comment: "Setup wizard label for the terminal background choice")
                )
                // The chip group carries the same name.
                .accessibilityHidden(true)
                ViewThatFits(in: .horizontal) {
                    backgroundChips(isVertical: false)
                    backgroundChips(isVertical: true)
                }
                if mode == .custom { WizardCustomBackgroundCaption() }
                WizardTerminalPreview(
                    backgroundHex: SetupWizardCopy.themeBackground(store: store, colorScheme: colorScheme),
                    usesGhosttyConfig: mode == .ghostty)
            }
        }
    }

    /// A custom background matches neither option, so neither shows selected
    /// until the user picks one.
    private func backgroundChips(isVertical: Bool) -> some View {
        WizardChips(
            accessibilityLabel: String(
                localized: "Terminal background",
                comment: "Setup wizard label for the terminal background choice"),
            options: [
                .init(
                    value: .ghostty,
                    label: String(
                        localized: "Keep my Ghostty background",
                        comment: "Setup wizard option that keeps the Ghostty config's terminal background")),
                .init(
                    value: .catppuccinTheme,
                    label: String(
                        localized: "Use an awesoMux theme",
                        comment: "Setup wizard option that uses an awesoMux terminal theme")),
            ],
            selection: store.appearance.binding(\.terminalBackgroundMode),
            isVertical: isVertical)
    }
}

struct SetupWizardAppearanceStep: View {
    let store: AppSettingsStore
    let hasGhosttyConfig: Bool
    let offersInitialTerminalTheme: Bool

    @Environment(\.colorScheme) private var colorScheme

    private var appearance: AppearanceConfig { store.appearance.value }

    private var usesGhosttyBackground: Bool {
        appearance.terminalBackgroundMode == .ghostty && !offersInitialTerminalTheme
    }

    private var showsTerminalTheme: Bool {
        !hasGhosttyConfig || appearance.terminalBackgroundMode != .ghostty
    }

    private var accent: Binding<AwAccent> {
        Binding(
            get: { AwAccent(configAccent: appearance.accent) },
            set: { newValue in store.appearance.update { $0.accent = newValue.configAccent } }
        )
    }

    private var terminalTheme: Binding<String> {
        Binding(
            get: {
                guard appearance.terminalBackgroundMode != .custom, !usesGhosttyBackground else { return "" }
                let normalized = appearance.terminalThemeID?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                return normalized == TerminalThemeCatalog.selenizedID
                    ? TerminalThemeCatalog.selenizedID
                    : TerminalThemeCatalog.catppuccinID
            },
            set: { selectedID in
                store.appearance.update {
                    $0.terminalThemeID = selectedID == TerminalThemeCatalog.catppuccinID ? nil : selectedID
                    $0.terminalBackgroundMode = .catppuccinTheme
                }
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Without a Ghostty config there is no welcome step, so this one
            // opens the wizard and carries its header.
            if hasGhosttyConfig {
                WizardKicker(
                    text: String(localized: "Appearance", comment: "Setup wizard heading for the appearance step"))
            } else {
                DaveMark().daveMarkGap()
                WizardKicker(text: SetupWizardCopy.welcomeTitle)
            }

            VStack(alignment: .leading, spacing: 0) {
                WizardChoiceRow(
                    title: String(localized: "Theme", comment: "Setup wizard label for the app theme"), isFirst: true,
                    options: AppearanceConfig.Theme.cardDisplayOrder.map { .init(value: $0, label: $0.displayName) },
                    selection: store.appearance.binding(\.theme))
                WizardChoiceRow(
                    title: String(localized: "Accent", comment: "Setup wizard label for the accent color"),
                    options: AwAccent.allCases.map {
                        .init(value: $0, label: $0.displayName, swatch: Color.awesoMux.accent($0))
                    },
                    selection: accent)
                if showsTerminalTheme {
                    WizardChoiceRow(
                        title: String(localized: "Terminal theme", comment: "Label for the terminal color theme picker"),
                        options: [
                            .init(
                                value: TerminalThemeCatalog.catppuccinID,
                                label: String(
                                    localized: "Catppuccin", comment: "Name of the Catppuccin terminal color theme")),
                            .init(
                                value: TerminalThemeCatalog.selenizedID,
                                label: String(
                                    localized: "Selenized", comment: "Name of the Selenized terminal color theme")),
                        ],
                        selection: terminalTheme)
                }
                WizardRow {
                    VStack(alignment: .leading, spacing: 8) {
                        if appearance.terminalBackgroundMode == .custom { WizardCustomBackgroundCaption() }
                        WizardTerminalPreview(
                            backgroundHex: SetupWizardCopy.themeBackground(store: store, colorScheme: colorScheme),
                            usesGhosttyConfig: usesGhosttyBackground)
                    }
                }
            }
        }
    }
}

struct SetupWizardSidebarStep: View {
    let store: AppSettingsStore

    private var newWorkspace: KeyBinding {
        KeyboardShortcutCatalog.resolved(KeyboardShortcutCatalog.newWorkspace, keyboard: store.keyboard.value)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            WizardBeat(
                heading: String(localized: "workspaces, not tabs", comment: "Welcome tour heading for the workspaces beat"),
                visible: String(
                    localized:
                        "Start with a workspace — a shell with its own name in the sidebar. Press \(newWorkspace.displaySymbol) to make one. Use it like any terminal. No agent required.",
                    comment:
                        "Welcome tour beat one. Argument is the New Workspace keyboard shortcut as symbols, e.g. ⌘N."),
                spoken: String(
                    localized:
                        "Start with a workspace — a shell with its own name in the sidebar. Press \(newWorkspace.spokenForm) to make one. Use it like any terminal. No agent required.",
                    comment:
                        "Spoken form of beat one. Argument is the New Workspace shortcut spelled out, e.g. Command N."))

            WizardBeat(
                heading: String(localized: "the sidebar", comment: "Welcome tour heading for the sidebar beat"),
                visible: String(
                    localized:
                        "Drag workspaces into groups to keep a project together. Split a workspace for terminals side by side — its panes still share one sidebar row. Go wild!",
                    comment: "Welcome tour beat two, explaining the sidebar and panes."))

            VStack(alignment: .leading, spacing: 0) {
                WizardChoiceRow(
                    title: String(localized: "Position", comment: "Setup wizard label for the sidebar position"),
                    isFirst: true,
                    options: [
                        .init(value: .left, label: String(localized: "Left", comment: "Sidebar position option")),
                        .init(value: .right, label: String(localized: "Right", comment: "Sidebar position option")),
                    ],
                    selection: store.appearance.binding(\.sidebarPosition))
                WizardChoiceRow(
                    title: String(localized: "Open on", comment: "Setup wizard label for the sidebar shown at launch"),
                    options: [
                        .init(
                            value: AppearanceConfig.SidebarMode.workspaces,
                            label: String(localized: "Workspaces", comment: "Sidebar mode option")),
                        .init(
                            value: AppearanceConfig.SidebarMode.agents,
                            label: String(localized: "Agents", comment: "Sidebar mode option")),
                    ],
                    selection: store.appearance.binding(\.defaultSidebar))
                WizardRow {
                    WizardSwitch(
                        title: String(
                            localized: "Compact rows", comment: "Setup wizard switch for sidebar compact mode"),
                        isOn: store.general.binding(\.sidebarCompactMode))
                }
                WizardRow {
                    WizardSwitch(
                        title: String(
                            localized: "Move workspaces that need you to the top",
                            comment: "Setup wizard switch that promotes workspaces needing input in the sidebar"),
                        isOn: store.appearance.binding(\.promoteWorkspacesNeedingInput))
                }
            }
        }
    }
}
