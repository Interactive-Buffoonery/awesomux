import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

// MARK: - DocumentRevisionPill

struct DocumentRevisionPill: View {
    let revision: LineDiffCount.ExternalEdit
    let onDismiss: () -> Void
    let onInteractionChanged: (Bool) -> Void

    @State private var isHovering = false
    @FocusState private var isKeyboardFocused: Bool
    @AccessibilityFocusState private var accessibilityTarget: AccessibilityTarget?

    private enum AccessibilityTarget: Hashable {
        case label
        case dismiss
    }

    private static let dismissLabel = String(
        localized: "Dismiss revision indicator",
        comment: "Tooltip and accessibility label for the button that hides the document revision indicator"
    )

    private var label: String {
        revision.displayLabel
    }

    var body: some View {
        HStack(spacing: 5) {
            Text(label)
                .awFont(AwFont.Mono.meta)
                .lineLimit(1)
                .accessibilityFocused($accessibilityTarget, equals: .label)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
            }
            .buttonStyle(.plain)
            // 24×24 hit target meets WCAG 2.5.8, same as the tab pill's close
            // X; contentShape makes the whole frame clickable, not the glyph.
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
            .foregroundStyle(Color.awesoMux.text2)
            .help(Self.dismissLabel)
            .accessibilityLabel(Self.dismissLabel)
            .focused($isKeyboardFocused)
            .accessibilityFocused($accessibilityTarget, equals: .dismiss)
        }
        .foregroundStyle(Color.awesoMux.text)
        .padding(.leading, 7)
        .padding(.trailing, 2)
        // Same pill height as the Files toggle and tab pills; the dismiss
        // button keeps its 24pt hit target.
        .frame(height: DocumentTabStripView.pillHeight)
        .background(Color.awesoMux.surface.chrome2.opacity(0.72), in: RoundedRectangle(cornerRadius: 5))
        .overlay {
            RoundedRectangle(cornerRadius: 5)
                .stroke(Color.awesoMux.border2, lineWidth: 0.5)
        }
        // Full-bar frame so hover/interaction tracking spans the whole 28pt
        // strip, matching the Files toggle's click target.
        .frame(height: DocumentTabStripView.height)
        .onHover { hovering in
            isHovering = hovering
            reportInteraction(hovering: hovering)
        }
        .onChange(of: isKeyboardFocused) { _, _ in
            reportInteraction()
        }
        .onChange(of: accessibilityTarget) { _, _ in
            reportInteraction()
        }
    }

    private func reportInteraction(hovering: Bool? = nil) {
        onInteractionChanged(
            (hovering ?? isHovering) || isKeyboardFocused || accessibilityTarget != nil
        )
    }
}

// MARK: - DocumentTabPill

/// A single tab pill: title (selects on click) + first-responder-safe close X.
/// Selected styling reuses the Files-pill treatment (accent-soft fill, accent
/// stroke, accent text) so selection is a fill+stroke shape change, not a
/// color-only signal (WCAG 1.4.1); under Increase Contrast the accent stroke
/// goes fully opaque.
struct DocumentTabPill: View {
    let tab: PaneTab
    let title: String
    let terminalState: AwState?
    /// 1-based position and count, spoken so VoiceOver reads
    /// "plan.md, tab 2 of 4, selected".
    let tabIndex: Int
    let tabCount: Int
    let isCompanion: Bool
    let isSelected: Bool
    let accentColor: Color
    let accentSoftColor: Color
    let increasedContrast: Bool
    let taskProgress: TaskProgress?
    let compactRevision: LineDiffCount.ExternalEdit?
    let onSelect: () -> Bool
    let onBecameKeyboardFocused: () -> Void
    let onRevealRevision: () -> Void
    let onClose: () -> Void

    @State private var isHovering = false
    @FocusState private var isKeyboardFocused: Bool

    var body: some View {
        HStack(spacing: 0) {
            Button(action: select) {
                HStack(spacing: 4) {
                    Image(systemName: typeIcon)
                        .accessibilityHidden(true)
                    Text(title)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let terminalState, terminalState != .idle {
                        StatusDot(terminalState, animatesThinking: false)
                            .accessibilityHidden(true)
                    }
                    if let taskProgress {
                        Text("\(taskProgress.done)/\(taskProgress.total)")
                            .foregroundStyle(Color.awesoMux.text2)
                            .layoutPriority(1)
                            .accessibilityHidden(true)
                    }
                }
                .awFont(AwFont.Mono.meta)
                .frame(maxWidth: 160, alignment: .leading)
                .padding(.leading, 7)
                .padding(.trailing, 5)
                .frame(height: DocumentTabStripView.pillHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable()
            .focused($isKeyboardFocused)
            // Suppress the system ring; the accent `awFocusRing` below is the
            // keyboard-only focus indicator.
            .focusEffectDisabled()
            .onKeyPress(keys: [.space, .return], phases: .down) { press in
                guard press.modifiers.subtracting(.capsLock).isEmpty else { return .ignored }
                select()
                return .handled
            }
            .awFocusRing(isKeyboardFocused, cornerRadius: 5)
            .foregroundStyle(titleColor)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .onChange(of: isKeyboardFocused) { _, focused in
                if focused { onBecameKeyboardFocused() }
            }

            if let compactRevision {
                revisionMarker(compactRevision)
            }

            // Constant tint: PaneCloseButton applies its tint once at creation
            // (hot-path guard), so a hover/selection-dependent color would go
            // stale after mount. `text` at 0.85 reads on every pill fill.
            PaneCloseButton(
                tint: Color.awesoMux.text.opacity(0.85),
                accessibilityLabel: String(
                    localized: "Close \(title)",
                    comment: "Accessibility label and tooltip for a document tab's close button"
                ),
                allowsKeyboardFocus: isCompanion,
                action: onClose
            )
            // 24×24 hit target meets WCAG 2.5.8, same as the terminal bar's X.
            .frame(width: 24, height: 24)
        }
        .background(fillColor, in: RoundedRectangle(cornerRadius: 5))
        .overlay {
            RoundedRectangle(cornerRadius: 5)
                .stroke(strokeColor, lineWidth: 0.5)
        }
        .onHover { isHovering = $0 }
        .help(title)
    }

    private func revisionMarker(_ revision: LineDiffCount.ExternalEdit) -> some View {
        let label = revision.displayLabel
        return Button(action: onRevealRevision) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 9, weight: .semibold))
                .frame(width: 18, height: 18)
                .background(accentSoftColor, in: Circle())
        }
        .buttonStyle(.plain)
        .frame(width: 24, height: 24)
        .contentShape(Rectangle())
        .foregroundStyle(accentColor)
        .help(label)
        .accessibilityLabel(
            String(
                localized: "\(title): \(label)",
                comment: "Accessibility label for a compact document revision indicator"
            )
        )
        .accessibilityHint(
            String(
                localized: "Show revision details",
                comment: "Accessibility hint for a compact document revision indicator"
            ))
    }

    private func select() {
        _ = onSelect()
    }

    private var titleColor: Color {
        if isSelected { return accentColor }
        return isHovering ? Color.awesoMux.text : Color.awesoMux.text2
    }

    private var fillColor: Color {
        if isSelected { return accentSoftColor }
        return isHovering
            ? Color.awesoMux.surface.chrome2
            : Color.awesoMux.surface.chrome2.opacity(0.72)
    }

    private var strokeColor: Color {
        guard isSelected else { return Color.awesoMux.border2 }
        return increasedContrast ? accentColor : accentColor.opacity(0.35)
    }

    private var typeIcon: String {
        if let terminal = tab.terminal { return terminal.isBrowser ? "globe" : "terminal" }
        switch tab.document?.generatedDocumentKind {
        case .branchChanges: return "arrow.triangle.branch"
        case .githubIssue: return "exclamationmark.circle"
        case .pullRequest: return "arrow.triangle.pull"
        case .agentTranscript: return "text.bubble"
        default: return "doc.text"
        }
    }

    private var accessibilityLabel: String {
        var parts = [title]
        if let terminalState {
            parts.append(String(localized: "Terminal"))
            parts.append(terminalState.label)
        } else if tab.document?.generatedDocumentKind == nil {
            parts.append(String(localized: "Markdown"))
        }
        // The pill is the first thing VoiceOver lands on when switching tabs,
        // so it is where "this one is a generated, read-only transcript" has to
        // be audible. Without it a rendered transcript is indistinguishable by
        // ear from the user's own editable Markdown sitting next to it.
        switch tab.document?.generatedDocumentKind {
        case .agentTranscript:
            parts.append(
                String(
                    localized: "rendered transcript, read-only",
                    comment:
                        "Spoken qualifier on a document tab that holds a generated agent transcript"
                ))
        case .branchChanges:
            parts.append(
                String(
                    localized: "rendered branch diff, read-only",
                    comment:
                        "Spoken qualifier on a document tab that holds a generated branch diff"
                ))
        case .pullRequest:
            parts.append(
                String(localized: "live pull request, read-only", comment: "Spoken qualifier on a live pull request tab"))
        case .githubIssue:
            parts.append(String(localized: "GitHub issue, read-only", comment: "Spoken qualifier for an issue tab"))
        case .unknown:
            parts.append(
                String(
                    localized: "generated document, read-only",
                    comment: "Spoken qualifier on a document tab whose generated provenance is unknown"
                ))
        case nil:
            break
        }
        if let taskProgress {
            parts.append(
                LocalizedPluralStrings.documentTaskProgress(
                    done: taskProgress.done,
                    total: taskProgress.total
                ))
        }
        if isCompanion {
            parts.append(String(localized: "Tab below the terminal"))
        } else {
            parts.append(
                String(
                    localized: "tab \(tabIndex) of \(tabCount)",
                    comment: "Position of a document tab within its tab strip"
                ))
        }
        return parts.joined(separator: ", ")
    }
}
