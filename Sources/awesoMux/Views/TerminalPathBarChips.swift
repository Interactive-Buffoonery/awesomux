import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

/// Plain visuals only — no accessibility identity, no context menu. Mirrors
/// `PathBarPRChip`/`PathBarCIChip`: the wrapping `Button` at this chip's one
/// call site (the branch chip in `localContent`) owns accessibility, `.help`,
/// and the Copy Branch context menu / a11y action instead.
struct PathBarChip: View {
    private static let maxLabelWidth: CGFloat = 240

    let icon: String
    let label: String
    let tone: Color
    /// Optional short suffix (e.g. `↑1 ↓2`) rendered fainter, after the label. It
    /// is intentionally NOT part of the label's width measurement: only the label
    /// (a branch name) caps + truncates; the hint is always short and stays whole.
    var hint: String?
    var isLoading = false
    @State private var measuredLabelWidth: CGFloat?

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .opacity(isLoading ? 0 : 1)
                .overlay {
                    if isLoading { StatusDot(.thinking).frame(width: 10, height: 10) }
                }
                .accessibilityHidden(true)

            Text(label)
                .awFont(AwFont.Mono.pill)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: measuredLabelWidth.map(cappedLabelWidth), alignment: .leading)
                .background {
                    Text(label)
                        .awFont(AwFont.Mono.pill)
                        .fixedSize()
                        .hidden()
                        .background {
                            GeometryReader { proxy in
                                Color.clear
                                    .preference(
                                        key: PathBarChipLabelWidthPreferenceKey.self,
                                        value: proxy.size.width
                                    )
                            }
                        }
                }

            if let hint {
                Text(hint)
                    .awFont(AwFont.Mono.pill)
                    .fixedSize()
                    .foregroundStyle(tone.opacity(0.65))
            }
        }
        .foregroundStyle(tone)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(tone.opacity(0.10), in: RoundedRectangle(cornerRadius: AwRadius.pill))
        .overlay {
            RoundedRectangle(cornerRadius: AwRadius.pill)
                .stroke(tone.opacity(0.38), lineWidth: 0.5)
        }
        .onPreferenceChange(PathBarChipLabelWidthPreferenceKey.self) { width in
            measuredLabelWidth = width
        }
    }

    private func cappedLabelWidth(_ width: CGFloat) -> CGFloat {
        min(width, Self.maxLabelWidth)
    }
}

struct PathBarDirtyChip: View {
    let count: Int

    // Cap the display so a pathological working copy (thousands of untracked
    // files) can't blow out the chrome width.
    private var label: String { count > 999 ? "+999+" : "+\(count)" }
    private var spoken: String { LocalizedPluralStrings.pathbarUncommittedChanges(count: count) }

    var body: some View {
        Text(label)
            .awFont(AwFont.Mono.pill)
            .foregroundStyle(Color.awesoMux.yellow)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.awesoMux.yellow.opacity(0.12), in: RoundedRectangle(cornerRadius: AwRadius.pill))
            .overlay {
                RoundedRectangle(cornerRadius: AwRadius.pill)
                    .stroke(Color.awesoMux.yellow.opacity(0.40), lineWidth: 0.5)
            }
            .help(spoken)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(spoken)
    }
}

struct PathBarPRChip: View {
    let pullRequest: PullRequestInfo
    let onOpen: () -> Void
    let onOpenInBrowser: () -> Void
    let onCopyURL: () -> Void

    private var tone: Color {
        switch pullRequest.state {
        case .open: Color.awesoMux.green
        case .draft: Color.awesoMux.mauve
        case .inReview: Color.awesoMux.sky
        }
    }

    private var label: String {
        switch pullRequest.state {
        case .open: "PR #\(pullRequest.number)"
        case .draft: "PR #\(pullRequest.number) · draft"
        case .inReview: "PR #\(pullRequest.number) · review"
        }
    }

    private var stateDescription: String {
        switch pullRequest.state {
        case .open: String(localized: "open", comment: "Open pull request status")
        case .draft: String(localized: "draft", comment: "Draft pull request status")
        case .inReview: String(localized: "in review", comment: "Pull request awaiting review")
        }
    }

    var body: some View {
        Button {
            let flags = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags.contains(.command) || flags.contains(.option) {
                onCopyURL()
            } else {
                onOpen()
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.pull")
                    .font(.system(size: 11, weight: .semibold))
                    .accessibilityHidden(true)

                Text(label)
                    .awFont(AwFont.Mono.pill)
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(tone)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(tone.opacity(0.14), in: RoundedRectangle(cornerRadius: AwRadius.pill))
            .overlay {
                RoundedRectangle(cornerRadius: AwRadius.pill)
                    .stroke(tone.opacity(0.42), lineWidth: 0.5)
            }
            // Keep the visible pill compact but give the button a ≥24pt tappable
            // height (the visible chip stays centered within it).
            .frame(minHeight: 24)
            .contentShape(RoundedRectangle(cornerRadius: AwRadius.pill))
        }
        .buttonStyle(.plain)
        .help(
            String(
                localized: "Pull request #\(pullRequest.number) (\(stateDescription)) — click to open, ⌘-click or ⌥-click to copy URL",
                comment: "Path bar pull request actions")
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Pull request \(pullRequest.number), \(stateDescription)")
        .accessibilityHint("Opens the pull request beside the terminal.")
        .accessibilityActions {
            Button("Open in Browser") { onOpenInBrowser() }
            Button("Copy Pull Request URL") { onCopyURL() }
        }
        .contextMenu {
            Button {
                onOpen()
            } label: {
                Label("Open Pull Request", systemImage: "arrow.triangle.pull")
            }

            Button {
                onOpenInBrowser()
            } label: {
                Label("Open in Browser", systemImage: "safari")
            }

            Button {
                onCopyURL()
            } label: {
                Label("Copy URL", systemImage: "doc.on.doc")
            }
        }
    }
}

struct PathBarCIChip: View {
    let ciStatus: CIStatusInfo
    let onOpen: () -> Void
    let onCopyURL: () -> Void

    private var tone: Color {
        switch ciStatus.state {
        case .failing: Color.awesoMux.red
        case .running: Color.awesoMux.sky
        }
    }

    // Text-only (no SF Symbol) — the glyph IS the label, matching the dirty
    // chip's `+N`. `✕` (U+2715) and `…` (U+2026) read at pill size.
    private var label: String {
        switch ciStatus.state {
        case .failing: "CI ✕"
        case .running: "CI …"
        }
    }

    private var stateDescription: String {
        switch ciStatus.state {
        case .failing: String(localized: "failing", comment: "Failing branch workflow status")
        case .running: String(localized: "running", comment: "Running branch workflow status")
        }
    }

    private var helpText: String {
        if let name = ciStatus.workflowName {
            return String(
                localized: "Latest branch workflow (\(name)): \(stateDescription) — click to open, ⌘-click or ⌥-click to copy URL",
                comment: "Workflow name, status and path bar actions")
        }
        return String(
            localized: "Latest branch workflow: \(stateDescription) — click to open, ⌘-click or ⌥-click to copy URL",
            comment: "Workflow status and path bar actions")
    }

    private var accessibilityText: String {
        if let name = ciStatus.workflowName {
            return String(
                localized: "CI, latest branch workflow, \(stateDescription), \(name)", comment: "VoiceOver workflow status and name")
        }
        return String(localized: "CI, latest branch workflow, \(stateDescription)", comment: "VoiceOver workflow status")
    }

    var body: some View {
        Button {
            let flags = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags.contains(.command) || flags.contains(.option) {
                onCopyURL()
            } else {
                onOpen()
            }
        } label: {
            Text(label)
                .awFont(AwFont.Mono.pill)
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(tone)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(tone.opacity(0.14), in: RoundedRectangle(cornerRadius: AwRadius.pill))
                .overlay {
                    RoundedRectangle(cornerRadius: AwRadius.pill)
                        .stroke(tone.opacity(0.42), lineWidth: 0.5)
                }
                // Keep the visible pill compact but give the button a ≥24pt tappable
                // height (the visible chip stays centered within it).
                .frame(minHeight: 24)
                .contentShape(RoundedRectangle(cornerRadius: AwRadius.pill))
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
        .accessibilityHint("Opens the run in your browser.")
        .accessibilityActions {
            Button("Copy Run URL") { onCopyURL() }
        }
        .contextMenu {
            Button {
                onOpen()
            } label: {
                Label("Open in Browser", systemImage: "safari")
            }

            Button {
                onCopyURL()
            } label: {
                Label("Copy URL", systemImage: "doc.on.doc")
            }
        }
    }
}

private struct PathBarChipLabelWidthPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat? = nil

    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        value = nextValue() ?? value
    }
}
