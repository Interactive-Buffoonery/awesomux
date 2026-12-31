import AppKit
import SwiftUI

public extension Color {
    static let awesoMux = AwColors()
}

public struct AwColors: Sendable {
    let mocha = AwPalette(
        pink: "#f5c2e7",
        mauve: "#cba6f7",
        red: "#f38ba8",
        peach: "#fab387",
        yellow: "#f9e2af",
        green: "#a6e3a1",
        teal: "#94e2d5",
        sky: "#89dceb",
        sapphire: "#74c7ec",
        blue: "#89b4fa",
        lavender: "#b4befe",
        coral: "#f2a99c",
        silver: "#dfe2ec",
        text: "#cdd6f4",
        subtext1: "#bac2de",
        subtext0: "#a6adc8",
        overlay2: "#9399b2",
        overlay1: "#7f849c",
        overlay0: "#6c7086",
        surface2: "#585b70",
        surface1: "#45475a",
        surface0: "#313244",
        base: "#1e1e2e",
        mantle: "#181825",
        crust: "#11111b"
    )

    let latte = AwPalette(
        pink: "#ea76cb",
        mauve: "#8839ef",
        red: "#d20f39",
        peach: "#fe640b",
        yellow: "#df8e1d",
        green: "#40a02b",
        teal: "#179299",
        sky: "#04a5e5",
        sapphire: "#209fb5",
        blue: "#1e66f5",
        lavender: "#7287fd",
        coral: "#e8604c",
        silver: "#9ca0b0",
        text: "#4c4f69",
        subtext1: "#5c5f77",
        subtext0: "#6c6f85",
        overlay2: "#7c7f93",
        overlay1: "#8c8fa1",
        overlay0: "#9ca0b0",
        surface2: "#acb0be",
        surface1: "#bcc0cc",
        surface0: "#ccd0da",
        base: "#eff1f5",
        mantle: "#e6e9ef",
        crust: "#dce0e8"
    )

    // Foreground rows (text → overlay0) are lightened from the standard mocha
    // ramp but kept stepped: each clears AA 4.5:1 against every same-theme
    // surface (tightest floor: `surface2 #585b70`).
    let mochaHC = AwPalette(
        pink: "#ffd6f0",
        mauve: "#dcc2ff",
        red: "#ffb3c4",
        peach: "#ffc8a3",
        yellow: "#fff0c2",
        green: "#c2f5bd",
        teal: "#b0f4ea",
        sky: "#aeefff",
        sapphire: "#9ee4ff",
        blue: "#b7ccff",
        lavender: "#d0d8ff",
        coral: "#ffc6ba",
        silver: "#f8f9fc",
        text: "#ffffff",
        subtext1: "#f2f5ff",
        subtext0: "#e8edff",
        overlay2: "#dde4ff",
        overlay1: "#d5dcfb",
        overlay0: "#cdd6f4",
        surface2: "#585b70",
        surface1: "#45475a",
        surface0: "#313244",
        base: "#1e1e2e",
        mantle: "#181825",
        crust: "#11111b"
    )

    // Foreground rows (text → overlay0) are darkened from the standard latte
    // ramp but kept stepped: each clears AA 4.5:1 against every same-theme
    // surface (tightest floor: `surface2 #acb0be`; steps are compressed —
    // little luminance span fits between the AA floor and black).
    let latteHC = AwPalette(
        pink: "#9a2d82",
        mauve: "#6f20d1",
        red: "#b00030",
        peach: "#9b3d07",
        yellow: "#835100",
        green: "#29661c",
        teal: "#00685c",
        sky: "#0058a8",
        sapphire: "#00627d",
        blue: "#084fbd",
        lavender: "#354fb5",
        coral: "#a8361f",
        silver: "#4c4f69",
        text: "#0a0a14",
        subtext1: "#15151f",
        subtext0: "#1e1e2e",
        overlay2: "#27273b",
        overlay1: "#303049",
        overlay0: "#3a3a55",
        surface2: "#acb0be",
        surface1: "#bcc0cc",
        surface0: "#ccd0da",
        base: "#eff1f5",
        mantle: "#e6e9ef",
        crust: "#dce0e8"
    )

    /// Resolved through `AwAccentRuntime.current` at view-body evaluation
    /// time. Views that must re-render on accent change should also observe
    /// `@Environment(\.awAccent)` so their body re-runs.
    @MainActor public var accent: Color { dynamic(AwAccentRuntime.current.paletteKey) }
    @MainActor public var accentOnChrome: Color { accentOnChrome(AwAccentRuntime.current) }
    @MainActor public var accentSoft: Color { dynamic(AwAccentRuntime.current.paletteKey).opacity(0.22) }
    @MainActor public var accentGlow: Color { dynamic(AwAccentRuntime.current.paletteKey).opacity(0.60) }

    /// Accent tokens for an explicit `AwAccent` — use from view code that
    /// already reads `@Environment(\.awAccent)`.
    public func accent(_ accent: AwAccent) -> Color { dynamic(accent.paletteKey) }
    public func accentOnChrome(_ accent: AwAccent) -> Color {
        let hex = accent.chromeTextHex()
        return Color(
            nsColor: NSColor.awDynamic(
                mocha: hex.mocha,
                latte: hex.latte,
                mochaHC: hex.mochaHC,
                latteHC: hex.latteHC
            ))
    }
    public func accentSoft(_ accent: AwAccent) -> Color { dynamic(accent.paletteKey).opacity(0.22) }
    public func accentGlow(_ accent: AwAccent) -> Color { dynamic(accent.paletteKey).opacity(0.60) }

    public var pink: Color { dynamic(\.pink) }
    public var mauve: Color { dynamic(\.mauve) }
    public var red: Color { dynamic(\.red) }
    public var peach: Color { dynamic(\.peach) }
    public var yellow: Color { dynamic(\.yellow) }
    public var green: Color { dynamic(\.green) }
    public var teal: Color { dynamic(\.teal) }
    public var sky: Color { dynamic(\.sky) }
    public var sapphire: Color { dynamic(\.sapphire) }
    public var blue: Color { dynamic(\.blue) }
    public var lavender: Color { dynamic(\.lavender) }

    public var text: Color { dynamic(\.text) }
    public var text2: Color { dynamic(\.subtext0) }
    public var text3: Color { dynamic(\.overlay1) }
    public var textFaint: Color { dynamic(\.overlay0) }

    /// Secondary text drawn on the sidebar rail (`surface.sidebar` / mantle).
    /// Stock `text2` (subtext0) is only 4.06:1 against Latte mantle — below
    /// WCAG 1.4.3 AA. This token steps Latte to subtext1 (5.14:1) while Mocha
    /// and both HC palettes keep subtext0, which already clear AA with room.
    /// Live call sites: group header names, jump digits, pinned section chrome.
    /// The setup wizard also uses it on the window for its secondary copy:
    /// step body text, row status and detail lines, captions, unselected chips,
    /// the Ghostty note, the Ready sign-off and dots, and ghost buttons
    /// (`AwButtonStyle.ghost`).
    /// See INT-480.
    public var railText: Color {
        Color(
            nsColor: NSColor.awDynamic(
                mocha: mocha.subtext0,
                latte: latte.subtext1,
                mochaHC: mochaHC.subtext0,
                latteHC: latteHC.subtext0
            ))
    }

    /// Keycap label on `surface.elevated`. Stock `text2` (subtext0) is only
    /// 3.20:1 there in Latte, so Latte steps to `text` (5.17:1). Mocha (5.65)
    /// and both HC palettes keep subtext0, so their keycaps stay quieter than
    /// titles. Live call sites: `KBD`.
    public var kbdText: Color {
        Color(
            nsColor: NSColor.awDynamic(
                mocha: mocha.subtext0,
                latte: latte.text,
                mochaHC: mochaHC.subtext0,
                latteHC: latteHC.subtext0
            ))
    }

    /// Quiet label on a chrome title-bar band (`surface.chrome2` →
    /// `surface.chrome`). Stock `text3` (overlay1) reads at only 2.42:1 there
    /// in Latte — below WCAG 1.4.3 AA, and below even the 3:1 non-text floor.
    /// This steps Latte to subtext1 (4.73:1) and leaves every other palette on
    /// overlay1, which already clears AA (Mocha 4.75, both HC above 9).
    ///
    /// The same one-rung Latte correction `railText` applies to `text2`, one
    /// rung further down the ladder. Kept separate rather than folded into
    /// `railText` because that token also brightens Mocha, which is unnecessary
    /// here and would change an approved appearance to fix a Latte-only defect.
    /// Live call sites: `FloatingPanelTitlebar`.
    public var titlebarText: Color {
        Color(
            nsColor: NSColor.awDynamic(
                mocha: mocha.overlay1,
                latte: latte.subtext1,
                mochaHC: mochaHC.overlay1,
                latteHC: latteHC.overlay1
            ))
    }

    public var border: Color { dynamic(\.text).opacity(0.08) }
    public var border2: Color { dynamic(\.text).opacity(0.14) }

    // Split-pane divider tokens: opaque per-theme values clearing WCAG 1.4.11
    // against `surface.terminal` in both themes — a single `text.opacity`
    // alpha cannot satisfy both. See INT-299.

    /// Divider on hover / drag. Targets ~4:1 (Mocha 4.44, Latte 4.18).
    public var dividerHover: Color {
        Color(
            nsColor: NSColor.awDynamic(
                mocha: "#7f849c",
                latte: "#6f7288",
                mochaHC: "#a6adc8",
                latteHC: "#5c5f77"
            ))
    }

    /// Divider at rest under "Increase Contrast". Must stay equal to
    /// the standard divider floor.
    public var dividerRestHC: Color {
        Color(
            nsColor: NSColor.awDynamic(
                mocha: "#9399b2", latte: "#6c6f85",
                mochaHC: "#9399b2", latteHC: "#6c6f85"
            ))
    }

    /// Divider on hover / drag when the OS "Increase Contrast" setting is on.
    public var dividerHoverHC: Color {
        Color(
            nsColor: NSColor.awDynamic(
                mocha: "#a6adc8", latte: "#5c5f77",
                mochaHC: "#a6adc8", latteHC: "#5c5f77"
            ))
    }

    /// Workspace tint for the selected-row hairline border. Mocha keeps the
    /// bright accent; Latte uses darkened hexes (`AwTintAccent.latteBorderHex`)
    /// because the stock light accents miss WCAG 1.4.11's 3:1 floor as a
    /// border on `surface0`. Use `tint(_:)` for fills/glow. See INT-490.
    public func tintBorder(_ accent: AwTintAccent) -> Color {
        Color(nsColor: NSColor.awDynamic(mocha: mocha[keyPath: accent.paletteKey], latte: accent.latteBorderHex))
    }

    /// Workspace tint at full brightness in both themes — the group dot, the
    /// active rail, and the selection glow. For the border, use `tintBorder(_:)`.
    public func tint(_ accent: AwTintAccent) -> Color { dynamic(accent.paletteKey) }

    /// Workgroup labels on the sidebar, including the selected row's text wash.
    public func sidebarTintText(_ accent: AwTintAccent) -> Color {
        Color(
            nsColor: NSColor.awDynamic(
                mocha: mocha[keyPath: accent.paletteKey],
                latte: accent.latteSidebarTextHex,
                mochaHC: mochaHC[keyPath: accent.paletteKey],
                latteHC: accent.latteSidebarTextHex
            ))
    }

    /// Opaque muted fill for a pane's colored title band when macOS Reduce
    /// Transparency is enabled. Each slot is the precomposited result of the
    /// normal 0.22 accent wash over chrome, preserving pane-color identity and
    /// contrast without leaving a translucent layer in the render tree.
    public func paneTitleBand(_ accent: AwTintAccent) -> Color {
        let hex = accent.paneTitleBandHex
        return Color(
            nsColor: NSColor.awDynamic(
                mocha: hex.mocha,
                latte: hex.latte,
                mochaHC: hex.mochaHC,
                latteHC: hex.latteHC
            ))
    }

    /// Muted accent divider for split panes. Holds the same 1.4.11 floor as
    /// the neutral tokens (≥3:1 rest / ≥4:1 hover vs the terminal `base`,
    /// both themes). Increased-contrast mode still uses
    /// `dividerRestHC`/`dividerHoverHC`. Per-accent values:
    /// `AwAccent.dividerHex`. See INT-299.
    public func dividerAccent(_ accent: AwAccent, focused: Bool) -> Color {
        let hex = accent.dividerHex(focused: focused)
        return Color(nsColor: NSColor.awDynamic(mocha: hex.mocha, latte: hex.latte))
    }

    public let status = Status()
    public let surface = Surface()

    func dynamic(_ keyPath: KeyPath<AwPalette, String>) -> Color {
        Color(
            nsColor: NSColor.awDynamic(
                mocha: mocha[keyPath: keyPath],
                latte: latte[keyPath: keyPath],
                mochaHC: mochaHC[keyPath: keyPath],
                latteHC: latteHC[keyPath: keyPath]
            ))
    }

    /// Light/dark only — the config-regeneration wiring tracks the effective
    /// light/dark theme, not "Increase Contrast", so there is no live hook to
    /// key an HC variant off of.
    public enum SearchHighlightColorScheme: Sendable {
        case light
        case dark
    }

    /// Raw hex pair for libghostty's `search-background` /
    /// `search-selected-background` config keys. The one sanctioned
    /// raw-palette escape hatch (`GhosttyConfigManager`) — kept narrow
    /// rather than exposing `AwPalette` generally.
    public func searchHighlightHex(
        theme: SearchHighlightColorScheme
    ) -> (background: String, selectedBackground: String) {
        let palette = theme == .dark ? mocha : latte
        return (background: palette.mauve, selectedBackground: palette.peach)
    }
}
