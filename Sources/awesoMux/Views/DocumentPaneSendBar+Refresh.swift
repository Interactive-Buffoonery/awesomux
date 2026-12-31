import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI
import os

extension DocumentPaneSendBar {

    // MARK: - Branch changes footer

    /// Refresh re-runs the comparison for the terminal this tab was generated
    /// from, which is not necessarily the active pane. The structural
    /// resolution is used deliberately — unlike Send to Agent, re-running git
    /// needs a live local terminal, not a receptive agent.
    var branchChangesControls: some View {
        // One layout walk per render; the busy check reuses the same resolution.
        let target = session.layout.documentNudgeTarget(for: pane.id)
        let verdict = BranchChangesRefreshPolicy.verdict(
            target: target,
            inFlight: refreshRequested || isRefreshing(target)
        )
        let unavailable: String? = {
            if case .unavailable(let caption) = verdict { return caption }
            return nil
        }()
        // One row of equal-height buttons with the caption under both: the
        // caption belongs to the row, not to Refresh, or Collapse All ends up
        // vertically centred against a two-line neighbour.
        return VStack(spacing: 3) {
            HStack(spacing: 8) {
                // Only Refresh needs the app's command; Collapse All needs
                // nothing from the environment, so a hosting root without the
                // action (the terminal panels) keeps today's label and still
                // gets the folds.
                if branchChangesRefresh == nil {
                    readOnlyGeneratedDocumentLabel
                } else {
                    SendToAgentButton(
                        purpose: .refreshBranchChanges,
                        title: String(
                            localized: "Refresh",
                            comment:
                                "Send-bar button title on a branch changes tab that re-runs the comparison"
                        ),
                        failed: false,
                        isBusy: verdict == .busy,
                        unavailableDescription: unavailable,
                        action: refresh
                    )
                    .frame(height: 28)
                }
                if !sectionKeys.isEmpty {
                    // After a refresh adds one file, this reads "Collapse All"
                    // again while the rest stay folded. Cosmetic and
                    // self-correcting on the next press.
                    let allCollapsed = Set(sectionKeys).isSubset(of: collapsedSections)
                    Button {
                        onSetCollapsedSections(allCollapsed ? [] : Set(sectionKeys))
                    } label: {
                        Text(
                            allCollapsed
                                ? String(
                                    localized: "Expand All",
                                    comment:
                                        "Send-bar button on a branch changes tab that unfolds every file section"
                                )
                                : String(
                                    localized: "Collapse All",
                                    comment:
                                        "Send-bar button on a branch changes tab that folds every file section"
                                )
                        )
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.aw.mauve)
                        .padding(.horizontal, 12)
                        .frame(height: 28)
                        // Same plate as `SendToAgentButton` (mauve at 0.15 over a
                        // 1pt mauve rule, 6pt corners), so the row reads as one
                        // control family rather than a system button beside a
                        // custom one.
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color.aw.mauve.opacity(0.15))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.aw.mauve, lineWidth: 1)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
            if branchChangesRefresh != nil {
                Text(
                    unavailable
                        ?? String(
                            localized: "Read-only generated document",
                            comment: "Footer label on a generated document tab; also the caption under Refresh on a branch changes tab"
                        )
                )
                .font(.system(size: 11))
                .foregroundStyle(Color.aw.text2)
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity)
    }

    var readOnlyGeneratedDocumentLabel: some View {
        Label(
            String(
                localized: "Read-only generated document",
                comment: "Footer label on a generated document tab; also the caption under Refresh on a branch changes tab"
            ),
            systemImage: "lock"
        )
        .lineLimit(1)
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(Color.aw.text2)
        .frame(maxWidth: .infinity, minHeight: 28)
    }

    private func isRefreshing(_ resolution: DocumentNudgeTargetResolution) -> Bool {
        guard case .available(let target) = resolution,
            let branchChangesCoordinator
        else { return false }
        return branchChangesCoordinator.refreshingPaneIDs.contains(target.id)
    }

    func refresh() {
        // Click time resolves afresh: the layout may have moved since the render.
        guard !refreshRequested,
            !isRefreshing(session.layout.documentNudgeTarget(for: pane.id)),
            let branchChangesRefresh,
            case .available(let target) = session.layout.documentNudgeTarget(for: pane.id)
        else { return }
        refreshRequested = true
        // The tab's own id travels with the run: if the user closes this tab
        // while git is still going, the completion must not resurrect it.
        branchChangesRefresh.run(target.id, pane.id) { refreshRequested = false }
    }

    // MARK: - Remote snapshot footer

    /// Refresh re-fetches the remote file over SSH into the same cache slot.
    /// The tab stays read-only; there is no writeback. When the environment
    /// action is missing (terminal-panel hosts), fall back to the lock label
    /// so the bar never crashes.
    func remoteSnapshotControls(origin: String) -> some View {
        VStack(spacing: 3) {
            HStack(spacing: 8) {
                if remoteMarkdownRefresh == nil {
                    Label(
                        String(
                            localized: "Read-only snapshot from \(origin)",
                            comment:
                                "Send-bar label on a remote Markdown snapshot tab when Refresh is unavailable"
                        ),
                        systemImage: "lock"
                    )
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.aw.text2)
                    .frame(height: 28)
                    .accessibilityLabel(readOnlySnapshotAccessibilityLabel(origin: origin))
                } else {
                    HStack(spacing: 8) {
                        if isRemoteRefreshing {
                            ProgressView()
                                .controlSize(.small)
                                .accessibilityHidden(true)
                        }
                        SendToAgentButton(
                            purpose: .refreshRemoteSnapshot,
                            title: String(
                                localized: "Refresh",
                                comment:
                                    "Send-bar button title on a remote Markdown snapshot tab that re-fetches over SSH"
                            ),
                            failed: false,
                            isBusy: isRemoteRefreshing,
                            unavailableDescription: nil,
                            action: refreshRemoteSnapshot
                        )
                        .frame(height: 28)
                    }
                }
            }
            if remoteMarkdownRefresh != nil {
                // Visually secondary under Refresh, but exposed to VoiceOver so
                // the read-only + origin signal is not dropped when the lock
                // label is replaced by the button.
                Text(
                    String(
                        localized: "Read-only snapshot from \(origin)",
                        comment:
                            "Caption under Refresh on a remote Markdown snapshot tab; the placeholder is the remote origin"
                    )
                )
                .font(.system(size: 11))
                .foregroundStyle(Color.aw.railText)
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityLabel(readOnlySnapshotAccessibilityLabel(origin: origin))
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// Single source for the VoiceOver label shared by the lock fallback and
    /// the Refresh caption, so the two cannot drift apart.
    private func readOnlySnapshotAccessibilityLabel(origin: String) -> Text {
        Text(
            String(
                localized: "Read-only remote Markdown snapshot from \(origin)",
                comment: "Accessibility label on a remote Markdown snapshot tab naming its remote origin"
            ))
    }

    private var isRemoteRefreshing: Bool {
        remoteRefreshRequested
            || (remoteMarkdownRefreshCoordinator?.isRefreshing(pane.id) ?? false)
    }

    func refreshRemoteSnapshot() {
        guard !isRemoteRefreshing,
            pane.remoteResourceIdentity != nil,
            let remoteMarkdownRefresh
        else { return }
        remoteRefreshRequested = true
        remoteMarkdownRefresh.run(session.id, pane.id) { remoteRefreshRequested = false }
    }
}
