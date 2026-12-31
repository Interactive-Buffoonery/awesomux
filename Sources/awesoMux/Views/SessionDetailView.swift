import AwesoMuxConfig
import AwesoMuxCore
import AppKit
import DesignSystem
import SwiftUI

struct SessionDetailView: View {
    let session: TerminalSession?
    let primaryPaneTree: PrimaryPaneTree
    let sessionStore: SessionStore
    let ghosttyRuntime: GhosttyRuntime
    let onRenameWorkspace: (TerminalSession) -> Void
    let onManagedSSHWorkspaceOffer: (TerminalSession.ID, TerminalPane.ID) -> Void
    let onManageSSHConnection: (TerminalSession.ID, TerminalPane.ID) -> Void
    /// Announcing reopen handler shared with the menu / keyboard command so the
    /// on-screen button posts the same VoiceOver feedback on both success and
    /// nil.
    let onReopenClosedWorkspace: () -> Void
    let onOpenSelectedWorkspaceInIDE: () -> Void
    let onOpenSelectedWorkspaceInIDEWithApp: (URL, InstalledIDE) -> Void
    let onFooterHeightChange: (CGFloat) -> Void
    let hasRecoveryWarning: Bool
    let edgeTabStyle: SidebarEdgeTabPolicy.Style?
    let edgeTabVisibilitySource: SidebarVisibilitySource
    let sidebarPosition: AppearanceConfig.SidebarPosition
    @Environment(AppSettingsStore.self) private var appSettingsStore
    @Environment(FirstRunTourController.self) private var firstRunTourController
    // Read here (ungated) and passed into the path bar as compared snapshots —
    // an in-view environment read stales behind its `.equatable()` gate
    // (PR #428). Free: `ContentView` above already reads `controlActiveState`,
    // so this body was already re-running on every window activation.
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.awAccent) private var accentResolver
    let onFocusAgentPane: (TerminalSession.ID, UUID) -> Void
    @State private var presentedPathBarMenu: PathBarMenu?

    var body: some View {
        if let session {
            VStack(spacing: 0) {
                ZStack {
                    VStack(spacing: 0) {
                        // The remote-agent permission banner for the
                        // active pane, above the terminal. Self-gates on
                        // `activePrompt != nil`; only mounted when a live bridge
                        // generation for the active pane has a coordinator.
                        if let terminalSessionID = session.layout.pane(id: session.activePaneID)?.terminalSessionID,
                            let coordinator = ghosttyRuntime.bridgeCoordinatorStore.coordinator(for: terminalSessionID)
                        {
                            BridgePermissionPromptView(coordinator: coordinator) {
                                [
                                    sessionID = session.id,
                                    paneID = session.activePaneID
                                ] in
                                // A prompt can disappear while its pane is no
                                // longer active. Do not steal focus from the new
                                // active pane in that case.
                                guard
                                    sessionStore.selectedSessionID == sessionID,
                                    sessionStore.session(id: sessionID)?.activePaneID == paneID
                                else {
                                    return
                                }
                                ghosttyRuntime.focusSurface(toPane: paneID)
                            }
                            // A pane switch must tear down the old prompt view
                            // with its original coordinator before mounting the
                            // new pane's authorization state.
                            .id(terminalSessionID)
                        }

                        LocalPermissionPromptView(
                            coordinator: ghosttyRuntime.localPermissionCoordinator,
                            paneID: session.activePaneID,
                            onFocusReturned: { [sessionID = session.id, paneID = session.activePaneID] in
                                guard sessionStore.selectedSessionID == sessionID,
                                    sessionStore.session(id: sessionID)?.activePaneID == paneID
                                else { return }
                                ghosttyRuntime.focusSurface(toPane: paneID)
                            }
                        )
                        .id(session.activePaneID)

                        TerminalPaneView(
                            session: session,
                            sessionStore: sessionStore,
                            ghosttyRuntime: ghosttyRuntime,
                            onManagedSSHWorkspaceOffer: onManagedSSHWorkspaceOffer,
                            primaryPaneTree: primaryPaneTree
                        )
                        .overlay(alignment: .top) {
                            VStack(spacing: 8) {
                                if let row = AgentActivityRoster.build(sessions: [session], includingShells: true)
                                    .orderedRows(orderedPaneIDs: sessionStore.actionableAgentPaneIDs)
                                    .first(where: { $0.section == .needsYou && $0.paneID != session.activePaneID }),
                                    let pane = session.layout.pane(id: row.paneID)
                                {
                                    LiveTitleScope(sessionID: session.id, reads: .paneTitle(pane.id)) { titles in
                                        let title = PaneTitleBarView.displayTitle(
                                            title: titles.paneTitle(for: pane), workingDirectory: pane.workingDirectory)
                                        AgentAttentionBar(
                                            row: row,
                                            destination: session.layout.visiblePaneNumber(for: row.paneID)
                                                .map { String(localized: "Pane \($0)") }
                                                ?? String(localized: "Tab \(title)"),
                                            onNavigate: { onFocusAgentPane(row.sessionID, row.paneID) },
                                            onMarkSeen: { sessionStore.markPaneSeen(sessionID: row.sessionID, paneID: row.paneID) }
                                        )
                                    }
                                    .padding(12)
                                }
                            }
                        }
                        .overlay(alignment: sidebarPosition == .left ? .leading : .trailing) {
                            SidebarEdgeTab(
                                style: edgeTabStyle,
                                visibilitySource: edgeTabVisibilitySource,
                                position: sidebarPosition,
                                terminalBackground: Color(
                                    nsColor: ghosttyRuntime.terminalBackgroundColor
                                )
                            )
                        }
                    }

                    if presentedPathBarMenu != nil {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture {
                                presentedPathBarMenu = nil
                            }
                    }
                }

                if let host = SSHManagementNotice.host(
                    session: session,
                    sessionStore: sessionStore,
                    workspaces: appSettingsStore.workspaces.value,
                    commandBridgeEnabled: appSettingsStore.terminal.value.commandBridgeEnabled
                ) {
                    SSHManagementNotice(
                        host: host,
                        onManage: {
                            onManageSSHConnection(session.id, session.activePaneID)
                        },
                        onDismiss: { [sessionID = session.id, paneID = session.activePaneID] in
                            _ = sessionStore.consumeManagedSSHWorkspaceOffer(
                                sessionID: sessionID,
                                paneID: paneID
                            )
                            // Removing the clicked button can leave no first
                            // responder; hand the keyboard back to the shell.
                            DispatchQueue.main.async {
                                guard sessionStore.selectedSessionID == sessionID,
                                    sessionStore.session(id: sessionID)?.activePaneID == paneID
                                else { return }
                                ghosttyRuntime.focusSurface(toPane: paneID)
                            }
                        }
                    )
                    // One notice per connection: a new pane or host is a fresh
                    // arrival for the VoiceOver announcement.
                    .id(SSHManagementNoticeIdentity(paneID: session.activePaneID, host: host))
                }

                // The scope, not the bar, is what a display-only title write
                // invalidates (issue #311): it hands the bar a COMPARED
                // `LiveTitles` value so its `.equatable()` gate can tell an
                // active-pane title move (which re-keys the fallback/display-input
                // resolve alongside independent local HEAD watching) from a
                // background pane's spinner (which must not re-diff this bar's
                // ~30-node tree).
                // `controlActiveState` and the accent are read out here for the
                // same reason: an environment read made INSIDE a gated view
                // stales behind the gate (PR #428).
                LiveTitleScope(
                    sessionID: session.id,
                    reads: .workspaceAndPaneTitle(session.activePaneID)
                ) { liveTitles in
                    TerminalPathBarView(
                        session: session,
                        sendTextToActivePane: { text in
                            ghosttyRuntime.sendText(text, toPane: session.activePaneID)
                        },
                        sessionStore: sessionStore,
                        isCommandBridgeEnabled: appSettingsStore.terminal.value.commandBridgeEnabled,
                        openInIDE: onOpenSelectedWorkspaceInIDE,
                        openInIDEWithApp: onOpenSelectedWorkspaceInIDEWithApp,
                        isOpenInIDEEnabled: appSettingsStore.workspaces.value.openInIDEEnabled,
                        idePriority: appSettingsStore.workspaces.value.defaultIDEPriority,
                        isWindowActive: controlActiveState != .inactive,
                        accent: accentResolver.accent,
                        liveTitles: liveTitles,
                        presentedMenu: $presentedPathBarMenu
                    )
                    .equatable()
                }
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { height in
                    onFooterHeightChange(height)
                }
            }
            .background(Color.awesoMux.surface.terminal)
        } else {
            EmptyWorkspaceView(
                mode: emptyStateMode,
                onNewWorkspace: {
                    sessionStore.addSession(
                        groupName: appSettingsStore.workspaces.value.defaultGroup
                    )
                },
                onOpenRecent: onReopenClosedWorkspace,
                canReopenWorkspace: sessionStore.canReopenClosedWorkspace,
                // Resolved here, not defaulted inside the view: a literal
                // ⌘N would keep teaching the old key after a rebind.
                newWorkspace: KeyboardShortcutCatalog.resolved(
                    KeyboardShortcutCatalog.newWorkspace,
                    keyboard: appSettingsStore.keyboard.value
                ),
                initialAccessibilityFocusRequest: EmptyWorkspaceInitialFocusRequest(
                    isFirstRunTourVisible: { firstRunTourController.isVisible })
            )
            .foregroundStyle(Color.awesoMux.text2)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.awesoMux.surface.terminal)
            .overlay(alignment: sidebarPosition == .left ? .leading : .trailing) {
                SidebarEdgeTab(
                    style: edgeTabStyle,
                    visibilitySource: edgeTabVisibilitySource,
                    position: sidebarPosition,
                    terminalBackground: Color.awesoMux.surface.terminal
                )
            }
            .onAppear {
                onFooterHeightChange(0)
            }
        }
    }

    private var emptyStateMode: EmptyWorkspaceMode {
        EmptyWorkspaceMode.resolve(
            hasRecoveryWarning: hasRecoveryWarning,
            hasAnyGroup: !sessionStore.groups.isEmpty
        )
    }
}

private struct SSHManagementNoticeIdentity: Hashable {
    let paneID: TerminalPane.ID
    let host: String
}

private struct AgentAttentionBar: View {
    let row: AgentActivityRoster.Row
    let destination: String
    let onNavigate: () -> Void
    let onMarkSeen: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            content(horizontal: true)
            content(horizontal: false)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: 460, alignment: .leading)
        .background(Color.awesoMux.surface.chrome.opacity(0.98), in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).stroke(Color.awesoMux.border2, lineWidth: 0.5) }
        .awShadow(.sheet)
        .accessibilityElement(children: .contain)
    }

    private func content(horizontal: Bool) -> some View {
        let layout = horizontal ? AnyLayout(HStackLayout(spacing: 10)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
        return layout {
            Text(String(localized: "\(destination) · \(row.detail)"))
                .awFont(AwFont.Interface.meta)
                .foregroundStyle(Color.awesoMux.railText)
                .lineLimit(2)
            if horizontal { Spacer(minLength: 4) }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { actions }
                VStack(alignment: .leading, spacing: 8) { actions }
            }
            .buttonStyle(.plain)
            .awFont(AwFont.Interface.meta)
            .foregroundStyle(Color.awesoMux.text)
        }
    }
    @ViewBuilder private var actions: some View {
        Button(
            row.attentionReason == .permissionPrompt
                ? String(localized: "Go to waiting pane", comment: "Navigate without approving or answering")
                : String(localized: "Go to pane", comment: "Navigate to the pane with attention"), action: onNavigate)
        if row.canMarkSeen {
            Button(String(localized: "Mark as seen", comment: "Clear notification without approving a request"), action: onMarkSeen)
                .accessibilityHint(
                    String(
                        localized: "Clears the notification; permission approval remains separate",
                        comment: "Mark seen boundary hint"))
        }
    }

}

private struct SidebarEdgeTab: View {
    let style: SidebarEdgeTabPolicy.Style?
    let visibilitySource: SidebarVisibilitySource
    let position: AppearanceConfig.SidebarPosition
    let terminalBackground: Color
    @Environment(\.awAccent) private var accentResolver
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let color =
            if style == .attention {
                Color.awesoMux.contrastTuned(
                    Color.awesoMux.status.needs,
                    terminalBackground: terminalBackground
                )
            } else {
                Color.awesoMux.focusAccent(
                    accentResolver.accent,
                    terminalBackground: terminalBackground
                )
            }
        let hiddenOffset: CGFloat = position == .left ? -10 : 10
        return ZStack(alignment: position == .left ? .leading : .trailing) {
            Rectangle()
                .fill(color)
                .frame(width: 7)
            if style == .cue {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(color)
                    .frame(width: 28, height: 52)
                    .overlay {
                        if position == .left {
                            Image(systemName: "chevron.right")
                        } else {
                            Image(systemName: "chevron.left")
                        }
                    }
                    .foregroundStyle(
                        Color.awesoMux.backgroundIsDark(color) ? Color.white : Color.black
                    )
            }
        }
        .frame(width: 28, alignment: position == .left ? .leading : .trailing)
        .frame(maxHeight: .infinity, alignment: position == .left ? .leading : .trailing)
        .opacity(style == nil ? 0 : 1)
        .offset(x: style == nil && !reduceMotion ? hiddenOffset : 0)
        .animation(
            SidebarEdgeTabTransitionPolicy.shouldAnimate(
                source: visibilitySource,
                reduceMotion: reduceMotion)
                ? .easeOut(duration: 0.12)
                : nil,
            value: style
        )
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
