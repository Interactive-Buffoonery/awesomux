import AppKit
import AwesoMuxConfig
import DesignSystem
import SwiftUI

// MARK: - Shared pieces

@MainActor
enum SetupWizardCopy {
    static var welcomeTitle: String {
        String(localized: "Welcome to awesoMux", comment: "Setup wizard heading on its first step")
    }

    static func themeBackground(store: AppSettingsStore, colorScheme: ColorScheme?) -> String {
        let appearance = store.appearance.value
        if appearance.terminalBackgroundMode == .custom { return appearance.terminalBackgroundColor }
        let effective: TerminalAppearancePreferences.EffectiveTheme =
            switch appearance.theme {
            case .light: .light
            case .dark: .dark
            case .system: colorScheme == .light ? .light : .dark
            }
        return TerminalAppearancePreferences.terminalThemeCatalog
            .provider(for: appearance.terminalThemeID)
            .background(for: effective)
    }
}

struct WizardRow<Content: View>: View {
    var isFirst = false
    @ViewBuilder var content: Content

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, isFirst ? 0 : 9)
            .padding(.bottom, 9)
            .overlay(alignment: .top) {
                if !isFirst {
                    Rectangle().fill(Color.awesoMux.border).frame(height: 0.5)
                }
            }
    }
}

struct WizardLabel: View {
    let title: String

    var body: some View {
        Text(title)
            .awFont(AwFont.Mono.meta)
            .fontWeight(.medium)
            .foregroundStyle(Color.awesoMux.text)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct WizardStatus: View {
    let label: String
    let color: Color
    let accessibilityLabel: String
    var accessibilityHint = ""

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(label)
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(Color.awesoMux.railText)
                .lineLimit(1)
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(label)
        .accessibilityHint(accessibilityHint)
    }
}

struct WizardSwitch: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            WizardLabel(title: title)
        }
        .toggleStyle(AwToggleStyle())
    }
}

struct WizardChoice<Value: Hashable> {
    let value: Value
    let label: String
    var swatch: Color?
}

/// Mono pill chips for a single choice. Callers stack them in a column when
/// a row is too narrow, so large text sizes never clip a label.
struct WizardChips<Value: Hashable>: View {
    let accessibilityLabel: String
    let options: [WizardChoice<Value>]
    @Binding var selection: Value
    var isVertical = false

    var body: some View {
        Group {
            if isVertical {
                VStack(alignment: .leading, spacing: 6) { chips }
            } else {
                HStack(spacing: 6) { chips }.fixedSize()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
    }

    private var chips: some View {
        ForEach(options, id: \.value) { option in
            let isSelected = option.value == selection
            Button {
                selection = option.value
            } label: {
                HStack(spacing: 6) {
                    if let swatch = option.swatch {
                        Circle()
                            .fill(swatch)
                            .frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                    }
                    Text(option.label)
                }
            }
            .buttonStyle(WizardChipStyle(isSelected: isSelected))
            .focusEffectDisabled()
            .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        }
    }
}

struct WizardChoiceRow<Value: Hashable>: View {
    let title: String
    var isFirst = false
    let options: [WizardChoice<Value>]
    @Binding var selection: Value

    var body: some View {
        WizardRow(isFirst: isFirst) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    label
                    chips(isVertical: false)
                }
                VStack(alignment: .leading, spacing: 8) {
                    label
                    chips(isVertical: false)
                }
                VStack(alignment: .leading, spacing: 8) {
                    label
                    chips(isVertical: true)
                }
            }
        }
    }

    /// The chip group carries the same name for VoiceOver.
    private var label: some View {
        WizardLabel(title: title).accessibilityHidden(true)
    }

    private func chips(isVertical: Bool) -> some View {
        WizardChips(accessibilityLabel: title, options: options, selection: $selection, isVertical: isVertical)
    }
}

private struct WizardChipStyle: ButtonStyle {
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        WizardChipBody(configuration: configuration, isSelected: isSelected)
    }
}

private struct WizardChipBody: View {
    let configuration: ButtonStyleConfiguration
    let isSelected: Bool

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.awAccent) private var accentResolver
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @State private var isHovered = false

    var body: some View {
        let accent = accentResolver.accent
        let shape = RoundedRectangle(cornerRadius: AwRadius.pill)
        let isActive = isEnabled && (isHovered || configuration.isPressed)
        HStack(spacing: 6) {
            configuration.label
            // Same cue as `SettingsSegmented`: selection without relying on fill.
            if isSelected, differentiateWithoutColor {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .semibold))
                    .accessibilityHidden(true)
            }
        }
        .awFont(AwFont.Mono.meta)
        .fontWeight(isSelected ? .medium : .regular)
        .foregroundStyle(isSelected || isActive ? Color.awesoMux.text : Color.awesoMux.railText)
        .lineLimit(1)
        .padding(.horizontal, 10)
        .frame(minHeight: 28)
        .background {
            if isSelected {
                shape.fill(Color.awesoMux.accentSoft(accent))
            } else if isActive {
                shape.fill(Color.awesoMux.surface.hover)
            }
        }
        .overlay {
            if isSelected {
                shape.strokeBorder(
                    Color.awesoMux.accent(accent).opacity(contrast == .increased ? 1 : 0.4),
                    lineWidth: contrast == .increased ? 2 : 1)
            } else {
                shape.strokeBorder(Color.awesoMux.border2, lineWidth: 0.5)
            }
        }
        .contentShape(shape)
        .opacity(isEnabled ? 1 : 0.4)
        .awFocusRing(isFocused, cornerRadius: AwRadius.pill, inset: -2)
        .onHover { isHovered = $0 }
    }
}

/// A mono terminal sample on the chosen background. In Ghostty-config mode
/// the user's config owns the color, so a swatch would guess wrong.
struct WizardTerminalPreview: View {
    let backgroundHex: String
    let usesGhosttyConfig: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: AwRadius.panel)
        if usesGhosttyConfig {
            // Filled, not outlined: an empty outline reads as a text field.
            Text("Your Ghostty config controls the terminal background.")
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(Color.awesoMux.railText)
                .fixedSize(horizontal: false, vertical: true)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.awesoMux.surface.chrome, in: shape)
        } else {
            let background = NSColor.awesoMuxSettingsHex(backgroundHex) ?? .black
            Text(verbatim: "you@awesomux ~/project\n❯ claude\n✓ background preview text")
                .awFont(AwFont.Mono.meta)
                .lineSpacing(2)
                .foregroundStyle(TerminalBackgroundPreviewForeground.color(for: background))
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: background), in: shape)
                .overlay { shape.strokeBorder(Color.awesoMux.border2, lineWidth: 0.5) }
                // The sample prompt is purely visual; speaking it is noise.
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Preview of terminal background")
        }
    }
}

/// Secondary mono line. `railText` because stock `text2` is 4.37:1 on the
/// Latte window, under 4.5:1.
struct WizardCaption: View {
    let text: String

    var body: some View {
        Text(text)
            .awFont(AwFont.Mono.meta)
            .foregroundStyle(Color.awesoMux.railText)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct WizardCustomBackgroundCaption: View {
    var body: some View {
        WizardCaption(
            text: String(
                localized: "Using your custom background.",
                comment: "Setup wizard note shown while a custom terminal background color is set"))
    }
}

/// Three spaced dots, like the WordPress separator block's dots style.
/// Decorative, so it is softer than text and hidden from VoiceOver.
struct WizardDotsDivider: View {
    var body: some View {
        HStack(spacing: 14) {
            ForEach(0..<3, id: \.self) { _ in
                Circle().frame(width: 4, height: 4)
            }
        }
        .foregroundStyle(Color.awesoMux.railText.opacity(0.6))
        .frame(maxWidth: .infinity)
        .accessibilityHidden(true)
    }
}

struct WizardKicker: View {
    let text: String
    @Environment(\.awAccent) private var accentResolver

    var body: some View {
        Text(text)
            .awFont(AwFont.Mono.kicker)
            .tracking(1.2)
            .textCase(.uppercase)
            // The text-safe accent: the raw Latte accent is under 4.5:1 here.
            .foregroundStyle(Color.awesoMux.accentOnChrome(accentResolver.accent))
            .accessibilityAddTraits(.isHeader)
    }
}

/// A tour beat: kicker plus body. `spoken` spells out shortcut glyphs, which
/// VoiceOver reads as ambiguous symbol names.
struct WizardBeat: View {
    let heading: String
    let visible: String
    var spoken: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            WizardKicker(text: heading)
            Text(visible)
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(Color.awesoMux.railText)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(spoken ?? visible)
        }
    }
}

// MARK: - D.A.V.E.

struct DaveMark: View {
    var isSmall = false
    @Environment(\.awAccent) private var accentResolver

    // Art, not copy, so it stays out of the string catalog. The leading
    // `\u{20}` survives whitespace trimming that would shear the head off.
    private static let art = """
        \u{20}   _
        \u{20}__(.)<   H O N K !
        (_____)
        """

    private static let smallArt = """
        \u{20}   _
        \u{20}__(.)<
        (_____)
        """

    var body: some View {
        Text(isSmall ? Self.smallArt : Self.art)
            .awFont(AwFont.Mono.body)
            .foregroundStyle(Color.awesoMux.accent(accentResolver.accent))
            .awGlow(color: Color.awesoMux.accentGlow(accentResolver.accent), radius: 6)
            .fixedSize()
            .accessibilityHidden(true)
    }
}

extension View {
    func daveMarkGap() -> some View {
        padding(.bottom, AwSpacing.sectionGap - 16)
    }
}
