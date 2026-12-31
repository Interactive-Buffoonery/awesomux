import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import SwiftUI

extension ContentView {

    func deliverPendingSidebarPresentationCommand() {
        guard let command = sidebarPresentationCommandMailbox.pending else { return }
        let deliveryResult = sidebarPresentation.applyPersistentHidden(
            command.isHidden,
            applyNativeVisibility: applyNativeSidebarVisibility)
        switch deliveryResult {
        case .deferredUntilHostReady:
            return
        case .rejected:
            onSidebarPresentationCommandAcknowledged(command.id)
            return
        case .applied:
            break
        }
        if command.isHidden {
            peekModel.hideAll()
        }
        onSidebarPersistentVisibilityChange(command.isHidden)
        if command.shouldFocusSidebar {
            deliveredSidebarFocusRequestID = command.id
        }
        onSidebarPresentationCommandAcknowledged(command.id)
    }

    func clearInitialEmptyFocusIfEligible() {
        guard let hostingWindow,
            initialEmptyFocusClearState.consumeIfEligible(
                hasSelectedSession: sessionStore.selectedSessionID != nil,
                isHostingWindowKey: hostingWindow.isKeyWindow
            )
        else {
            return
        }
        hostingWindow.makeFirstResponder(nil)
    }

    private var sidebarEdgeTabStyle: SidebarEdgeTabPolicy.Style? {
        let hasAttention =
            SidebarEdgeTabPolicy.shouldScanAttention(
                isPersistentlyHidden: sidebarPresentation.userWantsHidden,
                proximity: sidebarPresentation.proximityState,
                isControlActive: controlActiveState != .inactive
            )
            && sessionStore.groups.contains { group in
                group.sessions.contains { session in
                    SidebarEdgeTabPolicy.hasAttention(
                        needsAcknowledgement: session.needsAcknowledgement,
                        unreadNotificationCount: session.unreadNotificationCount
                    )
                }
            }
        let edgeTabStyle = SidebarEdgeTabPolicy.resolve(
            isPersistentlyHidden: sidebarPresentation.userWantsHidden,
            proximity: sidebarPresentation.proximityState,
            hasAttention: hasAttention,
            isControlActive: controlActiveState != .inactive
        )
        return edgeTabStyle
    }

    private func sessionDetail(edgeTabStyle: SidebarEdgeTabPolicy.Style?, sidebarPosition: AppearanceConfig.SidebarPosition) -> some View {
        SessionDetailView(
            session: sessionStore.selectedSession,
            primaryPaneTree: primaryPaneTree,
            sessionStore: sessionStore,
            ghosttyRuntime: ghosttyRuntime,
            onRenameWorkspace: onRenameWorkspace,
            onManagedSSHWorkspaceOffer: onManagedSSHWorkspaceOffer,
            onManageSSHConnection: onManageSSHConnection,
            onReopenClosedWorkspace: onReopenClosedWorkspace,
            onOpenSelectedWorkspaceInIDE: onOpenSelectedWorkspaceInIDE,
            onOpenSelectedWorkspaceInIDEWithApp: onOpenSelectedWorkspaceInIDEWithApp,
            onFooterHeightChange: onTerminalFooterHeightChange,
            hasRecoveryWarning: hasRecoveryWarning,
            edgeTabStyle: edgeTabStyle,
            edgeTabVisibilitySource: sidebarPresentation.visibilitySource,
            sidebarPosition: sidebarPosition,
            onFocusAgentPane: onFocusAgentPane
        )
        .environment(appSettingsStore)
        .environment(documentTabActions)
        .environment(branchChangesCoordinator)
        .environment(remoteMarkdownRefreshCoordinator)
        .environment(remoteMarkdownFetchProgressCoordinator)
        .environment(documentTabActions)
        .environment(\.workspaceTabActions, workspaceTabActions)
        .environment(\.branchChangesRefresh, branchChangesRefresh)
        .environment(\.remoteMarkdownRefresh, remoteMarkdownRefresh)
        .appearanceBridge(appSettingsStore)
    }

    private func workspaceSidebar(
        backgroundedWork: Set<TerminalSession.ID>, promotedSessionID: TerminalSession.ID?, promotionPulseSessionID: TerminalSession.ID?
    ) -> some View {
        SidebarView(
            sessionStore: sessionStore,
            ghosttyRuntime: ghosttyRuntime,
            workspacesWithBackgroundedFloatingWork: backgroundedWork,
            promotedSessionID: promotedSessionID,
            promotionPulseSessionID: promotionPulseSessionID,
            onCloseWorkspace: onCloseWorkspace,
            onClearWorkspace: onClearWorkspace,
            onCloseWorkspaceGroup: onCloseWorkspaceGroup,
            onRenameWorkspace: onRenameWorkspace,
            onSetWorkspaceEmoji: onSetWorkspaceEmoji,
            onRemoveWorkspaceEmoji: onRemoveWorkspaceEmoji,
            onRenameWorkspaceGroup: onRenameWorkspaceGroup,
            onNewWorkspaceGroup: onNewWorkspaceGroup,
            onConnectViaSSH: onConnectViaSSH,
            canMakeWorkspaceManaged: canMakeWorkspaceManaged,
            onMakeWorkspaceManaged: onMakeWorkspaceManaged,
            onOpenQuickSettings: onOpenQuickSettings,
            onOpenAgentSettings: onOpenAgentSettings,
            onShowWelcomeTour: onShowWelcomeTour,
            onToggleCommandPalette: onToggleCommandPalette,
            onFocusPane: onFocusAgentPane,
            focusRequestID: deliveredSidebarFocusRequestID,
            sidebarLiveWidth: sidebarLiveWidth,
            resampleSidebarPointer: {
                splitProxy.resampleSidebarPointer?()
            },
            onSidebarHover: { inside in
                sidebarPresentation.sidebarPointerChanged(inside)
                splitProxy.sidebarPointerChanged?(inside)
            }
        )
        .environment(appSettingsStore)
        .environment(updateController)
        .environment(agentPlugins)
        .environment(peekModel)
        .appearanceBridge(appSettingsStore)
    }

    func content(sidebarWidth: CGFloat) -> some View {
        // Read backgrounded-work HERE in ContentView's body so the @Observable
        // subscription registers at this layer (hoisting the read into the hosted
        // sidebar closure would move the subscription and leave stale dots).
        let backgroundedWork = floatingPanelController.workspacesWithBackgroundedRunningWork
        let promotedSessionID = floatingPanelController.promotedSessionID
        let promotionPulseSessionID = floatingPanelController.promotionPulseSessionID
        let sidebarPosition = appliedSidebarPosition
        let edgeTabStyle = sidebarEdgeTabStyle
        return VStack(spacing: 0) {
            AppTitlebarView(
                session: sessionStore.selectedSession,
                sessionStore: sessionStore,
                sidebarPosition: sidebarPosition,
                hostPresentation: hostPresentation
            )

            SidebarSplitView(
                terminalMinimumWidth: Self.terminalMinimumWidth,
                initialWidth: sidebarWidth,
                proxy: splitProxy,
                hostPresentation: hostPresentation,
                position: sidebarPosition,
                initiallyHidden: !sidebarPresentation.isSidebarVisible,
                edgeTrackingEnabled: sidebarPresentation.userWantsHidden,
                onLiveWidthChange: { width in sidebarLiveWidth.value = width },
                onCommitWidth: { width in commitSidebarWidth(width) },
                onSidebarFocusHandoff: onFocusActiveTerminal,
                onEdgePointerMove: { pointerX, width in
                    sidebarPresentation.pointerMoved(
                        x: pointerX,
                        width: width,
                        position: appliedSidebarPosition
                    )
                },
                onEdgeExit: sidebarPresentation.trackingRegionExited,
                onTrackingAvailabilityLost: {
                    sidebarPresentation.invalidateTransientState()
                },
                onSidebarInteractionChanged: sidebarPresentation.sidebarInteractionChanged,
                sidebar: {
                    workspaceSidebar(
                        backgroundedWork: backgroundedWork, promotedSessionID: promotedSessionID,
                        promotionPulseSessionID: promotionPulseSessionID)
                },
                detail: {
                    sessionDetail(edgeTabStyle: edgeTabStyle, sidebarPosition: sidebarPosition)
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Peek card lives here, above the split, so it can overflow the rail
            // pane onto the terminal. The model's coordinates arrive in the
            // sidebar's whole-window `.global` space; the overlay converts them
            // into its own titlebar-inset space by subtracting its measured
            // origin (INT-790 — see `SidebarPeekModel`'s doc comment).
            // A dedicated leaf view so the per-frame anchorY/tileHeight observation
            // invalidates only it, not ContentView's body (the SidebarLiveWidth
            // scoping discipline — keep the terminal pane off the drag/scroll path).
            .overlay(alignment: .topLeading) {
                SidebarPeekCardOverlay(model: peekModel)
            }
        }
    }
}

extension ContentView {

    func applySidebarPosition(_ position: AppearanceConfig.SidebarPosition) {
        let positionChanged = position != appliedSidebarPosition
        splitProxy.setPosition?(position)
        sidebarPresentation.positionDidChange()
        reconcileSidebarOverlay(transition: .immediate)
        guard positionChanged else { return }
        peekModel.hideAll()
        appliedSidebarPosition = position
        peekModel.updatePosition(position)
    }

    func reconcileSidebarOverlay(transition: SidebarOverlayTransition? = nil) {
        guard sidebarPresentation.userWantsHidden else { return }
        let resolvedTransition =
            transition
            ?? SidebarOverlayTransitionPolicy.resolve(source: sidebarPresentation.visibilitySource)
        Self.reconcileSidebarOverlay(
            presentation: sidebarPresentation,
            peekModel: peekModel,
            proxy: splitProxy,
            transition: resolvedTransition,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    static func reconcileSidebarOverlay(
        presentation: SidebarPresentationModel,
        peekModel: SidebarPeekModel,
        proxy: SidebarSplitProxy,
        transition: SidebarOverlayTransition,
        reduceMotion: Bool
    ) {
        guard presentation.userWantsHidden else { return }
        let presented = presentation.proximityState == .revealed
        let accepted =
            proxy.setOverlayVisible?(presented, transition, reduceMotion) == true
        if presented, !accepted {
            peekModel.hideAll()
            presentation.transientPresentationRejected()
        } else if presentation.proximityState != .revealed {
            peekModel.hideAll()
        }
    }

    /// Wire the multi-pane peek card's click-to-jump once, when the overlay is
    /// installed. Re-resolves the live workspace and confirms the pane still
    /// exists before acting — a pane can close while the card is open.
    /// Navigation does not acknowledge or answer a request. setActivePane still
    /// establishes the destination before terminal focus and the guarded dwell.
    ///
    /// VoiceOver gets the same "Focused pane N" announcement the keyboard
    /// `⌘⌥N` path emits, so an assistive-tech user who triggers the jump from
    /// the tile's per-pane action hears that focus moved.
    func wirePeekSelection() {
        peekModel.onSelectPane = { [weak peekModel] sessionID, paneID in
            guard sessionStore.session(id: sessionID)?.layout.contains(paneID: paneID) == true else {
                peekModel?.hide(for: sessionID)
                return
            }
            sessionStore.selectedSessionID = sessionID
            sessionStore.setActivePane(id: paneID, in: sessionID)
            // Navigation does not answer or dismiss a request; notification dwell remains separate.
            peekModel?.hide(for: sessionID)
            guard let number = sessionStore.session(id: sessionID)?.layout.visiblePaneNumber(for: paneID) else { return }
            TerminalAccessibilityAnnouncer.announce(
                String(
                    localized: "Focused pane \(number)",
                    comment: "VoiceOver announcement when jumping to a pane from the sidebar peek card."
                )
            )
        }
        peekModel.onSelectGroupSession = { [weak peekModel] groupID, sessionID in
            guard sessionStore.session(id: sessionID) != nil else {
                peekModel?.hideGroup(for: groupID)
                return
            }
            sessionStore.selectedSessionID = sessionID
            peekModel?.hideGroup(for: groupID)
        }
        peekModel.onNewSessionInGroup = { [weak peekModel] groupID in
            // Resolve the name at call time: `addSession` keys off it, and the
            // group could have been renamed or closed while the card was up.
            guard let group = sessionStore.groups.first(where: { $0.id == groupID }) else {
                peekModel?.hideGroup(for: groupID)
                return
            }
            // No explicit selection write: `addSession` already commits
            // `selection: .set(...)`, unlike `onSelectGroupSession` above,
            // which selects an existing session and must set it itself.
            _ = sessionStore.addSession(groupName: group.name)
            // Same handoff every sidebar creation path needs (#285) — the card's
            // button holds first responder, so the new surface's mount-time
            // reclaim would decline and the workspace would come up unfocused.
            NewWorkspaceFocusHandoff.vacateFirstResponder(in: NSApp.keyWindow)
            peekModel?.hideGroup(for: groupID)
        }
        peekModel.onPointerChanged = sidebarPresentation.peekPointerChanged
    }

    private func commitSidebarWidth(_ width: CGFloat) {
        let committed = SidebarWidthPolicy.committedWidth(for: width)
        let updatedLastNonCollapsedWidth = SidebarWidthPolicy.updatedLastNonCollapsedWidth(
            currentWidth: committed,
            previousLastNonCollapsedWidth: lastNonCollapsedSidebarWidth
        )
        sidebarWidth = committed
        sidebarLiveWidth.value = committed
        lastNonCollapsedSidebarWidth = updatedLastNonCollapsedWidth
        sidebarWidthPreferenceStore.saveWidth(committed)
        sidebarWidthPreferenceStore.saveLastNonCollapsedWidth(updatedLastNonCollapsedWidth)
        splitProxy.setSelectedWidth?(committed)
    }

    func toggleSidebarWidth() {
        // Read the LIVE rendered width, not the committed `sidebarWidth`: a
        // programmatic clamp (e.g. a window-narrow force-collapse) moves the live
        // width without re-committing, so the committed copy can be stale. Toggling
        // off the stale value inverts the first press (it thinks a collapsed rail is
        // still expanded and re-collapses it).
        let targetWidth = SidebarHiddenWidthTogglePolicy.targetWidth(
            currentWidth: sidebarPresentation.userWantsHidden
                ? SidebarHiddenWidthTogglePolicy.currentWidth(
                    committedWidth: sidebarWidth,
                    liveWidth: sidebarLiveWidth.value,
                    isTemporarilyRevealed: sidebarPresentation.isTemporarilyRevealed
                )
                : sidebarLiveWidth.value,
            lastNonCollapsedWidth: lastNonCollapsedSidebarWidth
        )
        commitSidebarWidth(targetWidth)
    }

}
