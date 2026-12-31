import AppKit
import AwesoMuxConfig
import DesignSystem
import SwiftUI

extension AppearanceSettingsPane {

    var sidebarSection: some View {
        SettingsSection(
            index: 6,
            title: String(localized: "Sidebar", comment: "Appearance settings section title"),
            subtitle: String(
                localized: "Startup view, position, row density, and collapsed-rail behavior.",
                comment: "Sidebar section subtitle")
        ) {
            SettingsField(
                label: String(localized: "Default sidebar", comment: "Settings label for the sidebar view used at launch"),
                isFirst: true
            ) {
                Picker("Default sidebar", selection: appSettingsStore.appearance.binding(\.defaultSidebar)) {
                    Text("Workspaces").tag(AppearanceConfig.SidebarMode.workspaces)
                    Text("Agents").tag(AppearanceConfig.SidebarMode.agents)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("Default sidebar")
            }

            SettingsField(
                label: String(localized: "Position", comment: "Settings field label for the sidebar position picker")
            ) {
                Picker("Sidebar position", selection: appSettingsStore.appearance.binding(\.sidebarPosition)) {
                    Text("Left").tag(AppearanceConfig.SidebarPosition.left)
                    Text("Right").tag(AppearanceConfig.SidebarPosition.right)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("Sidebar position")
            }

            SettingsField(
                label: String(localized: "Compact mode", comment: "Settings field label for the sidebar compact mode toggle"),
                hint: String(
                    localized: "Tighter row spacing for users with many sessions in a single workspace.",
                    comment: "Settings field hint for the sidebar compact mode toggle"),
                // Bare .labelsHidden() Toggle — let the field supply its name.
                forwardsAccessibilityToControl: true
            ) {
                // Still GeneralConfig / `general.sidebar_compact_mode` on disk:
                // moving the control here is a UI regrouping, not a config-key
                // migration.
                Toggle("Sidebar compact mode", isOn: appSettingsStore.general.binding(\.sidebarCompactMode))
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            SettingsField(
                label: String(
                    localized: "Always show jump numbers", comment: "Settings field label for the sidebar jump numbers toggle"),
                hint: String(
                    localized:
                        "When the sidebar is collapsed, show the ⌘1–9 jump number under each workspace. Off by default — the numbers appear while you hold ⌘.",
                    comment: "Settings field hint for the sidebar jump numbers toggle"),
                // Bare .labelsHidden() Toggle — let the field supply its name.
                forwardsAccessibilityToControl: true
            ) {
                Toggle("Always show jump numbers", isOn: appSettingsStore.appearance.binding(\.alwaysShowJumpNumbers))
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            SettingsField(
                label: String(
                    localized: "Tinted workspace colors",
                    comment: "Settings field label for the tinted high-contrast workspace colors toggle"),
                hint: String(
                    localized:
                        "Only applies when macOS Increase Contrast is on: the active workspace border keeps its accent color instead of the neutral high-contrast gray. Off by default.",
                    comment: "Settings field hint for the tinted high-contrast workspace colors toggle"),
                // Bare .labelsHidden() Toggle — let the field supply its name.
                forwardsAccessibilityToControl: true
            ) {
                Toggle("Tinted workspace colors", isOn: appSettingsStore.appearance.binding(\.tintedHighContrast))
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            SettingsField(
                label: String(
                    localized: "Promote workspaces needing attention",
                    comment: "Settings field label for the sidebar needs-attention section toggle"),
                hint: String(
                    localized:
                        "Move workspaces with attention alerts, completed Codex responses, or unanswered Claude Code responses to Needs Attention at the top of the sidebar. They return to their groups after you respond or clear the alert. Off by default.",
                    comment: "Settings field hint for the sidebar needs-attention section toggle"),
                // Bare .labelsHidden() Toggle — let the field supply its name.
                forwardsAccessibilityToControl: true
            ) {
                Toggle(
                    "Promote workspaces needing attention",
                    isOn: appSettingsStore.appearance.binding(\.promoteWorkspacesNeedingInput)
                )
                .labelsHidden()
                .toggleStyle(.switch)
            }
        }
    }

    func commitFontSize(_ value: Double) {
        let safe = value.isFinite ? value : AppearanceConfig.defaultValue.fontSize
        let clamped = min(max(safe, 6), 72).rounded()
        appSettingsStore.appearance.update { appearance in
            appearance.fontSize = clamped
        }
    }

    func commitTextScale(_ value: Double) {
        let clamped = AwTextScale.clamp(value)
        appSettingsStore.appearance.update { appearance in
            appearance.uiTextScale = clamped
        }
    }

    func commitGlowStrength(_ value: Double) {
        appSettingsStore.appearance.update { appearance in
            appearance.glowStrength = value
        }
    }

    func resetToDefaults() {
        let defaults = AppearanceConfig.defaultValue
        persistDefaults(defaults)
        // Read back from the store rather than the `defaults` constant above:
        // `AppearanceStore.update` only commits when the disk write succeeds
        // (SectionStores.swift `attemptPersist`) — on a save failure `appearance`
        // stays at its pre-reset value, and every draft below must reflect that
        // reality instead of asserting a reset that didn't actually land.
        draftGlowStrength = appearance.glowStrength
        draftFontSize = appearance.fontSize
        draftTextScale = appearance.uiTextScale
        // Cancel and resync directly rather than through a reactive signal: this
        // runs synchronously in the same call, so there's no window for the
        // debounced ColorPicker commit in TerminalBackgroundSettings.schedulePersist
        // to win a race against a SwiftUI onChange dispatch.
        pendingColorCommit?.cancel()
        draftColorHex = appearance.terminalBackgroundColor
        // Only announce success if the fields we just tried to reset actually landed.
        // `attemptPersist` writes the whole candidate config atomically — if it failed,
        // none of the fields above changed — so this check is equivalent to checking
        // the persist's own success, without `AppearanceStore.update` needing to expose
        // one. Skipping the announcement on failure matters here specifically: telling
        // VoiceOver "reset to defaults" when the disk write silently failed is worse
        // than saying nothing, since sighted users at least see the sliders not move.
        let didReset =
            appearance.theme == defaults.theme
            && appearance.accent == defaults.accent
            && appearance.uiFont == defaults.uiFont
            && appearance.monoFont == defaults.monoFont
            && appearance.fontSize == defaults.fontSize
            && appearance.uiTextScale == defaults.uiTextScale
            && appearance.glowStrength == defaults.glowStrength
            && appearance.terminalThemeID == defaults.terminalThemeID
            && appearance.terminalBackgroundMode == defaults.terminalBackgroundMode
            && appearance.terminalBackgroundColor == defaults.terminalBackgroundColor
            && appearance.alwaysShowJumpNumbers == defaults.alwaysShowJumpNumbers
            && appearance.tintedHighContrast == defaults.tintedHighContrast
            && appearance.promoteWorkspacesNeedingInput == defaults.promoteWorkspacesNeedingInput
            && appearance.defaultSidebar == defaults.defaultSidebar
            && appearance.sidebarPosition == defaults.sidebarPosition
            && appearance.crtScanlines == defaults.crtScanlines
            && appSettingsStore.general.value.sidebarCompactMode
                == GeneralConfig.defaultValue.sidebarCompactMode
        if didReset {
            NSAccessibility.post(
                element: NSApplication.shared,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: String(
                        localized: "Appearance settings reset to defaults.",
                        comment: "VoiceOver announcement after resetting the Appearance settings pane"),
                    .priority: NSAccessibilityPriorityLevel.medium.rawValue,
                ]
            )
        }
    }

    private func persistDefaults(_ defaults: AppearanceConfig) {
        appSettingsStore.appearance.update { appearance in
            // Field-by-field, not a whole-struct replace: `cursorGlow` is a real
            // AppearanceConfig field but its control lives on
            // TerminalSettingsPane, not here. A user clicking "Reset to
            // Defaults" on the Appearance pane shouldn't see settings silently
            // change on a pane they're not looking at.
            appearance.theme = defaults.theme
            appearance.accent = defaults.accent
            appearance.uiFont = defaults.uiFont
            appearance.monoFont = defaults.monoFont
            appearance.fontSize = defaults.fontSize
            appearance.uiTextScale = defaults.uiTextScale
            appearance.glowStrength = defaults.glowStrength
            appearance.animateAgentSpinners = defaults.animateAgentSpinners
            appearance.terminalThemeID = defaults.terminalThemeID
            appearance.terminalBackgroundMode = defaults.terminalBackgroundMode
            appearance.terminalBackgroundColor = defaults.terminalBackgroundColor
            appearance.alwaysShowJumpNumbers = defaults.alwaysShowJumpNumbers
            appearance.tintedHighContrast = defaults.tintedHighContrast
            appearance.promoteWorkspacesNeedingInput = defaults.promoteWorkspacesNeedingInput
            appearance.defaultSidebar = defaults.defaultSidebar
            appearance.sidebarPosition = defaults.sidebarPosition
            appearance.crtScanlines = defaults.crtScanlines
        }
        // Sidebar compact mode persists via GeneralConfig, but its control
        // lives on THIS pane — the reset button covers what the user can see
        // here, so the storage split must not leak into behavior. Separate
        // store, separate (still persist-gated) write.
        appSettingsStore.general.update { general in
            general.sidebarCompactMode = GeneralConfig.defaultValue.sidebarCompactMode
        }
    }
}

struct TerminalFontSizeSlider: View {
    @Binding var draftValue: Double
    let commit: (Double) -> Void

    // UI floor is intentionally narrower than the runtime clamp in
    // `TerminalAppearancePreferences.ghosttyFontSize` (6...72). Sub-8pt is
    // practically unreadable in a terminal; >32pt belongs in a hand-edited
    // TOML, not a slider. Hand-edited values outside the slider range
    // survive disk round-trip but get snapped on first slider touch.
    private let range: ClosedRange<Double> = 8...32

    private var roundedValue: Int { Int(draftValue.rounded()) }

    var body: some View {
        HStack(spacing: 12) {
            Slider(
                value: $draftValue,
                in: range,
                step: 1,
                onEditingChanged: { editing in
                    if !editing { commit(draftValue) }
                }
            )
            .frame(maxWidth: 260)
            .accessibilityLabel("Terminal font size")
            .accessibilityValue(LocalizedPluralStrings.settingsFontSizePoints(count: roundedValue))
            .accessibilityHint("Updates open terminal panes without restarting their shell.")

            Text("\(roundedValue) pt")
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(Color.awesoMux.text3)
                .monospacedDigit()
                .accessibilityHidden(true)
        }
    }
}

struct InterfaceTextSizeSlider: View {
    @Binding var draftValue: Double
    let commit: (Double) -> Void

    private var percentText: String {
        draftValue.formatted(.percent.precision(.fractionLength(0)))
    }

    var body: some View {
        HStack(spacing: 12) {
            Slider(
                value: $draftValue,
                in: AwTextScale.range,
                step: 0.05,
                onEditingChanged: { editing in
                    if !editing { commit(draftValue) }
                }
            )
            .frame(maxWidth: 260)
            .accessibilityLabel(String(localized: "Interface text size", comment: "Accessibility label for the app UI text-size slider"))
            .accessibilityValue(percentText)
            .accessibilityHint(
                String(localized: "Scales sidebar, panel, and settings text.", comment: "Accessibility hint for the UI text-size slider"))

            Text(percentText)
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(Color.awesoMux.text3)
                .monospacedDigit()
                .accessibilityHidden(true)
        }
    }
}
