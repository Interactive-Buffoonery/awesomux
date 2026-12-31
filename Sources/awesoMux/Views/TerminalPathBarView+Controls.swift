import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension TerminalPathBarView {

    var content: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let pane = session.activePane,
                pane.remotePresentationHost != nil,
                pane.remoteConnectionHealth == .possiblyStale
            {
                Label {
                    Text(
                        String(
                            localized:
                                "SSH connection may be interrupted. Input and output may pause until SSH recovers or reports failure.",
                            comment: "Visible warning after a network change or wake; SSH has not confirmed a disconnect"
                        )
                    )
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(Color.aw.text)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(Color.aw.yellow)
                        .accessibilityHidden(true)
                }
                .awFont(AwFont.UI.body)
            }
            if let context = session.activePane?.remoteFileContext, let pane = session.activePane, let sessionStore {
                HStack {
                    Text(
                        String(
                            localized: "Remote files: \(context.target.sshDestination) · \(context.baseDirectory)",
                            comment: "Active pane remote file context: SSH destination followed by remote base directory")
                    )
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(String(localized: "Edit", comment: "Edit the active pane remote file context")) {
                        RemoteFileContextEditor.shared.present(sessionID: session.id, paneID: pane.id, store: sessionStore)
                    }.accessibilityLabel(
                        String(localized: "Edit Remote File Context", comment: "Accessibility label for editing remote file context"))
                    Button(String(localized: "Clear", comment: "Clear the active pane remote file context")) {
                        sessionStore.setRemoteFileContext(
                            nil, sessionID: session.id, paneID: pane.id, expectedTerminalSessionID: pane.terminalSessionID)
                    }.accessibilityLabel(
                        String(localized: "Clear Remote File Context", comment: "Accessibility label for clearing remote file context"))
                }.awFont(AwFont.UI.body)
            }
            HStack(spacing: 8) {
                if let remoteHost = model.remoteHost {
                    // Remote (SSH) session: the local cwd/git affordances would point
                    // at the wrong machine, so show the remote host and reported path.
                    remoteIndicator(host: remoteHost)
                    Spacer(minLength: 8)
                } else {
                    localContent
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        // minHeight (not a fixed height) so the row grows with Dynamic Type
        // instead of clipping the scaling path/branch text at large sizes; it
        // still reads as the shared bottom-chrome height at default sizes.
        .frame(minHeight: AwSpacing.footerChrome)
        .background {
            Color.aw.surface.chrome
                .overlay(alignment: .top) {
                    Rectangle()
                        .fill(Color.aw.border2)
                        .frame(height: 0.5)
                }
        }
        .onChange(of: menuDismissKey) {
            presentedMenu = nil
            // A pane switch, workspace switch, or same-pane `cd` (all folded
            // into `menuDismissKey`, per its own doc comment) invalidates any
            // branch-menu lookup in flight against the OLD pane/repo.
            branchMenuLoad.invalidate()
        }
        .onChange(of: presentedMenu) { _, newValue in
            // Covers the menu-ABA case `toggleBranchMenu()`'s own guard can't
            // see: nil → open → nil (or a re-open) during the await. Any
            // path-bar menu change means the world the pending lookup was
            // snapshotted against no longer holds, so invalidate
            // unconditionally.
            branchMenuLoad.invalidate()

            // A local event monitor handles Escape whether keyboard focus is
            // in the terminal or on a path-bar button. It runs only while a
            // menu is open, so other Escape presses still reach the terminal.
            if newValue != nil {
                escapeMonitor.start { presentedMenu = nil }
            } else {
                escapeMonitor.stop()
            }
        }
        .onDisappear {
            // Prompt teardown when the path bar unmounts with a menu open;
            // the monitor's `isolated deinit` is the backstop for teardowns
            // where SwiftUI skips this callback.
            branchMenuLoad.invalidate()
            escapeMonitor.stop()
        }
    }

    private func remoteIndicator(host: String) -> some View {
        let copy = Self.remoteIndicatorCopy(
            host: host,
            health: model.remoteConnectionHealth,
            isExpanded: presentedMenu == .remoteStatus
        )
        return Button {
            toggleRemoteStatusMenu()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: copy.icon)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(copy.health == .possiblyStale ? Color.aw.yellow : Color.aw.text3)
                    .accessibilityHidden(true)

                Text(host)
                    .awFont(AwFont.Mono.meta).fontWeight(.semibold)
                    .foregroundStyle(Color.aw.text2)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if !model.copyPath.isEmpty {
                    Text(model.path)
                        .awFont(AwFont.Mono.meta)
                        .foregroundStyle(Color.aw.titlebarText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .frame(minHeight: 24)
            .contentShape(RoundedRectangle(cornerRadius: AwRadius.pill))
        }
        .buttonStyle(.plain)
        .help(remotePathHelp(connectionHelp: copy.help))
        .contextMenu {
            Button(String(localized: "Copy Path")) {
                copyRemotePath()
            }
            .disabled(model.copyPath.isEmpty)
        }
        .accessibilityActions {
            if !model.copyPath.isEmpty {
                Button(String(localized: "Copy Path")) {
                    copyRemotePath()
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(copy.accessibilityLabel)
        .accessibilityValue(
            model.copyPath.isEmpty
                ? copy.accessibilityValue
                : "\(copy.accessibilityValue), \(TerminalAccessibilityPathFormatter.sanitizedForSpeech(model.copyPath))"
        )
        .accessibilityHint(copy.accessibilityHint)
        .overlay(alignment: .bottomLeading) {
            if presentedMenu == .remoteStatus {
                VStack(alignment: .leading, spacing: 0) {
                    RemoteStatusMenu(
                        message: remotePathHelp(connectionHelp: copy.help),
                        accent: Color.aw.accent(accent)
                    )

                    Color.clear.frame(height: 24 + AwSpacing.overlayGap)
                }
                .zIndex(1)
            }
        }
        .zIndex(presentedMenu == .remoteStatus ? 1 : 0)
    }

    private func copyRemotePath() {
        guard model.remoteHost != nil, !model.copyPath.isEmpty else { return }
        NSPasteboard.general.clearContents()
        if !NSPasteboard.general.setString(model.copyPath, forType: .string) {
            TerminalAccessibilityAnnouncer.announce(
                String(localized: "Could not copy the remote path.")
            )
        }
    }

    private func remotePathHelp(connectionHelp: String) -> String {
        guard !model.copyPath.isEmpty else {
            return "\(connectionHelp)\n\(String(localized: "Remote working directory unavailable."))"
        }
        let pathHelp = String(
            localized: "Last reported remote directory: \(model.copyPath). The report may be from an earlier SSH connection.",
            comment: "Help for the cached remote working directory shown in the path bar"
        )
        return "\(connectionHelp)\n\(pathHelp)"
    }

    private func toggleRemoteStatusMenu() {
        presentedMenu = presentedMenu == .remoteStatus ? nil : .remoteStatus
    }

    private nonisolated static func remoteIndicatorCopy(
        host: String,
        health: RemoteConnectionHealth,
        isExpanded: Bool
    ) -> RemoteIndicatorCopy {
        let accessibilityValue =
            isExpanded
            ? String(
                localized: "Expanded",
                comment: "VoiceOver state for visible remote connection details"
            )
            : String(
                localized: "Collapsed",
                comment: "VoiceOver state for hidden remote connection details"
            )
        let accessibilityHint =
            isExpanded
            ? String(
                localized: "Hides remote connection details",
                comment: "VoiceOver hint for an expanded remote connection details button"
            )
            : String(
                localized: "Shows remote connection details",
                comment: "VoiceOver hint for a collapsed remote connection details button"
            )

        return switch health {
        case .active:
            RemoteIndicatorCopy(
                health: health,
                icon: "network",
                help: String(
                    localized: "Remote session on \(host). Local Path Bar features (git and reveal) are unavailable over SSH.",
                    comment: "Help for a remote path-bar button; the argument is the SSH host"
                ),
                accessibilityLabel: String(
                    localized: "Remote session on \(host)",
                    comment: "VoiceOver label for a remote path-bar button; the argument is the SSH host"
                ),
                accessibilityValue: accessibilityValue,
                accessibilityHint: accessibilityHint
            )
        case .possiblyStale:
            RemoteIndicatorCopy(
                health: health,
                icon: "exclamationmark.triangle",
                help: String(
                    localized: "Network changed; the SSH session on \(host) may be disconnected until SSH recovers or reports failure.",
                    comment: "Warning for a possibly stale remote path-bar button; the argument is the SSH host"
                ),
                accessibilityLabel: String(
                    localized: "Possibly stale remote session on \(host)",
                    comment: "VoiceOver label for a possibly stale remote path-bar button; the argument is the SSH host"
                ),
                accessibilityValue: accessibilityValue,
                accessibilityHint: accessibilityHint
            )
        }
    }
}

extension TerminalPathBarView {

    private var localContent: some View {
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
                            .modifier(AppMenuChrome(accent: Color.aw.accent(accent)))
                            Color.clear.frame(height: 24 + AwSpacing.overlayGap)
                        }
                    } else if !showBranch && presentedMenu == .branches {
                        branchList
                    }
                }
                .zIndex(1)
            }
        }
        .onChange(of: hasOverflow, initial: true) {
            if !hasOverflow && presentedMenu == .overflow { presentedMenu = nil }
        }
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
                accent: Color.aw.accent(accent),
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

extension TerminalPathBarView {

    var pathButton: some View {
        Button {
            handleOpenTargetClick()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "folder")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.aw.text3)
                    .accessibilityHidden(true)

                Text(model.project)
                    .awFont(AwFont.Mono.meta).fontWeight(.semibold)
                    .foregroundStyle(Color.aw.text2)
                    .lineLimit(1)
                    .layoutPriority(1)

                if !model.path.isEmpty {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(Color.aw.textFaint)
                        .accessibilityHidden(true)

                    Text(model.path)
                        .awFont(AwFont.Mono.meta)
                        .foregroundStyle(Color.aw.text3)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(0)
                }

                Rectangle()
                    .fill(Color.aw.textFaint.opacity(0.65))
                    .frame(width: 0.5, height: 12)
                    .accessibilityHidden(true)

                Image(systemName: "chevron.up")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Color.aw.text3)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .frame(minHeight: 24)
            .contentShape(RoundedRectangle(cornerRadius: AwRadius.pill))
        }
        .buttonStyle(TerminalPathButtonStyle())
        .help(
            model.revealURL == nil
                ? "Working directory unavailable"
                : "Open workspace options. Command-click to reveal in Finder."
        )
        .accessibilityLabel(model.accessibilityLabel)
        .accessibilityHint(
            model.revealURL == nil
                ? "Working directory is unavailable."
                : "Opens workspace options. Command-click to reveal in Finder."
        )
        .disabled(model.revealURL == nil)
        // Copy lives in the context menu visually, but VoiceOver / keyboard
        // users can't reliably summon that — expose it as a first-class
        // accessibility action too.
        .accessibilityAction(named: "Copy Path") {
            copyPath()
        }
        .accessibilityAction(named: "Reveal in Finder") {
            revealInFinder()
        }
        .accessibilityActions {
            if let openInIDE, canOpenInIDE {
                Button("Open in IDE") {
                    openInIDE()
                }
            }
        }
        .contextMenu {
            Button {
                revealInFinder()
            } label: {
                Label("Reveal in Finder", systemImage: "finder")
            }
            .disabled(model.revealURL == nil)

            Button {
                copyPath()
            } label: {
                Label("Copy Path", systemImage: "doc.on.doc")
            }

            if let openInIDE, canOpenInIDE {
                Button {
                    openInIDE()
                } label: {
                    Label("Open in IDE…", systemImage: "curlybraces.square")
                }
            }
        }
    }

    var orderedInstalledIDEs: [InstalledIDE] {
        IDEChoice.ordered(installed: installedIDEs, priority: idePriority)
    }

    private func handleOpenTargetClick() {
        switch PathBarOpenTargetAction.forClick(modifierFlags: NSEvent.modifierFlags) {
        case .showMenu:
            Task { await toggleOpenTargetMenu() }
        case .revealInFinder:
            revealInFinder()
        }
    }

    @MainActor
    private func toggleOpenTargetMenu() async {
        if presentedMenu == .openTarget {
            presentedMenu = nil
            return
        }
        await presentOpenTargetMenu()
    }

    @MainActor
    private func presentOpenTargetMenu() async {
        revealURLForOpenMenu = model.revealURL
        copyPathForOpenMenu = model.copyPath
        ideTargetURLForOpenMenu = nil
        guard canOpenInIDE else {
            installedIDEs = []
            presentedMenu = .openTarget
            return
        }

        let model = model
        let activeWorkingDirectory = session.activePane?.workingDirectory ?? session.workingDirectory
        let priority = idePriority
        let openTargets = await Task.detached(priority: .utility) {
            let targetURL = IDEOpenTarget.targetURL(
                from: model,
                activeWorkingDirectory: activeWorkingDirectory
            )
            let installedIDEs =
                targetURL.map { _ in
                    InstalledIDEDiscovery.installed(extraBundleIdentifiers: priority)
                } ?? []
            return (targetURL, installedIDEs)
        }.value

        guard let targetURL = openTargets.0 else {
            installedIDEs = []
            presentedMenu = .openTarget
            return
        }

        ideTargetURLForOpenMenu = targetURL
        installedIDEs = openTargets.1
        presentedMenu = .openTarget
    }

}
extension TerminalPathBarView: Equatable {
    /// Compare every external input that changes the bar, its actions, or a
    /// task ID. SwiftUI checks equality before `body` computes the resolve,
    /// menu, HEAD-watch and bridge-poll keys. A missing input can silently
    /// freeze the bar or leave a task running for the wrong pane.
    ///
    /// In particular, `bridgePollKey` must see the transition from empty
    /// to established metadata after first render, and a replacement AMX
    /// session on the same pane. Include the displayed cwd here even though
    /// `bridgePollKey` omits it to avoid restarting on its own write-back.
    ///
    /// Keep the active pane's title for title-driven resolution. Reading every
    /// pane's title would refresh the bar on background spinner updates.
    /// Compare the active pane ID for closures that capture it. Local
    /// `@State` changes already invalidate the view.
    nonisolated private var renderKey: RenderKey {
        let pane = session.activePane
        return RenderKey(
            sessionID: session.id,
            activePaneID: pane?.id,
            activePaneTerminalSessionID: pane?.terminalSessionID,
            isActivePaneBridgeEstablished: pane?.terminalBackendMetadata
                == AmxBackend.establishedSessionMetadata,
            sessionWorkingDirectory: session.workingDirectory,
            activePaneWorkingDirectory: pane?.workingDirectory,
            executionPlan: pane?.executionPlan ?? .local,
            remoteHost: pane?.remotePresentationHost,
            observedRemoteHost: pane?.remoteHost,
            remoteFileContext: pane?.remoteFileContext,
            remoteWorkingDirectory: pane?.remoteWorkingDirectory,
            remoteConnectionHealth: pane?.remoteConnectionHealth ?? .active,
            activeAgentKind: session.activeAgentKind,
            workspaceTitle: displayedWorkspaceTitle,
            activePaneTitle: displayedActivePaneTitle,
            isCommandBridgeEnabled: isCommandBridgeEnabled,
            isOpenInIDEEnabled: isOpenInIDEEnabled,
            idePriority: idePriority,
            // Read through the wrapper storage: the `presentedMenu` accessor is
            // main-actor isolated, and this key feeds a nonisolated `==`.
            presentedMenu: _presentedMenu.wrappedValue,
            isWindowActive: isWindowActive,
            accent: accent
        )
    }

    fileprivate struct RenderKey: Equatable {
        let sessionID: TerminalSession.ID
        let activePaneID: TerminalPane.ID?
        /// `bridgePollKey` field. The AMX session the cwd poll queries; a
        /// same-pane replacement swaps it without moving `activePaneID`.
        let activePaneTerminalSessionID: TerminalSessionID?
        /// `bridgePollKey` field. The poll's start guard, and the one that
        /// flips AFTER first render — see `renderKey`'s doc comment.
        let isActivePaneBridgeEstablished: Bool
        /// The fallback `resolveKey`, `menuDismissKey`, and the IDE target all
        /// use when the active pane has no cwd of its own.
        let sessionWorkingDirectory: String
        let activePaneWorkingDirectory: String?
        let executionPlan: PaneExecutionPlan
        let remoteHost: String?
        let observedRemoteHost: String?
        let remoteFileContext: RemoteFileContext?
        /// Runtime-observed remote cwd drives the displayed and copied path even
        /// when the remote host remains unchanged.
        let remoteWorkingDirectory: String?
        /// Drives the remote indicator's icon/copy AND the spoken
        /// `PathBarExecutionAnnouncement` transition.
        let remoteConnectionHealth: RemoteConnectionHealth
        /// Gates whether the PR / CI / branch foldouts may TYPE a command into
        /// the pane. A shell→agent transition that skipped the gate would keep
        /// offering to inject into an agent's stdin.
        let activeAgentKind: AgentKind
        let workspaceTitle: String
        let activePaneTitle: String
        let isCommandBridgeEnabled: Bool
        let isOpenInIDEEnabled: Bool
        let idePriority: [String]
        /// The `@Binding`'s VALUE: the parent owns the presented-menu state, so
        /// without this the foldouts would never open (the parent re-creates this
        /// view, the gate compares equal, and `body` never re-runs).
        let presentedMenu: PathBarMenu?
        let isWindowActive: Bool
        let accent: AwAccent
    }

    nonisolated static func == (lhs: TerminalPathBarView, rhs: TerminalPathBarView) -> Bool {
        lhs.renderKey == rhs.renderKey
    }
}
