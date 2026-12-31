import DesignSystem
import SwiftUI

/// Section block in a Settings pane. Numbered kicker (`01`), large title,
/// optional subtitle, then a content slot for `SettingsField` rows.
/// Pass app copy as `String(localized:comment:)` at its definition so the
/// catalog extractor sees it. Keep user-authored names and commands verbatim.
struct SettingsSection<Content: View>: View {
    let index: Int?
    let title: String
    var subtitle: String?
    var badge: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let index {
                Text(kickerText(index))
                    .awFont(AwFont.Mono.kicker)
                    .tracking(1)
                    .textCase(.uppercase)
                    .foregroundStyle(Color.awesoMux.railText)
                    .padding(.bottom, 6)
                    .accessibilityHidden(true)
            }

            HStack(spacing: 8) {
                Text(title)
                    .awFont(AwFont.Interface.title)
                    .foregroundStyle(Color.awesoMux.text)
                    .accessibilityAddTraits(.isHeader)

                if let badge {
                    Text(badge)
                        .awFont(AwFont.Mono.meta)
                        .foregroundStyle(Color.awesoMux.kbdText)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.awesoMux.surface.elevated, in: Capsule())
                        .overlay { Capsule().stroke(Color.awesoMux.border, lineWidth: 0.5) }
                }
            }

            if let subtitle {
                Text(subtitle)
                    .awFont(AwFont.Interface.meta)
                    .foregroundStyle(Color.awesoMux.railText)
                    .padding(.top, 4)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 0) {
                content
            }
            .padding(.top, 18)
        }
        .padding(.bottom, AwSpacing.sectionGap)
        .accessibilityElement(children: .contain)
    }

    private func kickerText(_ index: Int) -> String {
        // Clamp to 0...99 so `%02d` always renders as a two-character kicker.
        let clamped = min(max(index, 0), 99)
        return String(format: "%02d", clamped)
    }
}
