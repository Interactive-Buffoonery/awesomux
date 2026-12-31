import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension TerminalPathBarView {
    @ViewBuilder
    var branchChip: some View {
        if let branch = model.branch {
            Button {
                toggleBranchMenu()
            } label: {
                PathBarChip(
                    icon: "arrow.triangle.branch",
                    label: branch,
                    tone: Color.awesoMux.peach,
                    hint: aheadBehindHint,
                    isLoading: branchMenuLoad.isLoading
                )
                .frame(minHeight: 24)
                .contentShape(RoundedRectangle(cornerRadius: AwRadius.pill))
            }
            .buttonStyle(.plain)
            // Stays enabled even on detached HEAD / no repo: the right-click
            // Copy Branch action and the a11y action below must survive that
            // state. `toggleBranchMenu()` already no-ops via its own `guard
            // let` when `validatedRepoRootPath`/`gitBranch` are nil, so the
            // button is safely inert rather than actually disabled.
            .help(branchChipHelp(branch: branch))
            // Mirrors `PathBarPRChip`/`PathBarCIChip`: the Button carries
            // accessibility identity and the context menu; the label
            // (`PathBarChip`) is plain visuals only.
            .accessibilityElement(children: .combine)
            .accessibilityLabel(branchChipAccessibilityLabel(branch: branch))
            .accessibilityValue(
                Text(
                    branchMenuLoad.isLoading
                        ? String(localized: "Loading branches…", comment: "Branch chip status while the branch list is being read") : ""
                )
            )
            .accessibilityHint(
                // A promise of an action that won't fire is a lie to
                // VoiceOver users — only advertise the foldout when
                // `toggleBranchMenu()` can actually open it.
                model.gitBranch != nil && model.validatedRepoRootPath != nil
                    ? "Opens the branch list."
                    : ""
            )
            .accessibilityActions {
                Button("Copy Branch") { copyBranch(branch) }
                if forgeBadgeKey != nil {
                    Button("Refresh Pull Request and Workflow") { requestForgeRefresh() }
                }
            }
            .contextMenu {
                Button {
                    copyBranch(branch)
                } label: {
                    Label("Copy Branch", systemImage: "doc.on.doc")
                }
                if forgeBadgeKey != nil {
                    Button {
                        requestForgeRefresh()
                    } label: {
                        Label("Refresh Pull Request and Workflow", systemImage: "arrow.clockwise")
                    }
                }
            }
        }
    }
}

extension TerminalPathBarView {
    var openTargetControls: some View {
        pathButton
            .overlay(alignment: .bottomLeading) {
                if presentedMenu == .openTarget {
                    // This is intentionally an in-place foldout, rather than a native
                    // popover: it sits above the path control with the shared overlay
                    // gap, without a speech-bubble arrow competing with the workspace name.
                    VStack(alignment: .leading, spacing: 0) {
                        OpenTargetMenu(
                            installedIDEs: orderedInstalledIDEs,
                            showsIDEOptions: ideTargetURLForOpenMenu != nil,
                            accent: Color.awesoMux.accent(accent),
                            appIcon: { AnyView(appIcon(for: $0)) },
                            onOpenInIDEWithApp: { ide in
                                presentedMenu = nil
                                guard let targetURL = ideTargetURLForOpenMenu else { return }
                                openInIDEWithApp?(targetURL, ide)
                            },
                            onOpenInFinder: {
                                presentedMenu = nil
                                guard let revealURL = revealURLForOpenMenu else { return }
                                revealInFinder(revealURL)
                            },
                            onCopyPath: {
                                guard let capturedPath = copyPathForOpenMenu else { return }
                                copyPath(capturedPath)
                            },
                            onCopyPathAcknowledged: {
                                presentedMenu = nil
                            }
                        )

                        // Align to the path controls' minimum touch height, plus
                        // the shared visual gap for elevated overlays.
                        Color.clear.frame(height: 24 + AwSpacing.overlayGap)
                    }
                    .zIndex(1)
                }
            }
    }

    @MainActor
    private func toggleBranchMenu() {
        if presentedMenu == .branches {
            presentedMenu = nil
            return
        }
        // Snapshot before the await: the model can re-resolve and the active pane
        // can change while git runs; the menu must open against the repo/branch
        // the user clicked on — or not at all.
        let model = model
        guard let repoRoot = model.validatedRepoRootPath,
            let currentBranch = model.gitBranch
        else { return }
        guard let request = branchMenuLoad.begin() else { return }
        Task {
            let branches = await BranchListResolver.shared.branches(repoRoot: repoRoot)
            // Drop a stale completion. These events invalidate the pending lookup
            // mid-flight: a pane switch, a workspace switch, a same-pane `cd`
            // (all three invalidate via `.onChange(of: menuDismissKey)`), or
            // the user opening/closing a menu during the await — the ABA case
            // where `presentedMenu` goes nil → open → nil and back
            // (`.onChange(of: presentedMenu)`). None of these can be read live
            // off `session`: it's a value-type property captured with this view
            // struct at `.task` start, so `session.activePane?.id` read here
            // after the await is the SAME frozen snapshot compared against
            // itself, never the live pane (the bridge-cwd poll's live-store-read
            // comment above is the identical lesson). Disappearance also invalidates.
            guard branchMenuLoad.finish(request) else { return }
            // The pinned row shows the SANITIZED display branch (`model.branch`),
            // never the raw `gitBranch` — a bidi-spoofed HEAD must not bypass the
            // chip's own defense just because it's rendered from the menu instead.
            currentBranchForMenu = model.branch
            // nil stays nil: the menu distinguishes "git failed" from "one branch".
            // `otherBranches` still dedupes against the RAW `currentBranch`: that
            // must match `for-each-ref`'s byte-for-byte output, not the sanitized
            // display string.
            branchesForMenu = branches.map {
                BranchListMenuModel.otherBranches(branches: $0, currentBranch: currentBranch)
            }
            presentedMenu = .branches
        }
    }

    private func appIcon(for ide: InstalledIDE) -> some View {
        Image(nsImage: NSWorkspace.shared.icon(forFile: ide.applicationURL.path))
            .resizable()
            .scaledToFit()
            .frame(width: 16, height: 16)
            .accessibilityHidden(true)
    }

    func revealInFinder() {
        guard let revealURL = model.revealURL else {
            return
        }

        revealInFinder(revealURL)
    }

    func revealInFinder(_ revealURL: URL) {
        guard
            ExecutionContext(plan: model.executionPlan)
                .capability(.revealInFinder).isAllowed
        else { return }
        NSWorkspace.shared.activateFileViewerSelecting([revealURL])
    }

    func copyPath() {
        copyPath(model.copyPath)
    }

    func copyPath(_ path: String) {
        guard
            ExecutionContext(plan: model.executionPlan)
                .capability(.copyLocalPath).isAllowed
        else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    /// Visual tooltip for the branch chip: arrows, not spoken words — mirrors
    /// `PathBarChip`'s old internal `.help`, now that the label moved to the
    /// wrapping Button.
    private func branchChipHelp(branch: String) -> String {
        aheadBehindHint.map { "Git branch \(branch), \($0)" } ?? "Git branch \(branch)"
    }

    /// Spoken counterpart of `branchChipHelp` — `aheadBehindAccessibility`
    /// reads "N ahead, M behind" instead of arrow glyphs.
    private func branchChipAccessibilityLabel(branch: String) -> String {
        aheadBehindAccessibility.map { "Git branch \(branch), \($0)" } ?? "Git branch \(branch)"
    }

    private func copyBranch(_ branch: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(branch, forType: .string)
    }

    func openInBrowser(_ url: URL) {
        // The URL is https-gated at parse time, but it originates from the repo's
        // git remote (a trust boundary), so route it through the same classifier
        // every terminal hyperlink uses — it block-confirms homograph hosts,
        // embedded userinfo, bidi-spoofed paths, and non-allowlisted schemes.
        GhosttyRuntime.openURL(url)
    }

    func copyURL(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }
}
