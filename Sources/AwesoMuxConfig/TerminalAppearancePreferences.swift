import Foundation

public struct TerminalAppearancePreferences: Equatable, Sendable {
    public static let systemMonospaceFont = "system-monospace"
    public static let bundledMonoFont = "Hack Nerd Font Mono"
    public static let terminalThemeCatalog = TerminalThemeCatalog.builtIn

    /// Ghostty exposes `font-family` plus three style variants. A user
    /// `~/.config/ghostty/config` setting any of `font-family-bold`,
    /// `font-family-italic`, or `font-family-bold-italic` survives our
    /// override and produces a mixed-font terminal. Reset all four so we
    /// fully own the family stack.
    private static let ghosttyFontFamilyKeys = [
        "font-family",
        "font-family-bold",
        "font-family-italic",
        "font-family-bold-italic",
    ]
    // General dim-text legibility floor for any app-owned light background, including bundled themes and light custom colors.
    private static let lightThemeFaintOpacity = "0.95"

    public static let inheritedTerminalContextKeys = [
        // awesoMux owns this identity string; never inherit a parent's value.
        "AWESOMUX",
        // Agent provenance can be inherited from the launcher; startup unsets
        // it and per-surface merges must never deliberately re-inject it.
        "CLAUDE_CODE_CHILD_SESSION",
        "MOSHI_SESSION",
        "SSH_CLIENT",
        "SSH_CONNECTION",
        "SSH_TTY",
        "STY",
        "TMUX",
        "TMUX_PANE",
        "ZELLIJ",
    ]

    public enum EffectiveTheme: Equatable, Sendable {
        case light
        case dark
    }

    public enum TerminalColorScheme: Equatable, Sendable {
        case light
        case dark
    }

    public var monoFont: String
    public var fontSize: Double
    public var terminalBackgroundMode: AppearanceConfig.TerminalBackgroundMode
    public var terminalBackgroundColor: String
    public var terminalThemeID: String?
    public var effectiveTheme: EffectiveTheme

    public static let defaultValue = TerminalAppearancePreferences(
        monoFont: AppearanceConfig.defaultValue.monoFont,
        fontSize: AppearanceConfig.defaultValue.fontSize,
        terminalBackgroundMode: AppearanceConfig.defaultValue.terminalBackgroundMode,
        terminalBackgroundColor: AppearanceConfig.defaultValue.terminalBackgroundColor,
        terminalThemeID: AppearanceConfig.defaultValue.terminalThemeID,
        effectiveTheme: .dark
    )

    public init(
        monoFont: String = AppearanceConfig.defaultValue.monoFont,
        fontSize: Double = AppearanceConfig.defaultValue.fontSize,
        terminalBackgroundMode: AppearanceConfig.TerminalBackgroundMode = AppearanceConfig.defaultValue.terminalBackgroundMode,
        terminalBackgroundColor: String = AppearanceConfig.defaultValue.terminalBackgroundColor,
        terminalThemeID: String? = AppearanceConfig.defaultValue.terminalThemeID,
        effectiveTheme: EffectiveTheme = .dark
    ) {
        self.monoFont = monoFont
        self.fontSize = fontSize
        self.terminalBackgroundMode = terminalBackgroundMode
        self.terminalBackgroundColor =
            AppearanceConfig.normalizedTerminalBackgroundColor(terminalBackgroundColor)
            ?? AppearanceConfig.defaultValue.terminalBackgroundColor
        self.terminalThemeID = terminalThemeID
        self.effectiveTheme = effectiveTheme
    }

    public init(appearance: AppearanceConfig, effectiveTheme: EffectiveTheme = .dark) {
        self.init(
            monoFont: appearance.monoFont,
            fontSize: appearance.fontSize,
            terminalBackgroundMode: appearance.terminalBackgroundMode,
            terminalBackgroundColor: appearance.terminalBackgroundColor,
            terminalThemeID: appearance.terminalThemeID,
            effectiveTheme: effectiveTheme
        )
    }

    public var ghosttyFontSize: Float {
        let safeFontSize = fontSize.isFinite ? fontSize : Self.defaultValue.fontSize
        return Float(min(max(safeFontSize, 6), 72))
    }

    public var terminalColorScheme: TerminalColorScheme {
        switch terminalIdentityTheme {
        case .light: .light
        case .dark: .dark
        }
    }

    public var terminalThemeProvider: any TerminalThemeProvider {
        Self.terminalThemeCatalog.provider(for: terminalThemeID)
    }

    /// The app's marketing version, advertised as `TERM_PROGRAM_VERSION`.
    /// Resolved once from the main bundle; nil outside a real app bundle
    /// (SwiftPM test runners, bare CLI runs).
    private static let appVersion: String? =
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String

    public var terminalSpawnEnvironment: [String: String] {
        // Process-tree tools see the `amx` daemon, but environment-based
        // detection should identify awesoMux as the terminal (ADR-0011).
        // Capability stays `TERM=xterm-ghostty` — that's the signal CLI tools
        // use for Ghostty features like terminal graphics.
        var environment = [
            "AWESOMUX": "1",
            "COLORFGBG": terminalColorFGBG,
            "COLORTERM": "truecolor",
            "TERM": "xterm-ghostty",
            "TERM_PROGRAM": "awesoMux",
        ]
        // Pair the identity with awesoMux's own version. libghostty injects
        // TERM_PROGRAM_VERSION=<ghostty version> before applying this dict
        // (vendor/ghostty src/termio/Exec.zig, env_override wins), so this key
        // must ALWAYS be set — otherwise the ghostty version sits next to the
        // awesoMux name. Outside an app bundle (SwiftPM test runners, bare CLI
        // runs) there's no version to advertise; an empty value reads as unset
        // to `[[ -n … ]]`-style probes, which beats lying with ghostty's.
        environment["TERM_PROGRAM_VERSION"] = Self.appVersion ?? ""
        return environment
    }

    public var ghosttyOverrideConfigContents: String {
        var lines = [
            "font-size = \(Self.formattedFontSize(ghosttyFontSize))"
        ]

        if let fontFamily = ghosttyFontFamily {
            // Reset all four family keys before setting our pick so any
            // style-specific families from a user `~/.config/ghostty/config`
            // don't leak through and produce a mixed-font terminal.
            // Ghostty derives bold/italic from the regular family when the
            // style-specific lists are empty, which is what we want.
            for key in Self.ghosttyFontFamilyKeys {
                lines.append("\(key) = \(Self.ghosttyQuotedString(""))")
            }
            lines.append("font-family = \(Self.ghosttyQuotedString(fontFamily))")
        }

        if let background = ghosttyBackgroundColor {
            lines.append(contentsOf: ghosttyColorConfigLines)
            if let faintOpacity = ghosttyFaintOpacity {
                lines.append("faint-opacity = \(faintOpacity)")
            }
            lines.append("background = \(background)")
        }

        return lines.joined(separator: "\n")
    }

    public var ghosttyBackgroundColor: String? {
        switch terminalBackgroundMode {
        case .ghostty:
            nil
        case .catppuccinTheme:
            terminalThemeProvider.background(for: effectiveTheme)
        case .custom:
            // Re-normalize at emit time. `terminalBackgroundColor` is a
            // public var (no `private(set)`) so post-init assignment can
            // bypass the init-time normalize. Re-running it here makes the
            // libghostty boundary self-protecting regardless of how the
            // struct gets mutated.
            AppearanceConfig.normalizedTerminalBackgroundColor(terminalBackgroundColor)
                ?? AppearanceConfig.defaultValue.terminalBackgroundColor
        }
    }

    private var ghosttyFaintOpacity: String? {
        guard ghosttyBackgroundColor != nil,
            terminalIdentityTheme == .light
        else {
            return nil
        }

        return Self.lightThemeFaintOpacity
    }

    public var diagnosticSummary: TerminalAppearanceDiagnosticSummary {
        let ownsColors = ghosttyBackgroundColor != nil
        let colors = terminalDiagnosticColors(for: terminalIdentityTheme)

        return TerminalAppearanceDiagnosticSummary(
            backgroundMode: terminalBackgroundMode.rawValue,
            effectiveTheme: effectiveTheme.logValue,
            terminalColorScheme: terminalColorScheme.logValue,
            awesoMuxOwnsColors: ownsColors,
            background: ghosttyBackgroundColor ?? "ghostty-owned",
            foreground: ownsColors ? colors.foreground : "ghostty-owned",
            palette0: ownsColors ? colors.palette0 : "ghostty-owned",
            palette15: ownsColors ? colors.palette15 : "ghostty-owned",
            faintOpacity: ghosttyFaintOpacity ?? "ghostty-default"
        )
    }

    // Background tokens only — Catppuccin's accent palette (Mauve, Peach,
    // etc.) was intentionally dropped from this list because they're accent
    // tokens, not background tokens. Picking Peach as a background gives
    // ~1.6:1 contrast against a typical Catppuccin foreground — a
    // foot-gun the picker shouldn't hand to users without a contrast
    // warning UI we don't currently have.
    public static var catppuccinBackgroundPresets: [(name: String, hex: String)] {
        CatppuccinThemeProvider.backgroundPresets
    }

    /// The font family actually handed to libghostty, or `nil` when no
    /// override is emitted (system-monospace sentinel, empty, or a value
    /// rejected at the config boundary). Public because spoken/status
    /// surfaces (the VoiceOver commit announcement) must report the applied
    /// value, not the raw stored `monoFont` — the two diverge for
    /// hand-edited configs.
    public var ghosttyFontFamily: String? {
        let trimmed = monoFont.trimmingCharacters(in: .whitespacesAndNewlines)
        // Reject ALL C0/C1 control characters, not just newlines and NUL.
        // Real font family names never contain tab, BEL, DEL, or other
        // control bytes; passing them through to libghostty's config
        // parser is unnecessary attack surface (defense in depth).
        guard !trimmed.isEmpty,
            trimmed.unicodeScalars.allSatisfy({ scalar in
                scalar.value >= 0x20
                    && scalar.value != 0x7F
                    && !(0x80...0x9F).contains(scalar.value)
            })
        else {
            return nil
        }

        // The system-monospace sentinel means "let Ghostty resolve the
        // default font family"; emit no override so the runtime falls
        // back to whatever the user (or Ghostty's own default) specifies.
        // Forcing `SF Mono` here would silently fail on installs where
        // CoreText can't resolve that family.
        if trimmed == Self.systemMonospaceFont {
            return nil
        }

        return trimmed
    }

    private var ghosttyColorConfigLines: [String] {
        Self.terminalThemeCatalog.ghosttyColorConfigLines(
            for: colorConfigThemeID,
            theme: terminalIdentityTheme
        )
    }

    private var colorConfigThemeID: String? {
        switch terminalBackgroundMode {
        case .ghostty, .catppuccinTheme:
            terminalThemeID
        case .custom:
            TerminalThemeCatalog.catppuccinID
        }
    }

    private var terminalIdentityTheme: EffectiveTheme {
        switch terminalBackgroundMode {
        case .ghostty, .catppuccinTheme:
            effectiveTheme
        case .custom:
            customBackgroundTheme
        }
    }

    private var terminalColorFGBG: String {
        switch terminalIdentityTheme {
        case .light: "0;15"
        case .dark: "15;0"
        }
    }

    private var customBackgroundTheme: EffectiveTheme {
        let background =
            AppearanceConfig.normalizedTerminalBackgroundColor(terminalBackgroundColor)
            ?? AppearanceConfig.defaultValue.terminalBackgroundColor
        return Self.isLightHex(background) ? .light : .dark
    }
}

extension TerminalAppearancePreferences {
    private struct DiagnosticColors {
        let foreground: String
        let palette0: String
        let palette15: String
    }

    private func terminalDiagnosticColors(
        for theme: EffectiveTheme
    ) -> DiagnosticColors {
        let provider = Self.terminalThemeCatalog.provider(for: colorConfigThemeID)
        let ansi16 = provider.ansi16(for: theme)
        let foreground = provider.foreground(for: theme)
        return DiagnosticColors(
            foreground: foreground,
            palette0: ansi16.indices.contains(0) ? ansi16[0] : foreground,
            palette15: ansi16.indices.contains(15) ? ansi16[15] : foreground
        )
    }

    private static func isLightHex(_ hex: String) -> Bool {
        guard let components = rgbComponents(hex) else {
            return false
        }
        // WCAG relative luminance — gamma-expand each sRGB channel before
        // applying Rec. 709 coefficients. Without the expansion a mid-gray
        // like #808080 yields ~0.502 and gets classified light, when its
        // true relative luminance is ~0.216 (dark). 0.5 threshold matches
        // the WCAG "darker than mid-gray" intuition.
        let luminance =
            0.2126 * srgbToLinear(components.red)
            + 0.7152 * srgbToLinear(components.green)
            + 0.0722 * srgbToLinear(components.blue)
        return luminance > 0.5
    }

    private static func srgbToLinear(_ channel: Double) -> Double {
        channel <= 0.04045
            ? channel / 12.92
            : pow((channel + 0.055) / 1.055, 2.4)
    }

    private struct RGBComponents {
        let red: Double
        let green: Double
        let blue: Double
    }

    private static func rgbComponents(_ hex: String) -> RGBComponents? {
        let trimmed = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard trimmed.count == 6,
            let value = UInt32(trimmed, radix: 16)
        else {
            return nil
        }

        let red = Double((value >> 16) & 0xFF) / 255
        let green = Double((value >> 8) & 0xFF) / 255
        let blue = Double(value & 0xFF) / 255
        return RGBComponents(red: red, green: green, blue: blue)
    }

    private static func formattedFontSize(_ size: Float) -> String {
        let doubleSize = Double(size)
        if doubleSize.rounded() == doubleSize {
            return "\(Int(doubleSize))"
        }

        return String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), doubleSize)
    }

    private static func ghosttyQuotedString(_ value: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(value.count)

        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"":
                escaped.append(#"\""#)
            case "\\":
                escaped.append(#"\\"#)
            default:
                escaped.unicodeScalars.append(scalar)
            }
        }

        return #""\#(escaped)""#
    }
}

private extension TerminalAppearancePreferences.EffectiveTheme {
    var logValue: String {
        switch self {
        case .light: "light"
        case .dark: "dark"
        }
    }
}

private extension TerminalAppearancePreferences.TerminalColorScheme {
    var logValue: String {
        switch self {
        case .light: "light"
        case .dark: "dark"
        }
    }
}
