import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI
import os

// MARK: - AllCommentsResolvedNotice

/// A quiet floating confirmation shown above the send bar when a document's last
/// comment is resolved (INT-683). Deliberately understated — a checkmark and a
/// short phrase in the secondary text color, not an accent-tinted banner: this
/// is a calm "you're done here", not a celebration or a call to action. Sized to
/// a fixed 24pt toast so it reads as a distinct transient object floating over
/// the pane, not chrome that reflows the button row.
struct AllCommentsResolvedNotice: View {
    static let label = String(
        localized: "All comments resolved",
        comment: "Quiet floating confirmation above the document send bar when the last comment is resolved"
    )
    let onDismiss: () -> Void

    var body: some View {
        Button(action: onDismiss) {
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle")
                    .foregroundStyle(Color.awesoMux.text2)
                    .accessibilityHidden(true)
                Text(Self.label)
                    .font(AwFont.mono(.meta))
                    .foregroundStyle(Color.awesoMux.text2)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.awesoMux.surface.chrome2)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.awesoMux.border2, lineWidth: 1)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .shadow(color: .black.opacity(0.35), radius: 9, y: 6)
        .accessibilityLabel(Text(Self.label))
        .accessibilityHint("Dismisses this message")
    }
}

// MARK: - DocumentPaneChrome

/// Shared chrome styling for the document pane's title bar and send bar so both
/// read as the same surface with a single hairline separating them from the body.
enum DocumentPaneChrome {
    static var barBackground: some View {
        barBackground(edge: .bottom)
    }

    static func barBackground(edge: VerticalEdge) -> some View {
        Color.awesoMux.surface.chrome
            .overlay(alignment: edge == .bottom ? .bottom : .top) {
                Rectangle()
                    .fill(Color.awesoMux.border2)
                    .frame(height: 0.5)
            }
    }
}

// MARK: - SendToAgentButton

/// A first-responder-safe, prominent "Send to {Agent}" call-to-action for the
/// document pane's bottom bar. Uses the same `NSButton` + `refusesFirstResponder =
/// true` pattern as `PaneCloseButton` so clicking it cannot steal focus from the
/// sibling terminal surface (the split-collapse blank-surface bug) — a
/// SwiftUI `Button` would, which is why this stays AppKit.
///
/// Styling — an outline ("ghost") button: accent border + accent text/glyph over a
/// faint accent-tinted fill, matching the comment pills. White text on the bright
/// accent fill failed WCAG contrast badly (white on Mocha Mauve #cba6f7 ≈ 1.9:1);
/// accent-on-dark clears it comfortably (~8:1) and reads the same in both themes.
///
/// Two AppKit-specific choices:
///   • The fill/border are painted on the button's own layer, NOT via `bezelColor`
///     on a system-bordered button. A bordered button renders an "inactive"
///     appearance when its window isn't key, so the CTA would visibly dim whenever
///     awesoMux lost focus — wrong for a primary action. Layer colors are constant.
///   • The paperplane is an inline attachment inside the title rather than the
///     button's `image` with `.imageLeading`. On a full-width button, `.imageLeading`
///     pins the glyph to the far edge while the title centers, drifting them apart;
///     folding the glyph into the attributed title centers icon+text as one unit.
struct SendToAgentButton: NSViewRepresentable {
    /// What this instance of the bar's one call-to-action does. Only the glyph
    /// and the non-visual copy differ, so the two purposes share the button
    /// rather than forking a second `NSViewRepresentable` with the same
    /// focus-safety, layer-color, and inline-attachment reasoning to maintain.
    enum Purpose {
        case sendToAgent
        case copyForCodex
        case resumeSession
        case refreshBranchChanges
        case refreshRemoteSnapshot

        var symbolName: String {
            switch self {
            case .sendToAgent: "paperplane.fill"
            case .copyForCodex: "doc.on.doc"
            case .resumeSession: "play.fill"
            case .refreshBranchChanges, .refreshRemoteSnapshot: "arrow.clockwise"
            }
        }

        /// Spoken and tooltip copy for the enabled state.
        var affordanceDescription: String {
            switch self {
            case .copyForCodex:
                String(
                    localized: "opens a prompt to copy and paste into Codex when ready",
                    comment: "Accessibility and tooltip description of the Codex clipboard handoff")
            case .sendToAgent:
                String(
                    localized: "sends your review comments to this document's terminal",
                    comment: "Accessibility/tooltip phrase describing what the document send button does"
                )
            case .resumeSession:
                String(
                    localized:
                        "pastes this session's resume command into the terminal without running it",
                    comment: "Accessibility/tooltip phrase describing what the transcript resume button does"
                )
            case .refreshBranchChanges:
                String(
                    localized: "re-runs the branch comparison for this tab's terminal",
                    comment: "Accessibility/tooltip phrase describing what the branch changes refresh button does"
                )
            case .refreshRemoteSnapshot:
                String(
                    localized: "re-fetches this remote Markdown file over SSH",
                    comment:
                        "Accessibility/tooltip phrase describing what the remote Markdown Refresh button does"
                )
            }
        }

        /// Visible text while an attempt is in flight, when the busy state
        /// needs a signal that is not just color. The button otherwise only
        /// dims, which is exactly how a disabled button looks (WCAG 1.4.1); the
        /// failure state already sets the precedent of a shape change, and this
        /// is the same idea for text. Nil keeps the resting title.
        var busyTitle: String? {
            switch self {
            case .refreshRemoteSnapshot:
                String(
                    localized: "Refreshing…",
                    comment:
                        "Button title on a remote Markdown snapshot tab while a refresh is fetching over SSH"
                )
            case .sendToAgent, .copyForCodex, .resumeSession, .refreshBranchChanges:
                nil
            }
        }

        /// Spoken copy while an attempt is in flight. Per purpose: the busy
        /// state is the one label that names what the button is actually
        /// waiting on, so a shared sentence speaks the wrong thing on every
        /// purpose but the one it was written for.
        var busyDescription: String {
            switch self {
            case .copyForCodex:
                String(localized: "copying", comment: "Accessibility phrase while copying a Codex prompt")
            case .sendToAgent:
                // Send is never busy today — `isBusy` is left at its default at
                // that call site, because the compose sheet, not the button,
                // owns the wait. Kept exhaustive rather than fatal so a future
                // busy Send speaks something honest instead of trapping.
                String(
                    localized: "sending",
                    comment: "Accessibility phrase while the document send button is mid-send"
                )
            case .resumeSession:
                String(
                    localized: "checking this session's log",
                    comment: "Accessibility phrase while a Resume attempt probes the provider's session log"
                )
            case .refreshBranchChanges:
                String(
                    localized: "re-running the comparison",
                    comment: "Accessibility phrase while a branch changes Refresh is re-running git"
                )
            case .refreshRemoteSnapshot:
                String(
                    localized: "re-fetching remote Markdown",
                    comment: "Accessibility phrase while a remote Markdown Refresh is fetching over SSH"
                )
            }
        }
    }

    var purpose: Purpose = .sendToAgent
    let title: String
    let failed: Bool
    /// The typed reason the last attempt failed, when the caller has one.
    /// Without it a failure speaks the generic "terminal isn't running", which
    /// is the wrong sentence for most Resume denials.
    var failureDescription: String?
    /// An attempt is in flight. Disables the button so a second click cannot
    /// stage the payload twice while the first is still probing.
    var isBusy: Bool = false
    let unavailableDescription: String?
    let action: () -> Void

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton()
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.imagePosition = .noImage
        button.refusesFirstResponder = true
        button.setButtonType(.momentaryChange)
        button.wantsLayer = true
        button.layer?.cornerRadius = 6
        button.layer?.borderWidth = 1
        // masksToBounds so the corner radius actually clips the border + fill.
        button.layer?.masksToBounds = true
        button.target = context.coordinator
        button.action = #selector(Coordinator.fire)
        return button
    }

    func updateNSView(_ nsView: NSButton, context: Context) {
        context.coordinator.action = action
        let isEnabled = unavailableDescription == nil
        nsView.isEnabled = isEnabled && !isBusy
        let showsFailure = failed && isEnabled
        let accent = NSColor(isEnabled ? (showsFailure ? Color.awesoMux.peach : Color.awesoMux.mauve) : Color.awesoMux.text2)
        nsView.layer?.backgroundColor = accent.withAlphaComponent(0.15).cgColor
        nsView.layer?.borderColor = accent.cgColor
        // The failed state also swaps the glyph (paperplane → warning triangle):
        // the hue shift alone is a color-only signal that colorblind users can't
        // perceive (WCAG 1.4.1), and this button can't be keyboard-focused for
        // the tooltip.
        nsView.attributedTitle = Self.makeTitle(
            isBusy ? (purpose.busyTitle ?? title) : title,
            color: accent,
            symbolName: showsFailure ? "exclamationmark.triangle.fill" : purpose.symbolName
        )
        // Reflect the failure state in the label too — color + tooltip alone aren't
        // conveyed to VoiceOver, so failure would otherwise be invisible to it.
        nsView.setAccessibilityLabel(
            unavailableDescription.map {
                String(
                    localized: "\(title) — unavailable: \($0)",
                    comment: "Accessibility label for the document send button when its target is ineligible"
                )
            }
                ?? (failed
                    ? String(
                        localized: "\(title) — unavailable: \(failureDescription ?? Self.genericFailureDescription)",
                        comment: "Accessibility label for the send button after an attempt failed, naming the reason"
                    )
                    : isBusy
                        ? String(
                            localized: "\(title) — \(purpose.busyDescription)",
                            comment: "Accessibility label for the send bar button while its attempt is in flight"
                        )
                        : String(
                            localized: "\(title) — \(purpose.affordanceDescription)",
                            comment: "Accessibility label for the document send bar's call-to-action button"
                        ))
        )
        nsView.toolTip =
            unavailableDescription
            ?? (failed
                ? (failureDescription ?? Self.genericFailureTooltip)
                : String(
                    localized: "\(title) — \(purpose.affordanceDescription)",
                    comment: "Tooltip for the document send bar's call-to-action button"
                ))
    }

    /// The Send path has no typed reason to offer, so it keeps the original
    /// copy; Resume passes its own and never reaches these.
    private static var genericFailureDescription: String {
        String(
            localized: "this document's terminal isn't running",
            comment: "Fallback reason phrase for the send button when no typed failure reason is available"
        )
    }

    private static var genericFailureTooltip: String {
        String(
            localized: "This document's terminal isn't available — reopen the document from a running terminal to reconnect",
            comment: "Tooltip for the send button when its terminal is gone"
        )
    }

    /// Builds a centered "✈ Send to Agent" title with the glyph as an inline,
    /// vertically-centered attachment so it sits right beside the text, both
    /// tinted `color`. The failed state swaps the paperplane for a warning
    /// triangle so failure has a shape, not just a hue.
    private static func makeTitle(
        _ text: String,
        color: NSColor,
        symbolName: String
    ) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let result = NSMutableAttributedString()

        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        if let glyph = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfig)
        {
            let attachment = NSTextAttachment()
            attachment.image = glyph
            // Center the glyph on the text's cap height.
            attachment.bounds = CGRect(
                x: 0,
                y: (font.capHeight - glyph.size.height) / 2,
                width: glyph.size.width,
                height: glyph.size.height
            )
            result.append(NSAttributedString(attachment: attachment))
            result.append(NSAttributedString(string: "  "))
        }

        result.append(NSAttributedString(string: text))

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        result.addAttributes(
            [.foregroundColor: color, .font: font, .paragraphStyle: paragraph],
            range: NSRange(location: 0, length: result.length)
        )
        return result
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(action: action)
    }

    final class Coordinator: NSObject {
        var action: () -> Void
        init(action: @escaping () -> Void) {
            self.action = action
        }

        @objc func fire() {
            action()
        }
    }
}
