import DesignSystem
import SwiftUI

/// Give the traffic lights their own row (ADR-0032) so panel content can
/// use its normal leading padding. Reserve the wordmark for main windows
/// and Settings.
///
/// These panels open at a fixed anchor and dismiss on resign-key.
/// Leave dragging disabled here and via `isMovableByWindowBackground`.
struct FloatingPanelTitlebar: View {
    let title: String
    /// Optional description of what the panel is for. It rides with the title
    /// because this band is where the panel's identity now lives — the hosts
    /// dropped their own container labels to stop VoiceOver announcing the
    /// panel name twice, and a hint has to accompany a label to be read.
    var hint: String?

    var body: some View {
        NativeTitlebar { native in
            HStack(spacing: 0) {
                Text(title)
                    .awFont(AwFont.Mono.meta)
                    // `text3` falls below AA on the Latte titlebar gradient.
                    .foregroundStyle(Color.awesoMux.titlebarText)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.leading, native.leadingInset)
            .padding(.trailing, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.awesoMux.border2)
                .frame(height: 0.5)
        }
        // Give the Headings rotor a destination even before a cheatsheet
        // search finds a match. Leave the host unlabeled so VoiceOver does
        // not repeat the title on entry. AppKit announces `panel.title`
        // separately on window focus.
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityHint(hint ?? "")
        .accessibilityAddTraits(.isHeader)
    }
}
