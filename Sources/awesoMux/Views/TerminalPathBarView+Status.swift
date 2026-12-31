import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension TerminalPathBarView {

    var localContent: some View {
        ViewThatFits(in: .horizontal) {
            statusRow(showBranch: true, showPR: true, showCI: true)
            if hasCurrentForgeBadges, model.ciStatus != nil {
                statusRow(showBranch: true, showPR: true, showCI: false)
            }
            if hasCurrentForgeBadges, model.pullRequest != nil {
                statusRow(showBranch: true, showPR: false, showCI: false)
            }
            statusRow(showBranch: false, showPR: false, showCI: false)
        }
    }

    private func statusRow(showBranch: Bool, showPR: Bool, showCI: Bool) -> some View {
        let hasBranchStatus = model.branch != nil || (model.gitStatus?.dirtyCount ?? 0) > 0
        let hasOverflow =
            hasCurrentForgeBadges && ((!showCI && model.ciStatus != nil) || (!showPR && model.pullRequest != nil))
            || (!showBranch && hasBranchStatus)
        return HStack(spacing: 8) {
            // Reserve room for the project when measuring the chips. A long working
            // directory can truncate without forcing every status into the overflow.
            openTargetControls
                .frame(minWidth: 0, idealWidth: 160, maxWidth: .infinity, alignment: .leading)
            if showBranch {
                branchChip
                    .overlay(alignment: .bottomTrailing) {
                        if presentedMenu == .branches { branchList }
                    }
                    .zIndex(1)
                dirtyChip
            }
            if showPR { pullRequestChip }
            if showCI { ciChip }
            if hasOverflow {
                overflowButton(showBranch: showBranch, showPR: showPR, showCI: showCI)
            }
        }
        .onChange(of: hasOverflow, initial: true) {
            if !hasOverflow && presentedMenu == .overflow { presentedMenu = nil }
        }
    }

    private func overflowButton(showBranch: Bool, showPR: Bool, showCI: Bool) -> some View {
        Button {
            presentedMenu = presentedMenu == .overflow ? nil : .overflow
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "More repository details", comment: "Path bar status overflow button"))
        .overlay(alignment: .bottomTrailing) {
            if presentedMenu == .overflow {
                VStack(alignment: .trailing, spacing: 0) {
                    VStack(alignment: .leading, spacing: 8) {
                        if !showBranch {
                            branchChip
                            dirtyChip
                        }
                        if !showPR { pullRequestChip }
                        if !showCI { ciChip }
                    }
                    .fixedSize()
                    .padding(8)
                    .modifier(AppMenuChrome(accent: Color.awesoMux.accent(accent)))
                    Color.clear.frame(height: 24 + AwSpacing.overlayGap)
                }
            } else if !showBranch && presentedMenu == .branches {
                branchList
            }
        }
        .zIndex(1)
    }

    private var branchList: some View {
        // Same in-place foldout mechanism as the open-target menu:
        // menu above the control, spacer providing the shared gap.
        VStack(alignment: .trailing, spacing: 0) {
            BranchListMenu(
                // The open-time SNAPSHOT, not live model state: a title-churn
                // re-resolve while the menu is open must not repin a branch
                // the list wasn't computed against.
                currentBranch: currentBranchForMenu,
                otherBranches: branchesForMenu,
                canInsertCheckout: session.activeAgentKind == .shell,
                accent: Color.awesoMux.accent(accent),
                onSelect: { selected in
                    presentedMenu = nil
                    if session.activeAgentKind == .shell {
                        sendTextToActivePane(
                            BranchListMenuModel.checkoutCommand(branch: selected)
                        )
                    } else {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(selected, forType: .string)
                    }
                }
            )

            Color.clear.frame(height: 24 + AwSpacing.overlayGap)
        }
    }

    @ViewBuilder
    private var dirtyChip: some View {
        if let dirtyCount = model.gitStatus?.dirtyCount, dirtyCount > 0 {
            PathBarDirtyChip(count: dirtyCount)
        }
    }

    @ViewBuilder
    private var pullRequestChip: some View {
        if hasCurrentForgeBadges, let match = displayedPullRequestMatch, model.pullRequest == match.info {
            PathBarPRChip(
                pullRequest: match.info,
                onOpen: { openPinnedPullRequest(match) },
                onOpenInBrowser: { openInBrowser(match.info.url) },
                onCopyURL: { copyURL(match.info.url) }
            )
        }
    }

    private func openPinnedPullRequest(_ match: ForgePullRequestMatch) {
        guard hasCurrentForgeBadges, let key = displayedForgeBadgeKey,
            let pane = session.activePane, displayedPullRequestMatch?.number == match.number,
            displayedPullRequestMatch?.credentialGeneration == match.credentialGeneration
        else { return }
        NotificationCenter.default.post(
            name: .openLivePullRequest,
            object: PullRequestBadgeOpenRequest(sessionID: session.id, paneID: pane.id, repoRoot: key.root, match: match)
        )
    }

    @ViewBuilder
    private var ciChip: some View {
        if hasCurrentForgeBadges, let ciStatus = model.ciStatus {
            PathBarCIChip(
                ciStatus: ciStatus,
                onOpen: { openInBrowser(ciStatus.url) },
                onCopyURL: { copyURL(ciStatus.url) }
            )
        }
    }
}
