import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import Foundation
import SwiftUI

extension SidebarSessionTile {

    @ViewBuilder
    func locationMetadata(location: SidebarSessionLocation) -> some View {
        if location.kind == .remote {
            Image(systemName: "network")
                .awFont(AwFont.Mono.meta)
                .foregroundStyle(Color.awesoMux.text)
                .accessibilityHidden(true)
        }

        locationText(location: location)
            .awFont(AwFont.Mono.meta)
            .lineLimit(1)
    }

    private func locationText(location: SidebarSessionLocation) -> Text {
        // Keep sidebar row metadata on the primary text token. In Latte,
        // `text2` (subtext0) does not clear AA even against the untinted
        // elevated surface; hierarchy here comes from font/position, not a
        // lower-contrast color.
        let displayText = location.displayText
        if let match, match.field == .location {
            return Text(highlighted(displayText, ranges: match.ranges, base: Color.awesoMux.text))
        }
        return Text(displayText)
            .foregroundStyle(Color.awesoMux.text)
    }

    func highlighted(
        _ source: String,
        ranges: [Range<String.Index>],
        base: Color
    ) -> AttributedString {
        var attr = AttributedString(source)
        attr.foregroundColor = base
        for range in ranges {
            guard let lower = AttributedString.Index(range.lowerBound, within: attr),
                let upper = AttributedString.Index(range.upperBound, within: attr)
            else {
                // Range provenance and AttributedString construction agree on
                // the same backing string today; if this ever fires we've
                // broken that contract and want the signal in development.
                assertionFailure("Highlight range out of AttributedString bounds — provenance broke.")
                continue
            }
            attr[lower..<upper].inlinePresentationIntent = .stronglyEmphasized
        }
        return attr
    }

    @ViewBuilder
    var activeRail: some View {
        // Decorative chrome, not the load-bearing selection cue. The rail uses
        // the bright `tint.hue` (not the contrast-tuned `borderHue`), so in Latte
        // it can sit below 3:1 against the sidebar for some accents — that's fine.
        // WCAG 1.4.11 is carried by `tileBorder`; do not "fix" the rail to match.
        let isHighContrast = contrast == .increased
        // Collapsed selection is carried by the thickened tinted border ring
        // (tileBorder), so the rail bar is expanded-only — no empty collapsed
        // branch.
        if isActive, displayMode != .collapsed {
            RoundedRectangle(cornerRadius: 2)
                .fill(tint.hue)
                .frame(width: isHighContrast ? 5 : 4)
                .padding(.vertical, isHighContrast ? 6 : 8)
                .offset(x: -1)
                .awGlow(color: tint.hue.opacity(0.7), radius: 5)
        }
    }

    @ViewBuilder
    var closeButton: some View {
        if displayMode == .expanded {
            SidebarCloseButton(onClose: onClose)
                .padding(.trailing, 10)
        }
    }

    @ViewBuilder
    var jumpNumberOverlay: some View {
        if jumpNumberDisplay == .overlay,
            let jumpIndex,
            (1...9).contains(jumpIndex)
        {
            // Fill the whole tile footprint with a near-opaque scrim that
            // matches the tile-background shape, so the digit cleanly REPLACES
            // the icon during ⌘-hold instead of floating translucently over it
            // (the icon was poking out past a smaller 32pt translucent box).
            RoundedRectangle(cornerRadius: AwRadius.panel)
                .fill(Color.awesoMux.surface.elevated.opacity(0.97))
                .overlay {
                    Text("\(jumpIndex)")
                        .font(.system(size: 16, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.awesoMux.text)
                }
                .transition(reduceMotion ? .identity : .opacity)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    var jumpNumberBelow: some View {
        if jumpNumberDisplay == .belowTile,
            let jumpIndex,
            (1...9).contains(jumpIndex)
        {
            Text("\(jumpIndex)")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                // railText (not text2/text3): the digit is small and functional
                // on the mantle rail, so it needs to clear AA in both themes.
                // Stock text2 is 4.06:1 in Latte.
                .foregroundStyle(Color.awesoMux.railText)
                .frame(maxWidth: .infinity)
                .multilineTextAlignment(.center)
                .accessibilityHidden(true)
        }
    }

    private var jumpNumberDisplay: JumpNumberDisplay {
        JumpNumberDisplay.resolve(
            collapsed: displayMode == .collapsed,
            alwaysOn: alwaysShowJumpNumbers,
            commandHeld: isCommandKeyHeld
        )
    }

    var tileBackground: some View {
        RoundedRectangle(cornerRadius: AwRadius.panel)
            .fill(Color.awesoMux.surface.elevated)
            .overlay {
                RoundedRectangle(cornerRadius: AwRadius.panel)
                    .fill(Color.awesoMux.surface.hover.opacity(isHovered && !isActive ? 1 : 0))
            }
    }

    func tileBorder(rollup: SessionAgentRollup) -> some View {
        // Active selection must present a 3:1 non-text cue (WCAG 1.4.11) in
        // BOTH contrast modes: the glow is dropped under increased contrast
        // (see AwGlowModifier) and the tint rail is decorative chrome, so the
        // border carries selection on its own. `border`/`border2` are
        // `text.opacity(…)` and top out ~1.4:1 against the tile interior — the
        // opaque divider tokens are the ones measured to clear 3:1 (INT-299).
        // Idle tiles stay on the quiet `border`: the default state needs no
        // state cue, only the active/needs states do.
        //
        // The active border carries the workspace tint via `tintBorder`, which
        // is contrast-tuned per theme. Increased-contrast keeps the measured
        // gray `dividerHoverHC` by default: that path deliberately strips
        // decoration (glow is already dropped) to maximize legibility, and the
        // gray is the value verified for the 2pt HC stroke. See INT-490.
        // `tintedHighContrast` (INT-645) opts back into the tinted border under
        // HC — safe because `tintBorder` tokens are tuned to clear the
        // same 3:1 non-text cue.
        let isHighContrast = contrast == .increased
        let needsAttention = rollup.state.awState == .needs
        let strokeColor: Color = {
            if needsAttention && !isActive {
                return Color.awesoMux.status.needs.opacity(isHighContrast ? 0.95 : 0.50)
            }
            if isActive {
                return isHighContrast && !tintedHighContrast ? Color.awesoMux.dividerHoverHC : tint.borderHue
            }
            if isHighContrast {
                // Resting HC border clears 3:1 on the resting tile, but Latte
                // drops to 2.84:1 once surface.hover composites under it.
                // Hovered HC tiles step up to dividerHoverHC (3.59:1); active
                // already uses that token at a thicker stroke. See INT-480.
                return isHovered ? Color.awesoMux.dividerHoverHC : Color.awesoMux.dividerRestHC
            }
            return Color.awesoMux.border
        }()
        let lineWidth: CGFloat = {
            if isActive {
                if isHighContrast { return 2.0 }
                return 1.5
            }
            return isHighContrast ? 1.0 : 0.5
        }()
        // A color-independent cue for the unselected needs row: peach can also
        // be an explicit workspace tint, so a solid peach border would still
        // collide with a peach selection. Dashing never matches the solid
        // selection stroke, and survives the collapsed rail (INT-287) where the
        // rail/glow that otherwise disambiguates is gone. See INT-491.
        // Dash lengths were tuned on screen.
        let needsDash: [CGFloat] = [3, 2]
        let strokeStyle =
            needsAttention && !isActive
            ? StrokeStyle(lineWidth: lineWidth, dash: needsDash)
            : StrokeStyle(lineWidth: lineWidth)
        return RoundedRectangle(cornerRadius: AwRadius.panel)
            .strokeBorder(strokeColor, style: strokeStyle)
    }

    var promotionPulseOverlay: some View {
        RoundedRectangle(cornerRadius: AwRadius.panel)
            .inset(by: 2)
            .stroke(
                Color.awesoMux.peach.opacity(promotionPulseIsBright ? 0.9 : 0),
                lineWidth: promotionPulseIsBright ? 2 : 0
            )
            .awGlow(
                color: Color.awesoMux.peach.opacity(promotionPulseIsBright ? 0.55 : 0),
                radius: promotionPulseIsBright ? 10 : 0
            )
    }

    var promotedInsertionTransition: AnyTransition {
        guard isPromotedInsertion, !reduceMotion else {
            return .identity
        }
        return .asymmetric(
            insertion: .move(edge: .trailing).combined(with: .opacity),
            removal: .identity
        )
    }
}

extension SidebarSessionTile {

    func updatePromotionPulse(active: Bool) {
        // Cancel any in-flight fade-out first: an inactive->active flip (or a
        // reuse of this row) must not have a stale hold-then-dim task fire
        // later and blank a pulse that's meant to be lit.
        promotionPulseTask?.cancel()
        promotionPulseTask = nil

        let motion = FloatingPanelPromotionMotion.resolved(reduceMotion: reduceMotion)

        guard active else {
            if reduceMotion {
                promotionPulseIsBright = false
            } else {
                withAnimation(.easeOut(duration: motion.pulseOutDuration)) {
                    promotionPulseIsBright = false
                }
            }
            return
        }

        if reduceMotion {
            promotionPulseIsBright = true
            return
        }

        withAnimation(.easeOut(duration: motion.pulseInDuration)) {
            promotionPulseIsBright = true
        }
        promotionPulseTask = Task { @MainActor in
            try? await ContinuousClock().sleep(for: .seconds(motion.pulseInDuration))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: motion.pulseOutDuration)) {
                promotionPulseIsBright = false
            }
        }
    }

    func rowAccessibilityLabel(
        location: SidebarSessionLocation,
        rollup: SessionAgentRollup
    ) -> String {
        var parts = [
            Self.workspaceIdentityAccessibilityLabel(
                session: session,
                rollup: rollup,
                title: accessibilityTitleOverride
            ),
            locationAccessibilityLabel(location: location),
        ]

        if session.layout.visiblePaneCount > 1 {
            parts.append(LocalizedPluralStrings.sidebarPanes(count: session.layout.visiblePaneCount))
        }

        if rollup.unreadTotal > 0 {
            parts.append(LocalizedPluralStrings.sidebarNotifications(count: rollup.unreadTotal))
        }

        if hasBackgroundedFloatingWork {
            parts.append("backgrounded floating panel running")
        }

        if session.notificationsMuted {
            parts.append(
                String(
                    localized: "notifications muted",
                    comment: "Accessibility label fragment for a sidebar workspace whose macOS notifications are muted."
                ))
        }

        return parts.joined(separator: ", ")
    }

    /// `title` overrides the session's own title with the live one when a
    /// channel is available — VoiceOver must hear the title the row shows, not
    /// the one the last `groups` publish left behind. The synthetic-title
    /// localization path stays on `session` for callers that pass nil.
    static func workspaceIdentityAccessibilityLabel(
        session: TerminalSession,
        rollup: SessionAgentRollup,
        title: String? = nil,
        bundle: Bundle = .main,
        locale: Locale = .current
    ) -> String {
        SidebarVisibleRows.workspaceAccessibilityLabel(
            title: [session.emoji, title ?? session.displayTitle(bundle: bundle, locale: locale)]
                .compactMap { $0 }.joined(separator: " "),
            agentKind: rollup.winningAgentKind,
            state: rollup.state,
            bundle: bundle,
            locale: locale
        )
    }

    private func locationAccessibilityLabel(location: SidebarSessionLocation) -> String {
        let label = location.accessibilityLabel
        guard let duplicateDisambiguation else {
            return label
        }

        return "\(label), \(duplicateDisambiguation.accessibilitySuffix)"
    }

    var rowAccessibilityValue: String {
        let position = "Workspace \(indexInGroup + 1) of \(sessionCountInGroup)"
        guard let originGroupPhrase else {
            return position
        }
        // The accessibility VALUE is the origin's carrier, not the section's
        // `.help()` tooltip: `help(_:)` sets an accessibility hint as well as a
        // help tag, and a hint is suppressible in VoiceOver's verbosity settings
        // and is meant for "how to operate", not identity. Those call sites
        // clear their hint so a lifted row does not say its origin twice in two
        // wordings. The caller owns the value's wording — each synthetic section
        // names its own reason for lifting the row.
        return position + ", " + originGroupPhrase
    }

    func paneJumpActionLabel(_ item: PanePeekItem) -> String {
        var parts = [
            String(
                localized: "Jump to \(item.destinationLabel)",
                comment: "VoiceOver action that focuses a pane or shell tab. The placeholder names the pane or tab."
            ),
            item.agentShortName, item.state.label,
        ]
        if let remoteHost = item.remoteHost {
            parts.append(
                String(
                    localized: "remote on \(remoteHost)",
                    comment: "VoiceOver action fragment naming the remote host for a pane."
                )
            )
        }
        if item.unread > 0 {
            parts.append(LocalizedPluralStrings.sidebarNotifications(count: item.unread))
        }
        if item.isActive {
            parts.append("active pane")
        }
        return parts.joined(separator: ", ")
    }
}
