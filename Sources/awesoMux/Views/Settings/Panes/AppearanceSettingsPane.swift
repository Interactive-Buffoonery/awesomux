import AppKit
import AwesoMuxConfig
import DesignSystem
import SwiftUI

struct AppearanceSettingsPane: View {
    private static let glowStrengthSyncEpsilon = 0.001
    private static let fontSizeSyncEpsilon = 0.5
    private static let textScaleSyncEpsilon = 0.001

    @Environment(AppSettingsStore.self) var appSettingsStore
    @State var draftGlowStrength: Double = 0.65
    @State var draftFontSize: Double = 13
    @State var draftTextScale: Double = AwTextScale.defaultValue
    @State private var monoFonts: [SettingsFontFamily] = []
    @State private var uiFonts: [SettingsFontFamily] = []
    // Owned here (not inside TerminalBackgroundSettings) so resetToDefaults() can
    // cancel the debounce and resync the draft synchronously in the same call,
    // rather than signaling the child and waiting for a SwiftUI onChange pass to
    // catch up — a reactive signal isn't guaranteed to win a race against an
    // already-scheduled Task resumption (see resetToDefaults() below).
    @State var draftColorHex: String = ""
    @State var pendingColorCommit: Task<Void, Never>?

    var appearance: AppearanceConfig {
        appSettingsStore.appearance.value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSection(
                index: 1,
                title: String(localized: "Theme", comment: "Appearance settings section title"),
                subtitle: String(localized: "Mocha, Latte, or follow the system appearance.", comment: "Theme section subtitle")
            ) {
                SettingsField(label: String(localized: "Theme", comment: "Settings field label for the theme picker"), isFirst: true) {
                    SettingsThemePreview(
                        selection: appSettingsStore.appearance.binding(\.theme),
                        variant: .grid
                    )
                }

                SettingsField(
                    label: String(
                        localized: "Terminal background", comment: "Settings field label for the terminal background source picker"),
                    hint: String(
                        localized:
                            "Use Ghostty config to keep imported/user terminal themes, choose a bundled Catppuccin or Selenized theme, or choose an awesoMux color and adjust it if needed.",
                        comment: "Settings field hint for the terminal background source picker")
                ) {
                    TerminalBackgroundSettings(
                        theme: appearance.theme,
                        terminalThemeID: appSettingsStore.appearance.binding(\.terminalThemeID),
                        mode: appSettingsStore.appearance.binding(\.terminalBackgroundMode),
                        colorHex: appSettingsStore.appearance.binding(\.terminalBackgroundColor),
                        draftColorHex: $draftColorHex,
                        pendingCommit: $pendingColorCommit
                    )
                }
            }

            SettingsSection(index: 2, title: String(localized: "Accent", comment: "Appearance settings section title")) {
                SettingsField(
                    label: String(localized: "Accent color", comment: "Settings field label for the accent color swatches"),
                    hint: String(
                        localized: "Tints active sidebar rows, focus outlines, and progress affordances.",
                        comment: "Settings field hint for the accent color swatches"),
                    isFirst: true
                ) {
                    SettingsSwatchGrid(selection: accentBinding)
                }
            }

            SettingsSection(
                index: 3,
                title: String(localized: "Fonts", comment: "Appearance settings section title"),
                subtitle: String(
                    localized: "Interface font applies to app chrome; terminal typography applies to existing and new panes.",
                    comment: "Fonts section subtitle")
            ) {
                SettingsField(
                    label: String(localized: "Interface font", comment: "Settings field label for the app UI font picker"),
                    hint: String(
                        localized:
                            "Used across the sidebar, panels, and settings. Unavailable fonts fall back to the system font. Choose System (SF Pro) to restore the standard font.",
                        comment: "Settings field hint for the app UI font picker, including how to recover from a missing font"),
                    isFirst: true
                ) {
                    SettingsFontPickerMenu(
                        selection: appSettingsStore.appearance.binding(\.uiFont),
                        fieldLabel: String(localized: "Interface font", comment: "Accessibility label for the app UI font picker"),
                        systemValue: "system",
                        systemLabel: String(
                            localized: "System (SF Pro)", comment: "Font picker entry for the built-in macOS interface font"),
                        fonts: uiFonts
                    )
                }

                SettingsField(
                    label: String(localized: "Mono font", comment: "Settings field label for the terminal font picker"),
                    hint: String(
                        localized: "Used by the libghostty terminal surface.", comment: "Settings field hint for the terminal font picker")
                ) {
                    SettingsFontPickerMenu(
                        selection: appSettingsStore.appearance.binding(\.monoFont),
                        fieldLabel: String(localized: "Mono font", comment: "Accessibility label for the terminal font picker"),
                        systemValue: "system-monospace",
                        systemLabel: String(localized: "System default", comment: "Font picker entry for the built-in system font"),
                        fonts: monoFonts
                    )
                }

                SettingsField(
                    label: String(localized: "Font size", comment: "Settings field label for the terminal font size slider"),
                    hint: String(
                        localized: "Updates open terminal panes without restarting their shell.",
                        comment: "Settings field hint for the terminal font size slider")
                ) {
                    TerminalFontSizeSlider(
                        draftValue: $draftFontSize,
                        commit: commitFontSize
                    )
                }

                SettingsField(
                    label: String(localized: "Interface text size", comment: "Settings field label for the app UI text-size slider"),
                    hint: String(
                        localized:
                            "Scales sidebar, panel, and settings text. macOS has no system control for app text size, so this is awesoMux's. Doesn't affect the terminal grid.",
                        comment: "Settings field hint for the app UI text-size slider")
                ) {
                    InterfaceTextSizeSlider(
                        draftValue: $draftTextScale,
                        commit: commitTextScale
                    )
                }
            }

            SettingsSection(index: 4, title: String(localized: "Glow", comment: "Appearance settings section title")) {
                SettingsField(
                    label: String(localized: "Glow strength", comment: "Settings field label for the glow strength slider"),
                    hint: String(
                        localized: "Scales accent halos on the active sidebar rail and focus rings.",
                        comment: "Settings field hint for the glow strength slider"),
                    isFirst: true
                ) {
                    GlowSlider(
                        draftValue: $draftGlowStrength,
                        commit: commitGlowStrength
                    )
                }
            }

            SettingsSection(
                index: 5,
                title: String(localized: "CRT effect", comment: "Appearance settings section title"),
                subtitle: String(
                    localized: "Optional retro overlay on the terminal pane.",
                    comment: "CRT effect section subtitle")
            ) {
                SettingsField(
                    label: String(localized: "CRT scanlines", comment: "Settings field label for the CRT scanlines toggle"),
                    hint: String(
                        localized: "Visual-only overlay. Off by default.", comment: "Settings field hint for the CRT scanlines toggle"),
                    isFirst: true,
                    // Bare .labelsHidden() Toggle — let the field supply its name.
                    forwardsAccessibilityToControl: true
                ) {
                    Toggle("CRT scanlines", isOn: appSettingsStore.appearance.binding(\.crtScanlines))
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
            }

            sidebarSection
            SettingsSection(index: 7, title: String(localized: "Activity indicators", comment: "Appearance settings section title")) {
                SettingsField(
                    label: String(localized: "Animate activity indicators", comment: "Settings field label for the agent spinner toggle"),
                    hint: String(
                        localized: "Turn off to stop the spinning activity circles.",
                        comment: "Settings field hint for the agent spinner toggle"),
                    isFirst: true,
                    forwardsAccessibilityToControl: true
                ) {
                    Toggle("Animate activity indicators", isOn: appSettingsStore.appearance.binding(\.animateAgentSpinners))
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
            }

            SettingsSection(index: 8, title: String(localized: "Reset", comment: "Appearance settings section title")) {
                SettingsField(
                    label: String(localized: "Reset to Defaults", comment: "Settings field label for the reset-to-defaults button"),
                    hint: String(
                        localized:
                            "Resets theme, accent, fonts, text size, glow, CRT scanlines, terminal background, activity indicators, and all sidebar options to their shipped defaults. Doesn't touch settings on other panes.",
                        comment: "Settings field hint for the reset-to-defaults button"),
                    isFirst: true
                ) {
                    Button("Reset to Defaults") { resetToDefaults() }
                        .accessibilityHint(
                            "Immediately resets all appearance settings on this page to their shipped defaults. This cannot be undone.")
                }
            }
        }
        .onAppear {
            draftGlowStrength = appearance.glowStrength
            draftFontSize = appearance.fontSize
            draftTextScale = appearance.uiTextScale
            draftColorHex = appearance.terminalBackgroundColor
            monoFonts = SettingsFontFamily.installed(monospaced: true)
            uiFonts = SettingsFontFamily.installed(monospaced: false)
        }
        .onChange(of: appearance.glowStrength) { _, newValue in
            if abs(newValue - draftGlowStrength) > Self.glowStrengthSyncEpsilon {
                draftGlowStrength = newValue
            }
        }
        .onChange(of: appearance.fontSize) { _, newValue in
            if abs(newValue - draftFontSize) > Self.fontSizeSyncEpsilon {
                draftFontSize = newValue
            }
        }
        .onChange(of: appearance.uiTextScale) { _, newValue in
            if abs(newValue - draftTextScale) > Self.textScaleSyncEpsilon {
                draftTextScale = newValue
            }
        }
        .onChange(of: appearance.terminalBackgroundColor) { _, newValue in
            // External writes (file watcher, settings reload, mode-flip side effect)
            // supersede any in-flight draft. Cancel the pending debounce so the next
            // gesture starts from the canonical store value.
            if newValue != draftColorHex {
                pendingColorCommit?.cancel()
                draftColorHex = newValue
            }
        }
    }

    private var accentBinding: Binding<AwAccent> {
        Binding(
            get: { AwAccent(configAccent: appearance.accent) },
            set: { newValue in
                appSettingsStore.appearance.update { appearance in
                    appearance.accent = newValue.configAccent
                }
            }
        )
    }
}

private struct GlowSlider: View {
    @Binding var draftValue: Double
    let commit: (Double) -> Void
    @Environment(\.awAccent) private var accentResolver

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Slider(
                    value: $draftValue,
                    in: 0...1,
                    step: 0.05,
                    onEditingChanged: { editing in
                        if !editing { commit(draftValue) }
                    }
                )
                .frame(maxWidth: 320)
                .accessibilityLabel("Glow strength")
                .accessibilityValue(draftValue.formatted(.percent.precision(.fractionLength(0))))

                Text(draftValue.formatted(.percent.precision(.fractionLength(0))))
                    .awFont(AwFont.Mono.meta)
                    .foregroundStyle(Color.awesoMux.text3)
                    .monospacedDigit()
                    .accessibilityHidden(true)

                Circle()
                    .fill(Color.awesoMux.accent(accentResolver.accent))
                    .frame(width: 14, height: 14)
                    .awGlow(
                        color: Color.awesoMux.accentGlow(accentResolver.accent),
                        radius: 14
                    )
                    .awGlowStrength(draftValue)
                    .accessibilityHidden(true)
            }
        }
    }
}

extension NSColor {
    static func awesoMuxSettingsHex(_ hex: String) -> NSColor? {
        guard let normalized = AppearanceConfig.normalizedTerminalBackgroundColor(hex),
            let value = UInt32(String(normalized.dropFirst()), radix: 16)
        else { return nil }
        return NSColor(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }

    var awesoMuxSettingsHexString: String? {
        guard let rgb = usingColorSpace(.sRGB) else { return nil }
        // Clamp explicitly to [0, 1]. SwiftUI's `ColorPicker` can hand
        // back extended-sRGB component values outside that range when the
        // user picks an out-of-sRGB-gamut color (vivid P3 picks on a
        // wide-gamut display). Without the clamp, the `Int(* 255)` step
        // produces negative or >255 values that the hex formatter
        // doesn't survive, persisting garbage to TOML.
        func clampedByte(_ component: CGFloat) -> Int {
            Int((min(max(component, 0), 1) * 255).rounded())
        }
        return String(
            format: "#%02x%02x%02x",
            clampedByte(rgb.redComponent),
            clampedByte(rgb.greenComponent),
            clampedByte(rgb.blueComponent)
        )
    }
}

extension AwAccent {
    var configAccent: AppearanceConfig.Accent {
        switch self {
        case .peach: .peach
        case .mauve: .mauve
        case .sapphire: .sapphire
        case .green: .green
        }
    }
}
