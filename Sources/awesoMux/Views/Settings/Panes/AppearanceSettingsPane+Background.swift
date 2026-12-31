import AppKit
import AwesoMuxConfig
import DesignSystem
import SwiftUI

struct TerminalBackgroundSettings: View {
    // Matches the TerminalAppearanceSync apply-path debounce. ColorPicker
    // has no `onEditingChanged`, so we can't mirror the slider commit
    // pattern — but a 75ms trailing debounce coalesces a drag (30-60Hz
    // value updates) into a single AppSettingsStore write. Without this,
    // every drag tick fires AppearanceStore.update → attemptPersist →
    // ConfigFileStore.save → atomic disk write.
    private static let persistDebounceMilliseconds: UInt64 = 75

    let theme: AppearanceConfig.Theme
    @Binding var terminalThemeID: String?
    @Binding var mode: AppearanceConfig.TerminalBackgroundMode
    @Binding var colorHex: String
    // Draft + debounce Task are owned by AppearanceSettingsPane (not local @State
    // here) so its resetToDefaults() can cancel the debounce and resync the draft
    // synchronously — see resetToDefaults() for why. The draft updates live
    // during a ColorPicker drag without committing every intermediate tick, and
    // commits to `colorHex` on a trailing debounce; preset clicks commit
    // immediately because they ARE the commit gesture, not a continuous drag.
    @Binding var draftColorHex: String
    @Binding var pendingCommit: Task<Void, Never>?

    @Environment(\.colorScheme) private var colorScheme

    private var effectiveCustomHex: String {
        draftColorHex.isEmpty ? colorHex : draftColorHex
    }

    private var previewHex: String {
        switch mode {
        case .ghostty, .catppuccinTheme:
            TerminalAppearancePreferences.terminalThemeCatalog
                .provider(for: terminalThemeID)
                .background(for: effectiveTheme)
        case .custom:
            effectiveCustomHex
        }
    }

    private var effectiveTheme: TerminalAppearancePreferences.EffectiveTheme {
        switch theme {
        case .light:
            .light
        case .dark:
            .dark
        case .system:
            colorScheme == .light ? .light : .dark
        }
    }

    private var namedThemeSelection: Binding<String> {
        Binding(
            get: {
                // Match the catalog's own trim/lowercase normalization (see
                // `TerminalThemeCatalog.normalizedID`) so a hand-edited TOML
                // value like " SELENIZED " — which the catalog already
                // resolves to Selenized at runtime — shows as Selenized here
                // too, instead of silently displaying Catppuccin.
                let normalized = terminalThemeID?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                return normalized == TerminalThemeCatalog.selenizedID
                    ? TerminalThemeCatalog.selenizedID
                    : TerminalThemeCatalog.catppuccinID
            },
            set: { selectedID in
                terminalThemeID =
                    selectedID == TerminalThemeCatalog.catppuccinID
                    ? nil
                    : selectedID
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Terminal background", selection: $mode) {
                Text("Ghostty").tag(AppearanceConfig.TerminalBackgroundMode.ghostty)
                Text("Theme").tag(AppearanceConfig.TerminalBackgroundMode.catppuccinTheme)
                Text("awesoMux").tag(AppearanceConfig.TerminalBackgroundMode.custom)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("Terminal background source")
            .frame(maxWidth: .infinity, alignment: .leading)
            // Extra breathing room below the mode picker so it reads as a
            // distinct control above the preview/preset content, not crowded
            // against it. The VStack's 10pt is too tight for this break.
            .padding(.bottom, 4)

            if mode == .catppuccinTheme {
                LabeledContent("Terminal theme") {
                    AppDropdownPicker(
                        title: String(localized: "Terminal theme", comment: "Label for the terminal color theme picker"),
                        selection: namedThemeSelection,
                        options: [
                            (
                                TerminalThemeCatalog.catppuccinID,
                                String(localized: "Catppuccin", comment: "Name of the Catppuccin terminal color theme")
                            ),
                            (
                                TerminalThemeCatalog.selenizedID,
                                String(localized: "Selenized", comment: "Name of the Selenized terminal color theme")
                            ),
                        ]
                    )
                    .frame(maxWidth: 280, alignment: .leading)
                    .accessibilityLabel("Terminal theme")
                }
            }

            if mode == .custom {
                Text("Start with a Catppuccin preset, then adjust the color if needed.")
                    .awFont(AwFont.Interface.meta)
                    .foregroundStyle(Color.awesoMux.text3)

                TerminalBackgroundPresetGrid(selection: presetSelectionBinding)

                ColorPicker("Adjust background", selection: customColorBinding, supportsOpacity: false)
                    .frame(maxWidth: 280)
            }

            TerminalBackgroundPreview(backgroundHex: previewHex, usesGhosttyConfig: mode == .ghostty)
        }
    }

    private var presetSelectionBinding: Binding<String> {
        // Preset clicks ARE commit gestures, not drag samples — write
        // straight through and update the draft so the live preview
        // stays in sync.
        Binding(
            get: { effectiveCustomHex },
            set: { newValue in
                pendingCommit?.cancel()
                draftColorHex = newValue
                colorHex = newValue
            }
        )
    }

    private var customColorBinding: Binding<Color> {
        // On the read side, fall back to the Catppuccin default base color
        // (not `.black`) so a transient invalid `colorHex` doesn't make the
        // ColorPicker show pure black — the user would then think they've
        // already lost their picked color and re-pick from black.
        let defaultBase =
            NSColor.awesoMuxSettingsHex(
                AppearanceConfig.defaultValue.terminalBackgroundColor
            ) ?? .black
        return Binding(
            get: { Color(nsColor: NSColor.awesoMuxSettingsHex(effectiveCustomHex) ?? defaultBase) },
            set: { color in
                // Pin to sRGB explicitly. Without this, a wide-gamut
                // ColorPicker pick can return component values outside
                // 0...1, which the hex formatter doesn't survive.
                let nsColor = NSColor(color).usingColorSpace(.sRGB) ?? defaultBase
                guard let hex = nsColor.awesoMuxSettingsHexString else { return }
                draftColorHex = hex
                schedulePersist(hex)
            }
        )
    }

    private func schedulePersist(_ hex: String) {
        pendingCommit?.cancel()
        pendingCommit = Task { @MainActor in
            try? await ContinuousClock().sleep(for: .milliseconds(Self.persistDebounceMilliseconds))
            if Task.isCancelled { return }
            if colorHex != hex {
                colorHex = hex
            }
        }
    }
}

private struct TerminalBackgroundPresetGrid: View {
    @Binding var selection: String

    private let columns: [GridItem] = [
        GridItem(.adaptive(minimum: 34, maximum: 44), spacing: 10, alignment: .leading)
    ]

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
            ForEach(TerminalAppearancePreferences.catppuccinBackgroundPresets, id: \.hex) { preset in
                let selected = selection.caseInsensitiveCompare(preset.hex) == .orderedSame
                Button {
                    selection = preset.hex
                } label: {
                    ZStack {
                        Circle()
                            .fill(Color(nsColor: NSColor.awesoMuxSettingsHex(preset.hex) ?? .black))
                            .frame(width: 24, height: 24)
                        if selected {
                            Circle().stroke(Color.awesoMux.text, lineWidth: 2).frame(width: 30, height: 30)
                        }
                    }
                    // Hit area is larger than the painted swatch so the
                    // 24pt visual circle still meets reasonable target-size
                    // affordance for motor-impaired and tremor users.
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("\(preset.name) \(preset.hex)")
                .accessibilityLabel(preset.name)
                .accessibilityValue(preset.hex)
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            }
        }
        .frame(maxWidth: 420, alignment: .leading)
    }
}

/// Foreground choice for the terminal-background preview swatch.
///
/// Extracted from the view purely so it can be tested: the preview exists to
/// demonstrate readability, so picking the *less* readable foreground defeats
/// the feature silently — nothing crashes, the swatch just lies.
enum TerminalBackgroundPreviewForeground {
    static func color(for background: NSColor) -> Color {
        // Deliberately opaque. `backgroundIsDark` compares *opaque* black and
        // white, so any alpha here would decide on one colour and render
        // another — at #757575 the softened pair inverts the winner (white
        // 3.99:1 vs black 4.08:1 once composited, against 4.61/4.56 opaque).
        // Terminal text renders opaque anyway, so a softened preview would
        // under-represent the readability it exists to demonstrate. If soft
        // text is ever wanted here, the choice must move to comparing the
        // composited candidates.
        Color.awesoMux.backgroundIsDark(Color(nsColor: background)) ? .white : .black
    }
}

struct TerminalBackgroundPreview: View {
    let backgroundHex: String
    let usesGhosttyConfig: Bool

    var body: some View {
        if usesGhosttyConfig {
            // In Ghostty-config mode awesoMux doesn't emit a background
            // override — the user's `~/.config/ghostty/config` controls
            // the actual color. Drawing a colored swatch here would lie
            // (we'd show Catppuccin Mocha while their Ghostty config may
            // be Solarized, Gruvbox, anything). The resolved libghostty
            // background is unavailable here, so show a neutral badge.
            HStack(spacing: 10) {
                Image(systemName: "terminal")
                    .foregroundStyle(Color.awesoMux.text2)
                    .accessibilityHidden(true)
                Text("Your Ghostty config controls the terminal background.")
                    .awFont(AwFont.Interface.meta)
                    .foregroundStyle(Color.awesoMux.text2)
            }
            .padding(12)
            .frame(maxWidth: 420, alignment: .leading)
            .background(Color.awesoMux.surface.elevated, in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.awesoMux.border2)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Terminal background is controlled by your Ghostty configuration.")
        } else {
            VStack(alignment: .leading, spacing: 5) {
                Text("awesoMux color preview")
                    .foregroundStyle(Color.awesoMux.text3)
                Text("\(Self.currentUserName)@awesoMux ~/project\n❯ codex --model gpt-5.5\n✓ background preview text")
                    .awFont(AwFont.Mono.body)
                    .foregroundStyle(foregroundColor)
                    .padding(12)
                    .frame(maxWidth: 420, alignment: .leading)
                    .background(backgroundColor, in: RoundedRectangle(cornerRadius: 10))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Color.awesoMux.border2)
                    }
                    // The sample prompt is purely visual — speaking it
                    // aloud is noise for screen-reader users mid-form.
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Preview of terminal background")
            }
        }
    }

    private var backgroundColor: Color {
        Color(nsColor: backgroundNSColor)
    }

    private var backgroundNSColor: NSColor {
        NSColor.awesoMuxSettingsHex(backgroundHex) ?? .black
    }

    // Derive foreground from background luminance instead of hardcoding
    // white — Latte presets (#eff1f5 etc.) are near-white, and white-on-
    // near-white text fails WCAG by a country mile and makes the preview
    // illegible at exactly the moment its job is to show readability.
    private var foregroundColor: Color {
        TerminalBackgroundPreviewForeground.color(for: backgroundNSColor)
    }

    private static var currentUserName: String {
        let name = NSUserName()
        return name.isEmpty ? "you" : name
    }
}
