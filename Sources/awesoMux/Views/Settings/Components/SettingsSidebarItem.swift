import DesignSystem
import SwiftUI

/// Row in the Settings sidebar. Renders with no list chrome, active-state
/// accent rail, hover background, and accent glow that scales with the
/// user-configured glow strength via the standard `awGlow` modifier.
struct SettingsSidebarItem<Section: Hashable>: View {
    let section: Section
    let title: String
    let systemImage: String
    @Binding var selection: Section
    @Environment(\.awAccent) private var accentResolver

    @State private var isHovered = false

    private var isActive: Bool { selection == section }

    private var accentColor: Color { Color.awesoMux.accent(accentResolver.accent) }
    private var accentGlowColor: Color { Color.awesoMux.accentGlow(accentResolver.accent) }

    var body: some View {
        Button {
            selection = section
        } label: {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .regular))
                    .frame(width: 16)
                    .foregroundStyle(isActive ? accentColor : Color.awesoMux.railText)
                    .accessibilityHidden(true)

                Text(title)
                    .awFont(AwFont.Interface.label)
                    .foregroundStyle(isActive ? Color.awesoMux.text : Color.awesoMux.railText)
                    .multilineTextAlignment(.leading)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(background)
            .overlay(alignment: .leading) { activeRail }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel(title)
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
    }

    @ViewBuilder
    private var background: some View {
        if isActive {
            RoundedRectangle(cornerRadius: AwRadius.button)
                .fill(Color.awesoMux.surface.active)
        } else if isHovered {
            RoundedRectangle(cornerRadius: AwRadius.button)
                .fill(Color.awesoMux.surface.hover)
        } else {
            Color.clear
        }
    }

    @ViewBuilder
    private var activeRail: some View {
        if isActive {
            RoundedRectangle(cornerRadius: 1)
                .fill(accentColor)
                .frame(width: 2)
                .padding(.vertical, 6)
                .offset(x: -1)
                .awGlow(color: accentGlowColor, radius: 8)
        }
    }
}
