import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

struct SplitDivider: View {
    // The resting band overlaps both panes by half a point to hide seams
    // from subpixel rounding. We cannot match the terminal background in
    // Ghostty-config mode (INT-285). Widen only the paint on hover and
    // focus so panes never reflow. The hit target is a separate overlay.
    static let layoutThickness: CGFloat = 1
    private static let hitTargetThickness: CGFloat = 16
    private static let visualThickness: CGFloat = 2
    private static let hoverVisualThickness: CGFloat = 3

    let orientation: TerminalSplitOrientation
    let currentFraction: Double
    let focusAccentState: AwState?
    let primaryInput: PrimarySplitDividerInput?
    let onDrag: (CGSize) -> Void
    let onEnded: () -> Void
    let onAdjust: (Double) -> Void
    @State private var isHovering = false
    @FocusState private var isKeyboardFocused: Bool
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.awAccent) private var accentResolver
    @Environment(\.terminalBackgroundColor) private var terminalBackground
    // OS "Increase Contrast" — the divider tokens have dedicated HC variants
    // because the standard hexes sit close to the 1.4.11 floor.
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        RoundedRectangle(cornerRadius: activeVisualThickness / 2)
            .fill(dividerColor)
            .frame(
                width: orientation == .vertical ? activeVisualThickness : nil,
                height: orientation == .horizontal ? activeVisualThickness : nil
            )
            .animation(
                reduceMotion ? nil : .easeInOut(duration: 0.15),
                value: activeVisualThickness
            )
            .frame(
                width: orientation == .vertical ? Self.layoutThickness : nil,
                height: orientation == .horizontal ? Self.layoutThickness : nil
            )
            .overlay {
                // The hit target is wider than the visible divider so the
                // resize gesture has a generous grab area. The overlay does
                // not participate in layout, so the parent HStack/VStack
                // still allocates only `layoutThickness` for the divider —
                // matching what the surrounding panes subtract.
                hitTarget
                    .onHover { hovering in
                        // Guard against redundant callbacks — SwiftUI can
                        // re-fire `.onHover` with the same value on
                        // hierarchy mutations, which would double-push or
                        // double-pop the NSCursor stack.
                        guard hovering != isHovering else { return }
                        isHovering = hovering
                        // `NSCursor.set()` makes the cursor current but has
                        // no auto-reset on hover-out — the resize glyph
                        // would stay stuck until another element re-set it.
                        // `push` / `pop` is the idiomatic AppKit pattern
                        // for "temporarily override the cursor while
                        // pointer is inside X."
                        if hovering {
                            cursor.push()
                        } else {
                            NSCursor.pop()
                        }
                    }
                    .onDisappear {
                        // `.onHover(false)` is NOT guaranteed when the view
                        // is removed from the hierarchy while hovered (per
                        // Apple's docs — the closure fires when the pointer
                        // enters or exits the frame, but a vanished frame
                        // produces no exit event). A pane split or close
                        // mid-hover would otherwise leak an unbalanced
                        // `push()` on the cursor stack.
                        if isHovering {
                            NSCursor.pop()
                            isHovering = false
                        }
                    }
            }
            .focusable()
            .focused($isKeyboardFocused)
            // Plain keyboard arrow-key resize. Mirrors the VoiceOver
            // adjustable action below so sighted keyboard-only users
            // (who don't drive the AX rotor) can resize splits too.
            // Direction is orientation-aware: vertical divider responds
            // to left/right, horizontal divider to up/down.
            .onKeyPress(.leftArrow) {
                guard orientation == .vertical else { return .ignored }
                onAdjust(-0.05)
                return .handled
            }
            .onKeyPress(.rightArrow) {
                guard orientation == .vertical else { return .ignored }
                onAdjust(0.05)
                return .handled
            }
            .onKeyPress(.upArrow) {
                guard orientation == .horizontal else { return .ignored }
                onAdjust(-0.05)
                return .handled
            }
            .onKeyPress(.downArrow) {
                guard orientation == .horizontal else { return .ignored }
                onAdjust(0.05)
                return .handled
            }
            .accessibilityElement()
            .accessibilityLabel(accessibilityLabel)
            .accessibilityValue("\(Int(currentFraction * 100)) percent")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment:
                    onAdjust(0.05)
                case .decrement:
                    onAdjust(-0.05)
                @unknown default:
                    break
                }
            }
    }

    @ViewBuilder
    private var hitTarget: some View {
        let target = Color.clear
            .frame(
                width: orientation == .vertical ? Self.hitTargetThickness : nil,
                height: orientation == .horizontal ? Self.hitTargetThickness : nil
            )
            .contentShape(Rectangle())
        if let primaryInput {
            target.overlay {
                PrimarySplitDividerDrag(input: primaryInput)
            }
        } else {
            target.gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { onDrag($0.translation) }
                    .onEnded { _ in onEnded() }
            )
        }
    }

    // Keyboard focus is treated as equivalent to mouse hover for the
    // visual escalation — without this, a keyboard-only user pressing
    // arrow keys to resize a divider gets no visual confirmation that
    // their input is being received by the divider (vs eaten by some
    // other focus owner).
    private var isInteractionFocused: Bool {
        isHovering || isKeyboardFocused
    }

    private var activeVisualThickness: CGFloat {
        // When the divider absorbs the active-pane focus cue it stands in for
        // the suppressed top stripe, but unlike the stripe it competes with the
        // divider's own 3pt hover state — so it must stay STRICTLY above hover,
        // never dropping to the light-terminal 3pt stripe thickness. Otherwise
        // an HC user (who keeps the neutral divider color) on a light terminal
        // sees focus and hover as identical 3pt neutral lines and loses the
        // non-color focus signal. 4pt non-DWC / 6pt DWC clears hover in all cases.
        if focusAccentState != nil {
            return differentiateWithoutColor ? 6 : 4
        }

        return isInteractionFocused ? Self.hoverVisualThickness : Self.visualThickness
    }

    private var dividerColor: Color {
        // Under "Increase Contrast", use the neutral HC-tuned tokens. HC users
        // get maximum legibility (neutral, not chromatic); focus is still
        // signaled via the thickness bump in `activeVisualThickness`.
        if colorSchemeContrast == .increased {
            return isInteractionFocused ? Color.awesoMux.dividerHoverHC : Color.awesoMux.dividerRestHC
        }

        // Active pane sits directly below this divider — divider becomes
        // the focus highlight (replacing what would otherwise be the pane's
        // top accent stripe sitting just below the divider). Full bright accent
        // + glow, so it out-pops the resting divider below.
        if let focusAccentState {
            return PaneFocusStyle.color(
                for: focusAccentState,
                accent: accentResolver.accent,
                terminalBackground: terminalBackground
            )
        }

        // At rest / on hover: a muted, contrast-tuned version of the app accent
        // (`AwAccent.dividerHex` — desaturated, holds the 1.4.11 floor). Neutral
        // gray here read as an OS window-chrome seam, worst in Latte.
        return Color.awesoMux.dividerAccent(accentResolver.accent, focused: isInteractionFocused)
    }

    private var accessibilityLabel: String {
        switch orientation {
        case .vertical:
            "Vertical pane divider"
        case .horizontal:
            "Horizontal pane divider"
        }
    }

    private var cursor: NSCursor {
        switch orientation {
        case .vertical:
            NSCursor.resizeLeftRight
        case .horizontal:
            NSCursor.resizeUpDown
        }
    }
}
