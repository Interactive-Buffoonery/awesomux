import AppKit
import SwiftUI

extension AwColors {
    /// Accent for the active-pane focus stripe. The stripe is drawn over the
    /// terminal surface, whose color is independent of app appearance
    /// (INT-285), so it can't key off the chrome: pick whichever `focusHex`
    /// variant (dark- or light-tuned) has higher WCAG contrast against the
    /// actual `terminalBackground`.
    public func focusAccent(_ accent: AwAccent, terminalBackground: Color) -> Color {
        let hex = accent.focusHex()
        let bright = NSColor.awHex(hex.mocha)
        let tuned = NSColor.awHex(hex.latte)
        let background =
            NSColor(terminalBackground).usingColorSpace(.sRGB)
            ?? NSColor.awHex("#1e1e2e")
        let brightContrast = awContrastRatio(bright, background)
        let tunedContrast = awContrastRatio(tuned, background)

        // On a mid-tone terminal both variants can miss the 3:1 floor, and
        // the stripe is the primary focus cue — fall back to black/white,
        // which always clears it.
        if max(brightContrast, tunedContrast) >= 3 {
            return Color(nsColor: brightContrast >= tunedContrast ? bright : tuned)
        }
        let white = NSColor.awHex("#ffffff")
        let black = NSColor.awHex("#000000")
        return awContrastRatio(white, background) >= awContrastRatio(black, background)
            ? Color(nsColor: white)
            : Color(nsColor: black)
    }

    /// The palette slots `terminalHue` can resolve. Only what text drawn over
    /// the terminal surface has needed so far; add a case when a new caller
    /// needs another slot.
    public enum AwTerminalHue: Sendable {
        case red, green, blue

        var keyPath: KeyPath<AwPalette, String> {
            switch self {
            case .red: \.red
            case .green: \.green
            case .blue: \.blue
            }
        }
    }

    /// A palette hue for text drawn over the terminal surface. The terminal's
    /// color is independent of app appearance (INT-285), so a `dynamic` token
    /// keyed off light/dark mode can put Mocha green on a Latte-bright
    /// terminal at 1.5:1. Like `focusAccent`, but for text, so the floor is
    /// the 4.5:1 AA text minimum rather than 3:1: the first of the Mocha,
    /// Latte, and their increased-contrast variants that clears it against
    /// the actual `terminalBackground` wins, so a light terminal keeps a
    /// (darker) hue instead of dropping to black; black/white only when no
    /// variant reads on a mid-tone terminal.
    public func terminalHue(_ hue: AwTerminalHue, terminalBackground: Color) -> Color {
        let background =
            NSColor(terminalBackground).usingColorSpace(.sRGB)
            ?? NSColor.awHex("#1e1e2e")
        let candidates = [mocha, latte, mochaHC, latteHC].map {
            NSColor.awHex($0[keyPath: hue.keyPath])
        }
        if let readable = candidates.first(where: { awContrastRatio($0, background) >= 4.5 }) {
            return Color(nsColor: readable)
        }
        let white = NSColor.awHex("#ffffff")
        let black = NSColor.awHex("#000000")
        return awContrastRatio(white, background) >= awContrastRatio(black, background)
            ? Color(nsColor: white)
            : Color(nsColor: black)
    }

    /// Contrast-floor an arbitrary chrome color against the terminal
    /// background: unchanged if it clears 3:1, otherwise whichever of
    /// black/white reads better. `focusAccent`'s fallback for colors with no
    /// tuned `AwAccent` variant (e.g. the INT-223 drop-zone reject tint).
    public func contrastTuned(_ color: Color, terminalBackground: Color) -> Color {
        let foreground = NSColor(color).usingColorSpace(.sRGB) ?? NSColor.awHex("#000000")
        let background =
            NSColor(terminalBackground).usingColorSpace(.sRGB)
            ?? NSColor.awHex("#1e1e2e")
        if awContrastRatio(foreground, background) >= 3 {
            return color
        }
        let white = NSColor.awHex("#ffffff")
        let black = NSColor.awHex("#000000")
        return awContrastRatio(white, background) >= awContrastRatio(black, background)
            ? Color(nsColor: white)
            : Color(nsColor: black)
    }

    /// Resolve an alpha-bearing overlay against an opaque design-system
    /// surface. Used when a caller needs the exact painted color as an opaque
    /// input for a second contrast or Reduce Transparency decision.
    public func composited(_ overlay: Color, over background: Color) -> Color {
        let overlay =
            NSColor(overlay).usingColorSpace(.sRGB)
            ?? NSColor.awHex("#000000")
        let background =
            NSColor(background).usingColorSpace(.sRGB)
            ?? NSColor.awHex("#1e1e2e")
        return Color(nsColor: overlay.awComposited(over: background))
    }

    /// Whether a background reads as dark by WCAG relative luminance. The
    /// 0.18 cut is the WCAG black-vs-white-text crossover.
    public func backgroundIsDark(_ color: Color) -> Bool {
        let resolved = NSColor(color).usingColorSpace(.sRGB) ?? NSColor.awHex("#1e1e2e")
        return awRelativeLuminance(resolved) < 0.18
    }

    public struct Status: Sendable {
        public static let tintOpacity = 0.18

        public var thinking: Color { Color.awesoMux.dynamic(\.mauve) }

        // Latte darkened from stock peach: the stock value fails WCAG
        // 1.4.11's 3:1 floor as a StatusDot against sidebar chrome. See
        // INT-361.
        public var needs: Color {
            Color(
                nsColor: NSColor.awDynamic(
                    mocha: "#fab387", latte: "#ad4001",
                    mochaHC: "#ffc8a3", latteHC: "#9b3d07"
                ))
        }

        // Latte darkened from stock green — same 1.4.11 failure class as
        // `needs`. See INT-361.
        public var output: Color {
            Color(
                nsColor: NSColor.awDynamic(
                    mocha: "#a6e3a1", latte: "#2d711f",
                    mochaHC: "#c2f5bd", latteHC: "#29661c"
                ))
        }

        // MUST be paired with the pause glyph (INT-599): blue sits next to
        // `running`'s sapphire, so this token is not safe as a color-only
        // signal (tritanopia + adjacency).
        public var waiting: Color { Color.awesoMux.dynamic(\.blue) }

        // Latte darkened from stock sapphire — same 1.4.11 failure class as
        // `needs`/`output`. Live via `AgentStatusBadge`'s full style. See
        // INT-361.
        public var running: Color {
            Color(
                nsColor: NSColor.awDynamic(
                    mocha: "#74c7ec", latte: "#0a6d86",
                    mochaHC: "#9ee4ff", latteHC: "#00627d"
                ))
        }

        // Deliberately faint — low contrast IS the idle signal. Latte fails
        // the 3:1 floor but is left alone: this token is unreachable in the
        // contrast-sensitive surfaces (INT-361 audit), and brightening it
        // would fight the design intent.
        public var idle: Color { Color.awesoMux.dynamic(\.overlay0) }
        public var error: Color { Color.awesoMux.dynamic(\.red) }

        // Latte darkened from stock teal — same 1.4.11 failure class as
        // `needs`/`output`. See INT-361.
        public var done: Color {
            Color(
                nsColor: NSColor.awDynamic(
                    mocha: "#94e2d5", latte: "#116e74",
                    mochaHC: "#b0f4ea", latteHC: "#00685c"
                ))
        }

        /// Backgrounded floating-panel work indicator on a sidebar session
        /// tile. The dot is the sole visual carrier for sighted users; the
        /// row accessibility label carries the same state for assistive
        /// technology. The dot must therefore clear WCAG 1.4.11's 3:1 floor
        /// against `surface.elevated`. Stock Latte teal
        /// sits at 2.43:1; Latte is darkened to the same value as `done`
        /// (shared teal-on-elevated failure class). See INT-480.
        public var floatingWork: Color {
            Color(
                nsColor: NSColor.awDynamic(
                    mocha: "#94e2d5", latte: "#116e74",
                    mochaHC: "#b0f4ea", latteHC: "#00685c"
                ))
        }

        public var onLoud: Color {
            // Readable foreground on a SOLID, opaque "loud" status fill.
            // Latte is white (not dark) because the darkened Latte fills
            // above dropped dark-on-fill text below WCAG's 4.5:1 text floor.
            // See INT-361.
            //
            // AwPill's loud-state tint does NOT use this token — its
            // translucent background is a different contrast relationship.
            // See `AwPill.loudTintForeground` in `StatusDot.swift`.
            Color(
                nsColor: NSColor.awDynamic(
                    mocha: "#12121c", latte: "#ffffff",
                    mochaHC: "#12121c", latteHC: "#ffffff"
                ))
        }

        /// Opaque equivalent of a translucent status tint over its base
        /// surface. This preserves the tint's appearance when Reduce
        /// Transparency is enabled.
        public func tintBackground(
            for state: AwState,
            over baseSurface: Color,
            opacity: Double = Self.tintOpacity
        ) -> Color {
            let fill =
                NSColor(state.color).usingColorSpace(.sRGB)
                ?? NSColor.awHex("#000000")
            let base =
                NSColor(baseSurface).usingColorSpace(.sRGB)
                ?? NSColor.awHex("#1e1e2e")
            let composited =
                fill
                .withAlphaComponent(CGFloat(opacity))
                .awComposited(over: base)
            return Color(nsColor: composited)
        }

        /// Foreground for text and glyphs on a translucent status tint.
        /// Contrast is measured against the composited tint, not the opaque
        /// state color used by full status badges and buttons.
        public func tintForeground(
            for state: AwState,
            over baseSurface: Color,
            opacity: Double = Self.tintOpacity
        ) -> Color {
            let background =
                NSColor(
                    tintBackground(
                        for: state,
                        over: baseSurface,
                        opacity: opacity
                    )
                ).usingColorSpace(.sRGB) ?? NSColor.awHex("#1e1e2e")
            let preferred =
                NSColor(Color.awesoMux.text).usingColorSpace(.sRGB)
                ?? NSColor.awHex("#ffffff")

            if awContrastRatio(preferred, background) >= 4.5 {
                return Color.awesoMux.text
            }

            let white = NSColor.awHex("#ffffff")
            let black = NSColor.awHex("#000000")
            return awContrastRatio(white, background) >= awContrastRatio(black, background)
                ? Color(nsColor: white)
                : Color(nsColor: black)
        }
    }

    public struct Surface: Sendable {
        public var window: Color { Color.awesoMux.dynamic(\.base) }
        public var chrome: Color { Color.awesoMux.dynamic(\.mantle) }
        public var chrome2: Color { Color.awesoMux.dynamic(\.crust) }
        public var sidebar: Color { Color.awesoMux.dynamic(\.mantle) }
        public var terminal: Color { Color.awesoMux.dynamic(\.base) }
        public var elevated: Color { Color.awesoMux.dynamic(\.surface0) }
        public var hover: Color { Color.awesoMux.dynamic(\.text).opacity(0.06) }
        public var active: Color { Color.awesoMux.dynamic(\.text).opacity(0.10) }

        // Not catppuccin entries: latte = warm brown per the design handoff,
        // mocha = neutral black. Returned at full opacity — do not pass to
        // `.shadow(color:)` directly; route through `View.awShadow(_:)`.
        public var shadow: Color {
            Color(nsColor: NSColor.awDynamic(mocha: "#000000", latte: "#3c2814"))
        }
    }
}

extension NSColor {
    fileprivate func awComposited(over background: NSColor) -> NSColor {
        let backgroundAlpha = background.alphaComponent
        let outputAlpha = alphaComponent + backgroundAlpha * (1 - alphaComponent)
        guard outputAlpha > 0 else { return .clear }

        func blend(_ foreground: CGFloat, _ background: CGFloat) -> CGFloat {
            (foreground * alphaComponent
                + background * backgroundAlpha * (1 - alphaComponent)) / outputAlpha
        }

        return NSColor(
            srgbRed: blend(redComponent, background.redComponent),
            green: blend(greenComponent, background.greenComponent),
            blue: blend(blueComponent, background.blueComponent),
            alpha: outputAlpha
        )
    }
}

/// WCAG relative luminance from a color's sRGB components.
private func awRelativeLuminance(_ color: NSColor) -> Double {
    // Fall back to a known-RGB color: reading `.redComponent` off a non-RGB
    // NSColor throws an ObjC exception.
    let srgb = color.usingColorSpace(.sRGB) ?? NSColor.awHex("#1e1e2e")
    func linearize(_ channel: CGFloat) -> Double {
        let value = Double(channel)
        return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * linearize(srgb.redComponent)
        + 0.7152 * linearize(srgb.greenComponent)
        + 0.0722 * linearize(srgb.blueComponent)
}

/// WCAG contrast ratio `(L_hi + 0.05) / (L_lo + 0.05)`.
private func awContrastRatio(_ first: NSColor, _ second: NSColor) -> Double {
    let firstLuminance = awRelativeLuminance(first)
    let secondLuminance = awRelativeLuminance(second)
    return (max(firstLuminance, secondLuminance) + 0.05) / (min(firstLuminance, secondLuminance) + 0.05)
}
