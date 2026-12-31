import AppKit
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension PullRequestPaneView {

    func branchPair(_ summary: PullRequestSummary) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                branchChip(summary.headRef)
                Image(systemName: "arrow.right")
                    .foregroundStyle(Color.awesoMux.railText)
                    .accessibilityHidden(true)
                branchChip(summary.baseRef)
            }
            .fixedSize()
            VStack(alignment: .leading, spacing: 5) {
                branchChip(summary.headRef)
                Label {
                    branchChip(summary.baseRef)
                } icon: {
                    Image(systemName: "arrow.turn.down.right")
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("From \(summary.headRef) into \(summary.baseRef)"))
    }

    private func branchChip(_ branch: String) -> some View {
        Text(branch)
            .awFont(AwFont.Mono.meta)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Color.awesoMux.surface.chrome, in: RoundedRectangle(cornerRadius: AwRadius.chip))
            .help(branch)
    }

    var footer: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 9) {
                mergeStatusControl.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                mergeAction.fixedSize(horizontal: true, vertical: false)
                footerControls.fixedSize(horizontal: true, vertical: false)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 9) {
                    mergeStatusControl
                    mergeAction
                }
                HStack(spacing: 9) { footerControls }
            }
            .fixedSize(horizontal: true, vertical: false)

            VStack(alignment: .leading, spacing: 8) {
                mergeStatusControl
                AgentActionFlowLayout(spacing: 6) {
                    mergeAction
                    footerControls
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .frame(minHeight: AwSpacing.footerChrome)
        .background(Color.awesoMux.surface.chrome)
    }

    @ViewBuilder
    private var mergeStatusControl: some View {
        if let target = verifiedWriteTarget, currentFeed?.problem == nil {
            Button {
                openMergeStatus(target)
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { statusLabels }
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 2) { statusLabels }
                }
            }
            .multilineTextAlignment(.leading)
            .awButtonStyle(.link, wraps: true)
            .disabled(activeReview != nil)
        } else if identity != nil {
            Text(mergeStatus)
                .awFont(AwFont.Interface.meta)
                .foregroundStyle(Color.awesoMux.railText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var statusLabels: some View {
        if !mergeObservations.isEmpty {
            HStack(spacing: 4) {
                if currentFeed?.summary?.checkStatus == "SUCCESS" {
                    Image(systemName: "checkmark").foregroundStyle(Color.awesoMux.green).accessibilityHidden(true)
                }
                Text(mergeObservations).foregroundStyle(Color.awesoMux.text)
            }
            .awFont(AwFont.Interface.label)
        }
        HStack(spacing: 4) {
            if currentFeed?.summary?.mergeState == "BLOCKED", currentFeed?.summary?.state == .open,
                let identity, mergePresentations.outcomes[identity] == nil
            {
                Image(systemName: "nosign").foregroundStyle(Color.awesoMux.yellow).accessibilityHidden(true)
            }
            Text(mergeStatus).foregroundStyle(Color.awesoMux.railText)
        }
        .awFont(AwFont.Interface.label)
    }

    @ViewBuilder
    private var mergeAction: some View {
        if let target = verifiedWriteTarget, currentFeed?.problem == nil, target.state == .open,
            !mergePresentations.hasPending(for: target.identity)
        {
            Button(String(localized: "Merge…")) { openMergeStatus(target) }
                .awButtonStyle(.ghost)
                .disabled(activeReview != nil)
        }
    }

    @ViewBuilder
    private var footerControls: some View {
        Group {
            if let target = verifiedWriteTarget {
                let draft = reviewDrafts[.init(target)]
                if target.state == .open || draft.hasContent || draft.isUncertain {
                    Button(draft.hasContent ? String(localized: "Resume review") : String(localized: "Review")) { openReview(target) }
                        .focused($reviewKeyFocused)
                        .accessibilityFocused($reviewFocused)
                        .awButtonStyle(.primary)
                        .disabled(!isCurrentReview(target) && !draft.hasContent && !draft.isUncertain)
                        .help(
                            hasReviewedLatest
                                ? String(localized: "Review this published revision")
                                : String(localized: "Load the latest published changes before reviewing")
                        )
                }
                let earlier = reviewDrafts.earlierDrafts(than: target)
                if earlier.count == 1, let draft = earlier.first {
                    Button("Earlier Draft") { openReview(draft) }
                        .awButtonStyle(.link)
                } else if !earlier.isEmpty {
                    Menu("Earlier Drafts") {
                        ForEach(Array(earlier.enumerated()), id: \.offset) { _, draft in
                            let state = reviewDrafts[.init(draft)]
                            Button {
                                openReview(draft)
                            } label: {
                                if state.isUncertain {
                                    Text("Check status · \(String(draft.headOID.prefix(7)))")
                                } else {
                                    Text("Draft · \(String(draft.headOID.prefix(7)))")
                                }
                            }
                        }
                    }
                    .menuStyle(.borderlessButton)
                }
            }
        }
    }

    var rule: some View { Rectangle().fill(Color.awesoMux.border2).frame(height: 1).accessibilityHidden(true) }
}
