import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

/// Visual-only retro scanlines drawn above the libghostty surface. Pure
/// SwiftUI overlay — no impact on input routing or PTY sizing because
/// `allowsHitTesting(false)` keeps clicks and key events passing through to
/// the surface beneath. Suppressed under `accessibilityReduceTransparency`
/// to honour users who disable decorative effects system-wide.
///
/// A process-wide 1×4pt tile avoids hundreds of per-render fills during
/// split-divider resizing (~300 fills at a 1200pt pane height and 4pt stride).
struct CRTScanlinesOverlay: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private static let scanlineTile: NSImage = {
        let tile = NSImage(size: NSSize(width: 1, height: 4))
        tile.lockFocus()
        NSColor.black.withAlphaComponent(0.08).setFill()
        NSRect(x: 0, y: 0, width: 1, height: 2).fill()
        tile.unlockFocus()
        return tile
    }()

    var body: some View {
        if reduceTransparency {
            EmptyView()
        } else {
            Image(nsImage: Self.scanlineTile)
                .resizable(resizingMode: .tile)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

struct PaneFocusAccent: View {
    /// Reserve the maximum rail thickness (DWC + `.needs`) on every pane so
    /// focus and attention changes never move the title bar or terminal rows.
    /// Clip the solid fill to this band; only the halo may spill beyond it.
    static let reservedHeight: CGFloat = 9

    let state: AwState
    let differentiateWithoutColor: Bool
    @Environment(AppSettingsStore.self) private var appSettingsStore
    @Environment(\.awAccent) private var accentResolver
    @Environment(\.terminalBackgroundColor) private var terminalBackground

    private var isCursorGlowEnabled: Bool {
        appSettingsStore.appearance.value.cursorGlow
    }

    var body: some View {
        let isNeeds = state == .needs
        let accentColor = PaneFocusStyle.color(
            for: state,
            accent: accentResolver.accent,
            terminalBackground: terminalBackground
        )
        // Needs has to out-shout a normal focus rail even when the user's
        // chosen accent IS peach (the default) — same hue, so the difference
        // has to come from weight, not color. It gets extra heft plus a halo
        // that ignores the decorative cursor-glow *toggle* (radius 8 either
        // way), standing in for the busier 4-side border this replaced
        // (INT-111).
        //
        let baseThickness = PaneFocusStyle.thickness(
            differentiateWithoutColor: differentiateWithoutColor,
            terminalIsDark: Color.awesoMux.backgroundIsDark(terminalBackground)
        )
        let thickness = isNeeds ? baseThickness + 3 : baseThickness
        // OFF means actually off — radius 0 disables the halo. `.needs` keeps a
        // fixed escalation halo regardless of the decorative cursor-glow toggle.
        let glowRadius: CGFloat =
            isNeeds
            ? PaneFocusStyle.needsGlowRadius
            : (isCursorGlowEnabled
                ? PaneFocusStyle.baseGlowRadius * PaneFocusStyle.cursorGlowMultiplier
                : 0)
        Rectangle()
            .fill(accentColor)
            .frame(height: thickness)
            // Clip the solid fill to the reserved band, then glow. Order is the
            // whole trick: `.shadow` renders outside an earlier `.clipped()`,
            // so the halo escapes while the opaque rail cannot. Without the cap
            // a `.needs` rail (7pt dark, 9pt with DWC) paints over the title bar
            // or, in a single-pane session, the terminal's first text row.
            .frame(height: PaneFocusAccent.reservedHeight, alignment: .top)
            .clipped()
            .awGlow(
                color: accentColor.opacity(0.65),
                radius: glowRadius
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Dims an inactive pane with a sibling overlay. Applying `.opacity` or
/// `.saturation` to the Metal surface's host layer would force an offscreen
/// flatten-and-recomposite on every draw; this scrim needs one extra blend.
struct InactivePaneScrim: View {
    let isInactive: Bool

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // Tuning dial. Higher = more dramatic. Black reads as "recede" in both
    // themes (darkens in Mocha, greys toward disabled in Latte). Softened
    // under Reduce Transparency since a translucent veil is exactly what that
    // setting asks to dial back — the focus stripe still carries the signal.
    private static let dimOpacity: Double = 0.32
    private static let reducedDimOpacity: Double = 0.14

    var body: some View {
        Rectangle()
            .fill(Color.black)
            .opacity(reduceTransparency ? Self.reducedDimOpacity : Self.dimOpacity)
            .opacity(isInactive ? 1 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isInactive)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

enum PaneFocusStyle {
    /// Decorative glow radius for a normal focus rail, scaled by
    /// `cursorGlowMultiplier` when the cursor-glow setting is on (0 when off).
    static let baseGlowRadius: CGFloat = 5
    static let cursorGlowMultiplier: CGFloat = 1.6
    /// Fixed escalation halo for `.needs`, independent of the decorative
    /// cursor-glow toggle. It happens to equal `baseGlowRadius * multiplier`,
    /// but the two are conceptually separate — keep them named so the
    /// coincidence doesn't read as intent.
    static let needsGlowRadius: CGFloat = 8

    static func color(
        for state: AwState,
        accent: AwAccent,
        terminalBackground: Color
    ) -> Color {
        // `focusAccent` picks the variant with the best contrast against the
        // actual terminal background — the raw accent dropped below the WCAG
        // floor on a light surface (peach 2.64:1), and the chrome-keyed variant
        // is wrong when the app theme and terminal background disagree (INT-285).
        // `.needs` forces peach (the status hue) through the same path so an
        // attention stripe stays legible on any terminal.
        let resolved: AwAccent = state == .needs ? .peach : accent
        return Color.awesoMux.focusAccent(resolved, terminalBackground: terminalBackground)
    }

    static func thickness(
        differentiateWithoutColor: Bool,
        terminalIsDark: Bool
    ) -> CGFloat {
        // The old 2pt hairline read as invisible — a focus cue has to register
        // at a glance. Keyed off the *terminal* background (where the stripe
        // sits), not the app chrome: a dark terminal swallows a thin line so it
        // gets extra heft, a light one needs a touch less since the tuned color
        // already pops. DWC is the accessibility max, clearly above both.
        if differentiateWithoutColor { return 6 }
        return terminalIsDark ? 4 : 3
    }
}
