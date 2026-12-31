import Foundation
import SwiftUI

public enum AwAgentIcon: Sendable, Equatable, Hashable {
    case claude
    case codex
    case openCode
    case piAgent
    case grok
    case antigravity
    case hermes
    case generic
    case shell
}

public struct AgentTile: View, Equatable {
    public enum BadgeStyle: Sendable, Equatable {
        case full  // glyph-per-state except idle, which has no badge
        case collapsed  // dot-only except needs/error; no badge when idle
    }

    private let agent: AwAgentIcon
    private let state: AwState
    private let size: CGFloat
    private let badgeStyle: BadgeStyle

    public init(agent: AwAgentIcon, state: AwState, size: CGFloat = 32, badgeStyle: BadgeStyle = .full) {
        self.agent = agent
        self.state = state
        self.size = size
        self.badgeStyle = badgeStyle
    }

    // Equatable conformance lets SwiftUI skip re-rendering identical tiles when
    // an unrelated session updates — the dominant sidebar perf win at scale.
    // `nonisolated` because Equatable.== is not main-actor; the compared fields
    // are all value-type Sendable.
    public nonisolated static func == (lhs: AgentTile, rhs: AgentTile) -> Bool {
        lhs.agent == rhs.agent && lhs.state == rhs.state && lhs.size == rhs.size && lhs.badgeStyle == rhs.badgeStyle
    }

    public var body: some View {
        tileBody
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.accessibilityLabel(agent: agent, state: state))
    }

    public static func accessibilityLabel(
        agent: AwAgentIcon,
        state: AwState,
        bundle: Bundle = .main,
        locale: Locale = .current
    ) -> String {
        let agent = agent.localizedAccessibilityName(bundle: bundle, locale: locale)
        let state = state.localizedLabel(bundle: bundle, locale: locale)
        let format = String(
            localized: "%1$@, %2$@",
            bundle: bundle,
            locale: locale,
            comment: "VoiceOver label for an agent tile. Arguments are the agent name and state."
        )
        return String(format: format, locale: locale, arguments: [agent, state])
    }

    public nonisolated static func showsStatusBadge(for state: AwState, style: BadgeStyle) -> Bool {
        switch style {
        case .full:
            state != .idle
        case .collapsed:
            CollapsedStatusBadge.resolve(for: state) != nil
        }
    }

    @ViewBuilder
    private var tileBody: some View {
        switch badgeStyle {
        case .full:
            // Expanded rows / peek card: the badge overflows into a 5pt
            // bottom-right margin via a top-left-pinned frame. The icon sits at
            // the row's leading edge so the asymmetry is invisible there.
            ZStack(alignment: .bottomTrailing) {
                tileSquare
                if Self.showsStatusBadge(for: state, style: badgeStyle) {
                    AgentStatusBadge(state, style: badgeStyle)
                        .offset(x: 3, y: 3)
                }
            }
            .frame(width: size + 5, height: size + 5, alignment: .topLeading)
        case .collapsed:
            // Collapsed rail: the tile fills its own size×size footprint so it
            // sits CONCENTRIC with the row's centered selection border. The badge
            // tucks INWARD (negative offset) so it overlaps the tile's straight-
            // edge fill rather than floating over the rounded-corner notch /
            // poking past the 40pt rail edge — the outward `+1,+1` read as a
            // clipped badge hanging off the corner.
            ZStack(alignment: .bottomTrailing) {
                tileSquare
                if Self.showsStatusBadge(for: state, style: badgeStyle) {
                    AgentStatusBadge(state, style: badgeStyle)
                        .offset(x: -2, y: -2)
                }
            }
            .frame(width: size, height: size)
        }
    }

    private var tileSquare: some View {
        RoundedRectangle(cornerRadius: size * 0.22)
            .fill(tileFill)
            .overlay {
                RoundedRectangle(cornerRadius: size * 0.22)
                    .strokeBorder(Color.awesoMux.text.opacity(0.22), lineWidth: 1)
            }
            .frame(width: size, height: size)
            .overlay {
                glyph
            }
    }

    // Glyph shape and hue identify the agent on a shared background.
    private var tileFill: Color {
        Color.awesoMux.surface.elevated
    }

    // Shared stroke for every drawn glyph — the family rule that makes five
    // marks read as one set. Scales with tile size so 18/32/48px stay balanced.
    private var glyphStroke: StrokeStyle {
        StrokeStyle(lineWidth: size * 0.053, lineCap: .round, lineJoin: .round)
    }

    @ViewBuilder
    private var glyph: some View {
        switch agent {
        case .claude:
            ClaudeGlyph()
                .foregroundStyle(Color.awesoMux.peach)
                .frame(width: size * 0.55, height: size * 0.55)
        case .codex:
            CodexGlyph()
                .stroke(Color.awesoMux.lavender, style: glyphStroke)
                .frame(width: size * 0.55, height: size * 0.55)
        case .openCode:
            OpenCodeGlyph()
                .stroke(Color.awesoMux.sky, style: glyphStroke)
                .frame(width: size * 0.55, height: size * 0.55)
        case .piAgent:
            Text(verbatim: "π")
                .font(.system(size: size * 0.5, weight: .semibold))
                .foregroundStyle(Color.awesoMux.mauve)
        case .grok:
            GrokGlyph()
                .stroke(Color.awesoMux.green, style: glyphStroke)
                .frame(width: size * 0.55, height: size * 0.55)
        case .antigravity:
            AntigravityGlyph()
                .stroke(Color.awesoMux.sapphire, style: glyphStroke)
                .frame(width: size * 0.55, height: size * 0.55)
        case .hermes:
            HermesGlyph()
                .stroke(Color.awesoMux.yellow, style: glyphStroke)
                .frame(width: size * 0.55, height: size * 0.55)
        case .generic:
            GenericAgentGlyph()
                .stroke(Color.awesoMux.teal, style: glyphStroke)
                .frame(width: size * 0.55, height: size * 0.55)
        case .shell:
            ShellGlyph()
                .stroke(Color.awesoMux.text, style: glyphStroke)
                .frame(width: size * 0.52, height: size * 0.52)
        }
    }
}

private struct AgentStatusBadge: View {
    private let state: AwState
    private let style: AgentTile.BadgeStyle

    init(_ state: AwState, style: AgentTile.BadgeStyle = .full) {
        self.state = state
        self.style = style
    }

    var body: some View {
        Group {
            switch style {
            case .full:
                fullBadge
            case .collapsed:
                collapsedBadge
            }
        }
        .accessibilityHidden(true)
    }

    // MARK: - Full badge (expanded rows, peek card)

    @ViewBuilder
    private var fullBadge: some View {
        ZStack {
            Circle()
                .fill(background)
                .overlay {
                    Circle()
                        .stroke(Color.awesoMux.surface.sidebar, lineWidth: 1.5)
                }
                .frame(width: 14, height: 14)

            content
        }
    }

    @ViewBuilder
    private var content: some View {
        let glyph = AwStateGlyph.resolve(for: state)
        switch glyph {
        case .attention:
            Text(glyph.text ?? "")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(glyph.badgeForeground)
        case .error:
            Text(glyph.text ?? "")
                .font(.system(size: 8, weight: .bold, design: .monospaced))
                .foregroundStyle(glyph.badgeForeground)
        case .checkmark:
            Image(systemName: "checkmark")
                .font(.system(size: 7.5, weight: .bold))
                .foregroundStyle(glyph.badgeForeground)
        case .outputDot:
            Circle()
                .fill(glyph.badgeForeground)
                .frame(width: 5, height: 5)
        case .pause:
            // Pause and play must remain distinguishable without color (see AwStateGlyph.text).
            Image(systemName: "pause.fill")
                .font(.system(size: 6, weight: .bold))
                .foregroundStyle(glyph.badgeForeground)
        case .play:
            // `running`'s solid fill (`Color.awesoMux.status.running`) holds the
            // same 3:1 WCAG 1.4.11 non-text floor `onLoud` already
            // guarantees for every other solid-fill state — theme text
            // collapsed to 1.31:1 in mocha (functionally invisible). Same
            // fix class as `waiting`'s sky→blue swap, INT-331. See INT-361.
            Image(systemName: "play.fill")
                .font(.system(size: 6, weight: .bold))
                .foregroundStyle(glyph.badgeForeground)
        case .spinner:
            Circle()
                .trim(from: 0.18, to: 1)
                .stroke(glyph.badgeForeground, style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                .frame(width: 8, height: 8)
        case .dot:
            Circle()
                .fill(glyph.badgeForeground)
                .frame(width: 4.5, height: 4.5)
        }
    }

    private var background: Color {
        switch state {
        case .needs:
            Color.awesoMux.status.needs
        case .error:
            Color.awesoMux.status.error
        case .done:
            Color.awesoMux.status.done
        case .output:
            Color.awesoMux.status.output
        case .waiting:
            Color.awesoMux.status.waiting
        case .running:
            Color.awesoMux.status.running
        case .thinking:
            Color.awesoMux.surface.chrome2
        case .idle:
            Color.awesoMux.surface.elevated
        }
    }

    // MARK: - Collapsed badge (60px rail) — dot-only, except needs/error glyph; idle = no badge

    /// 13pt filled circle with sidebar-coloured stroke — shared by `.dot` and `.glyph` branches.
    private var collapsedCircle: some View {
        Circle()
            .fill(state.color)
            .overlay {
                Circle()
                    .stroke(Color.awesoMux.surface.sidebar, lineWidth: 1.5)
            }
            .frame(width: 13, height: 13)
    }

    @ViewBuilder
    private var collapsedBadge: some View {
        switch CollapsedStatusBadge.resolve(for: state) {
        case .none:
            EmptyView()
        case .glyph(let glyph):
            ZStack {
                collapsedCircle
                Text(glyph.rawValue)
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color.awesoMux.status.onLoud)
            }
        case .dot:
            collapsedCircle
        }
    }
}

public extension AwAgentIcon {
    func localizedAccessibilityName(
        bundle: Bundle = .main,
        locale: Locale = .current
    ) -> String {
        switch self {
        case .claude:
            "Claude"
        case .codex:
            "Codex"
        case .openCode:
            "OpenCode"
        case .piAgent:
            "Pi"
        case .grok:
            "Grok"
        case .antigravity:
            "Antigravity"
        case .hermes:
            "Hermes"
        case .generic:
            String(
                localized: "Agent",
                bundle: bundle,
                locale: locale,
                comment: "Generic name for a non-integrated coding agent in an accessibility label."
            )
        case .shell:
            String(
                localized: "Shell",
                bundle: bundle,
                locale: locale,
                comment: "Generic agent name for a plain shell in an accessibility label."
            )
        }
    }
}
