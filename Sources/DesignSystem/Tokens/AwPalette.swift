import AppKit
import SwiftUI

struct AwColorVariants: Sendable {
    let mocha: String
    let latte: String
    let mochaHC: String
    let latteHC: String
}

/// Workspace tint accents. One identity resolves to both the bright
/// fill (`Color.awesoMux.tint`) and the contrast-tuned border (`Color.awesoMux.tintBorder`),
/// so the dot, rail, glow, and border can never drift to different hues.
public enum AwTintAccent: Sendable, CaseIterable, Hashable {
    case mauve, peach, green, teal, blue, pink, yellow, red, gray, sky, lavender, coral, silver

    var paletteKey: KeyPath<AwPalette, String> {
        switch self {
        case .mauve: \.mauve
        case .peach: \.peach
        case .green: \.green
        case .teal: \.teal
        case .blue: \.blue
        case .pink: \.pink
        case .yellow: \.yellow
        case .red: \.red
        case .gray: \.subtext0
        case .sky: \.sky
        case .lavender: \.lavender
        case .coral: \.coral
        case .silver: \.silver
        }
    }

    /// Darkened Latte border variant, derived to clear ≥3.25:1 against
    /// `surface0` and ≥4.1:1 against `mantle`. Mocha needs no variant — see
    /// `AwColors.tintBorder(_:)`.
    var latteBorderHex: String {
        switch self {
        case .mauve: "#8839ef"
        case .peach: "#c14701"
        case .green: "#327e22"
        case .teal: "#137b81"
        case .blue: "#084fbd"
        case .pink: "#c91f9c"
        case .yellow: "#835100"
        case .red: "#b00030"
        case .gray: "#5c5f77"
        case .sky: "#0376a4"
        case .lavender: "#405cfc"
        case .coral: "#b83e26"
        case .silver: "#66697f"
        }
    }

    var latteSidebarTextHex: String {
        switch self {
        case .mauve: "#7e35de"
        case .peach: "#aa3e01"
        case .green: "#2c701e"
        case .teal: "#116c72"
        case .pink: "#b11b89"
        case .sky: "#036992"
        case .lavender: "#3851de"
        case .coral: "#ad3a24"
        case .silver: "#5e6175"
        case .blue, .yellow, .red, .gray: latteBorderHex
        }
    }

    var paneTitleBandHex: AwColorVariants {
        switch self {
        case .mauve: AwColorVariants(mocha: "#3f3753", latte: "#d1c2ef", mochaHC: "#433d55", latteHC: "#ccbde8")
        case .peach: AwColorVariants(mocha: "#4a3a3b", latte: "#ebccbd", mochaHC: "#4b3f41", latteHC: "#d6c3bc")
        case .green: AwColorVariants(mocha: "#374540", latte: "#c1d9c4", mochaHC: "#3d4946", latteHC: "#bcccc1")
        case .teal: AwColorVariants(mocha: "#33444c", latte: "#b8d6dc", mochaHC: "#394850", latteHC: "#b3cdcf")
        case .blue: AwColorVariants(mocha: "#313a54", latte: "#baccf0", mochaHC: "#3b4055", latteHC: "#b5c7e4")
        case .pink: AwColorVariants(mocha: "#493d50", latte: "#e7d0e7", mochaHC: "#4b4252", latteHC: "#d5c0d7")
        case .yellow: AwColorVariants(mocha: "#4a4443", latte: "#e4d5c1", mochaHC: "#4b4848", latteHC: "#d0c8ba")
        case .red: AwColorVariants(mocha: "#483142", latte: "#e2b9c7", mochaHC: "#4b3a48", latteHC: "#dab6c5")
        case .gray: AwColorVariants(mocha: "#373949", latte: "#cbced8", mochaHC: "#464755", latteHC: "#babcc5")
        case .sky: AwColorVariants(mocha: "#314351", latte: "#b4daed", mochaHC: "#394755", latteHC: "#b3c9df")
        case .lavender: AwColorVariants(mocha: "#3a3d55", latte: "#ccd3f2", mochaHC: "#404255", latteHC: "#bfc7e2")
        case .coral: AwColorVariants(mocha: "#48383f", latte: "#e6cbcb", mochaHC: "#4b3e46", latteHC: "#d8c2c1")
        case .silver: AwColorVariants(mocha: "#444451", latte: "#d6d9e1", mochaHC: "#494a54", latteHC: "#c4c7d2")
        }
    }
}

struct AwPalette: Sendable {
    let pink: String
    let mauve: String
    let red: String
    let peach: String
    let yellow: String
    let green: String
    let teal: String
    let sky: String
    let sapphire: String
    let blue: String
    let lavender: String
    let coral: String
    let silver: String
    let text: String
    let subtext1: String
    let subtext0: String
    let overlay2: String
    let overlay1: String
    let overlay0: String
    let surface2: String
    let surface1: String
    let surface0: String
    let base: String
    let mantle: String
    let crust: String
}

extension NSColor {
    /// Keyed on a struct, not a joined string, so cache hits allocate
    /// nothing. Components are lowercased before keying so differently-cased
    /// but visually identical hexes share an entry.
    private struct AwDynamicKey: Hashable {
        let mocha: String
        let latte: String
        let mochaHC: String
        let latteHC: String
    }

    /// Every access must hold `awDynamicCacheLock`. Unbounded by type but
    /// bounded in practice: all callers pass palette-table literals or hexes
    /// from finite enums. A future call site feeding a computed hex (e.g. a
    /// user-customizable accent) would silently grow the cache.
    ///
    /// The dictionary — not `NSColor(name:)` — is what gives identity
    /// stability (`===` across calls, stable `Color(nsColor:)` identity for
    /// SwiftUI). The `name:` exists only for debug dumps.
    private static let awDynamicCacheLock = NSLock()
    nonisolated(unsafe) private static var awDynamicCache: [AwDynamicKey: NSColor] = [:]

    static func awDynamic(mocha: String, latte: String) -> NSColor {
        awDynamic(mocha: mocha, latte: latte, mochaHC: mocha, latteHC: latte)
    }

    static func awDynamic(
        mocha: String,
        latte: String,
        mochaHC: String,
        latteHC: String
    ) -> NSColor {
        let key = AwDynamicKey(
            mocha: mocha.lowercased(),
            latte: latte.lowercased(),
            mochaHC: mochaHC.lowercased(),
            latteHC: latteHC.lowercased()
        )

        awDynamicCacheLock.lock()
        defer { awDynamicCacheLock.unlock() }
        if let cached = awDynamicCache[key] {
            return cached
        }

        // Built from `key`'s lowercased components (deterministic regardless
        // of caller casing); components never contain "-", so the joined
        // name can't collide across tuples.
        let name = "awDynamic-\(key.mocha)-\(key.latte)-\(key.mochaHC)-\(key.latteHC)"

        // The lock is held across NSColor construction and `NSLock` is not
        // reentrant — the dynamicProvider closure must never touch the cache
        // or the lock. If a future deadlock traces back here, re-examine the
        // assumption that AppKit's name-registration path doesn't call back
        // into application code.
        let color = NSColor(name: name) { appearance in
            let match = appearance.bestMatch(from: [
                .accessibilityHighContrastAqua,
                .accessibilityHighContrastDarkAqua,
                .aqua,
                .darkAqua,
            ])
            let hex = awDynamicHex(
                for: match,
                mocha: mocha,
                latte: latte,
                mochaHC: mochaHC,
                latteHC: latteHC
            )
            return NSColor.awHex(hex)
        }
        awDynamicCache[key] = color
        return color
    }

    static func awDynamicHex(
        for match: NSAppearance.Name?,
        mocha: String,
        latte: String,
        mochaHC: String,
        latteHC: String
    ) -> String {
        switch match {
        case .accessibilityHighContrastAqua:
            latteHC
        case .accessibilityHighContrastDarkAqua:
            mochaHC
        case .aqua:
            latte
        case .darkAqua:
            mocha
        default:
            mocha
        }
    }

    static func awHex(_ hex: String) -> NSColor {
        let trimmed = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard trimmed.count == 6,
            let value = UInt32(trimmed, radix: 16)
        else {
            assertionFailure("AwColor: invalid hex string '\(hex)'")
            return .systemPink
        }

        let red = CGFloat((value >> 16) & 0xFF) / 255
        let green = CGFloat((value >> 8) & 0xFF) / 255
        let blue = CGFloat(value & 0xFF) / 255
        return NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
    }
}
