import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import GhosttyKit
import os

extension GhosttySurfaceNSView {
    func update(
        sessionStore: SessionStore,
        session: TerminalSession,
        pane: TerminalPane,
        enabledAgentRuntimeFileDropSources: Set<AgentRuntimeSource>,
        grokIconEnabled: Bool
    ) {
        let terminalSessionRepointed = self.pane.terminalSessionID != pane.terminalSessionID
        let bridgeExecutionPlanChanged = self.pane.executionPlan != pane.executionPlan
        let localPermissionEligibility = LocalPermissionPresentation.isEligible(
            executionPlan: pane.executionPlan, compactTerminalKind: sessionStore.compactTerminalKind
        )
        let localPermissionPresentationChanged =
            self.sessionStore !== sessionStore || localPermissionPresentationEligible != localPermissionEligibility
        let bridgePreflightIdentityChanged =
            sessionID != session.id
            || paneID != pane.id
            || terminalSessionRepointed
            || bridgeExecutionPlanChanged
        let (shouldRestartBridgePreflight, fetchProgressIdentityChanged) = prepareForBinding(
            sessionStore: sessionStore, session: session, pane: pane, bridgePreflightIdentityChanged: bridgePreflightIdentityChanged)
        let permissionIdentityChanged = bridgePreflightIdentityChanged
        if permissionIdentityChanged || localPermissionPresentationChanged {
            runtime.localPermissionCoordinator.retire(paneID: paneID)
        }
        if paneID != pane.id {
            localPermissionLaunchEnvironment = nil
        }
        bindPane(
            sessionStore: sessionStore, session: session, pane: pane, terminalSessionRepointed: terminalSessionRepointed,
            bridgeExecutionPlanChanged: bridgeExecutionPlanChanged)
        updatePermissionPresentation(
            sessionStore: sessionStore, session: session, pane: pane,
            eligible: localPermissionEligibility, changed: permissionIdentityChanged || localPermissionPresentationChanged)
        if fetchProgressIdentityChanged {
            RemoteMarkdownFetchProgressCoordinator.shared.registerSurface(
                self,
                sessionID: session.id,
                paneID: pane.id
            )
        }
        if pane.remoteReconnect != nil, window?.firstResponder === self {
            window?.makeFirstResponder(nil)
        }
        self.enabledAgentRuntimeFileDropSources = enabledAgentRuntimeFileDropSources
        self.grokIconEnabled = grokIconEnabled
        applyTerminalBackstopBackgroundColor()
        if shouldRestartBridgePreflight || lifecycleState.bridgePreflightTask != nil {
            scheduleSurfaceCreationIfNeeded()
        }
        updateReconnectAccessibility(for: pane)
        sizeDidChange(contentSize)
    }

    private func updatePermissionPresentation(
        sessionStore: SessionStore, session: TerminalSession, pane: TerminalPane, eligible: Bool, changed: Bool
    ) {
        localPermissionPresentationEligible = eligible
        if changed,
            let environment = localPermissionLaunchEnvironment,
            environment.localPermissionDescriptorEnabled, eligible
        {
            _ = runtime.localPermissionCoordinator.install(
                workspaceID: session.id, paneID: pane.id, eventFile: environment.eventFileURL,
                presentationContext: { [weak store = sessionStore] target in
                    guard let store else { return nil }
                    return LocalPermissionPresentation.context(for: target, in: store)
                }
            )
        }
    }

    private func prepareForBinding(
        sessionStore: SessionStore, session: TerminalSession, pane: TerminalPane, bridgePreflightIdentityChanged: Bool
    ) -> (restartPreflight: Bool, fetchIdentityChanged: Bool) {
        if bridgePreflightIdentityChanged || self.sessionStore !== sessionStore {
            resetPendingSurfaceKeyEvents()
            terminalEventState.codexQuestion = nil
            terminalEventState.lastDetectedVisibleText = ""
            terminalEventState.lastDetectedAgentKind = nil
            terminalEventState.lastDetectedForegroundIncarnation = nil
            terminalEventState.lastObservedAgentText = nil
        }
        if bridgePreflightIdentityChanged {
            clearNativeRemotePwd()
        }
        synchronizeRemotePwdGeneration(sessionID: session.id, current: pane)
        let bridgePolicyDisabled =
            lifecycleState.bridgePreflightTask != nil
            && !runtime.isCommandBridgeEnabled
        let bridgePreflightPolicyInvalidated =
            lifecycleState.bridgePreflightTask != nil
            && !BridgeAttachDecision.shouldRunPreflight(
                bridgeEnabled: runtime.isCommandBridgeEnabled,
                executionPlan: pane.executionPlan,
                attachCommandAvailable: true,
                errorLatched: commandBridgeEnactor.errorLatched
            )
        if bridgePreflightPolicyInvalidated || bridgePolicyDisabled {
            discardPendingSurfaceKeyEvents()
        }
        let fetchProgressIdentityChanged = sessionID != session.id || paneID != pane.id
        var shouldRestartBridgePreflight =
            (bridgePreflightIdentityChanged || bridgePreflightPolicyInvalidated)
            && invalidateBridgePreflight()
        if bridgePolicyDisabled {
            clearCommandBridgeStateForLocalShellFallback()
            shouldRestartBridgePreflight = false
        }
        return (shouldRestartBridgePreflight, fetchProgressIdentityChanged)
    }

    private func bindPane(
        sessionStore: SessionStore, session: TerminalSession, pane: TerminalPane, terminalSessionRepointed: Bool,
        bridgeExecutionPlanChanged: Bool
    ) {
        if self.sessionStore !== sessionStore || self.sessionID != session.id || self.paneID != pane.id
            || self.pane.terminalSessionID != pane.terminalSessionID || self.pane.executionPlan != pane.executionPlan
        {
            terminalEventState.bindingRevision &+= 1
            terminalEventState.lastAcceptedAttentionCue = nil
            terminalEventState.lastDetectedVisibleText = ""
        }
        self.sessionStore = sessionStore
        self.session = session
        self.sessionID = session.id
        if terminalSessionRepointed || bridgeExecutionPlanChanged {
            commandBridgeEnactor.handleSessionRepoint()
        }
        if terminalSessionRepointed {
            resetSearchStateForSurfaceTeardown()
            terminalAccessibilityScreenContentsCache.invalidate()
            cancelAccessibilityOutputAnnouncement()
            terminalEventState.lastAccessibilityScrollbar = nil
            scrollbar = nil
            scrollContainer?.surfaceMetricsDidChange()
            widestObservedScrollbackColumns = 0
            // A repointed session has a different (or no) process behind it;
            // a leftover trusted incarnation from the PRIOR pane must never be
            // read as evidence for this one. Not load-bearing for correctness
            // (verdict already requires an exact pid/start-time match against
            // the freshly observed foreground process), but keeps the ivar
            // from ever holding another pane's identity.
            terminalEventState.verifiedWaitingForegroundIncarnation = nil
            terminalEventState.codexHooksDelivered = nil
        }
        self.pane = pane
        self.paneID = pane.id
    }
}
