import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPIAccess
import DesignSystem
import SwiftUI
import UnicodeHygiene
import UniformTypeIdentifiers
import os
@preconcurrency import UserNotifications

extension AwesoMuxApp {
    /// Pane-scoped title only — no window fallback. The Pane menu's
    /// close button calls `closeActivePane()`, which no-ops without a
    /// selection, so "Close Window" would be a lie on that surface.
    var closePaneMenuTitle: String {
        guard let session = sessionStore.selectedSession else { return String(localized: "Close Pane") }
        if session.layout.firstDocumentGroup?.selectedTerminal?.id == session.activePaneID {
            return String(localized: "Close Terminal Tab")
        }
        return session.layout.paneCount == 1 ? String(localized: "Close Workspace") : String(localized: "Close Pane")
    }

    var closeShortcutTitle: String {
        sessionStore.selectedSession == nil ? "Close Window" : closePaneMenuTitle
    }

    var isAnySheetPresented: Bool {
        AppDialog.primary?.attachedSheet is AwModal
            || terminalBrowserSettings.setupRequest != nil
            || workspaceEditRequest != nil
            || paneEditRequest != nil
            || workspaceGroupCreateRequest != nil
            || remoteWorkspaceGroupCreateRequest != nil
            || sshWorkspaceConnectRequest != nil
            || workspaceGroupRenameRequest != nil
            || projectTranscriptBrowserRequest != nil
            || missionControlPresented
            || quickSettingsRequest != nil
            || remoteMarkdownPathOpenRequest != nil
            || remoteFileContextEditor.isPresented
            || sshFeaturesPresenter.request != nil
            || ghosttyRuntime.isScrollbackDumpSheetPresented
    }

    var floatingPanelMenuTitle: String {
        let base = floatingPanelController.isVisible ? "Hide Floating Panel" : "Show Floating Panel"
        guard floatingPanelController.hasBackgroundedRunningWork(for: sessionStore.selectedSession?.id) else {
            return base
        }
        return "\(base) (running)"
    }

    var popUpTerminalMenuTitle: String {
        // Mirror toggle()'s actual behavior: it only minimizes when the panel
        // is expanded AND key; anything else (minimized, hidden-on-deactivate,
        // expanded-but-unfocused) re-presents it.
        let willMinimize = popUpTerminalController.isExpanded && popUpTerminalController.isPanelFocused
        return willMinimize ? "Minimize Terminal Companion" : "Show Terminal Companion"
    }

    var commandPaletteMenuTitle: String {
        let action = commandPaletteController.isVisible ? "Hide" : "Show"
        return "\(action) Command Palette"
    }

    var sidebarVisibilityMenuTitle: String {
        SidebarVisibilityActionTitle.resolve(isHidden: isSidebarPersistentlyHidden)
    }

    func closeActivePaneOrWindow() {
        healSheetWedgeBeforeGatedCommand()
        if sessionManagerController.hideIfKeyWindow() {
            return
        }

        if worktreeManagerController.hideIfKeyWindow() {
            return
        }

        if keyboardCheatsheetController.hideIfKeyWindow() {
            return
        }

        if commandPaletteController.hideIfKeyWindow() {
            return
        }

        if aboutPanelController.hideIfKeyWindow() {
            return
        }

        if firstRunTourController.hideIfKeyWindow() {
            return
        }

        let orderedWindows = NSApp.orderedWindows
        let popUpWindow = popUpTerminalController.ownedWindow
        let floatingWindow = floatingPanelController.ownedWindow
        let closeTarget = TerminalPanelCommandRouter.target(
            popUpIsKey: popUpWindow?.isKeyWindow == true,
            floatingIsKey: floatingWindow?.isKeyWindow == true,
            // Expanded, not `isVisible`: a minimized companion is a parked
            // corner tab, and letting it claim Cmd-W would swallow pane-close
            // app-wide while the tab sits in the corner.
            popUpIsVisible: popUpTerminalController.isExpanded,
            floatingIsVisible: floatingPanelController.isVisible,
            popUpOrder: popUpWindow.flatMap(orderedWindows.firstIndex),
            floatingOrder: floatingWindow.flatMap(orderedWindows.firstIndex)
        )
        if closeTarget == .popUp, popUpTerminalController.performCloseShortcut() {
            return
        }
        if closeTarget == .floating, floatingPanelController.hideIfVisible() {
            return
        }

        // This routed ⌘W command stays enabled for floating surfaces. Stop
        // here while a sheet is up so it cannot close the pane behind the
        // sheet or send `performClose` to the sheet's own key window.
        guard !isAnySheetPresented, AppDialog.primary?.attachedSheet == nil else { return }

        // Cmd-W is a global menu command — it fires regardless of which window
        // holds key. When an auxiliary scene window (Settings, About) is key,
        // close THAT window instead of destroying a pane in the primary window
        // behind it. Fail-closed on role: an unclassified/primary key window
        // (including the primary before its role is assigned) falls through to
        // normal pane routing rather than being force-closed.
        if let keyWindow = NSApp.keyWindow,
            AwesoMuxWindowRole.isAuxiliaryCloseTarget(keyWindow.awesoMuxWindowRole)
        {
            keyWindow.performClose(nil)
            return
        }

        guard sessionStore.selectedSessionID != nil else {
            NSApp.keyWindow?.performClose(nil)
            return
        }
        closeActivePane()
    }

    @discardableResult
    func splitActivePane(on edge: PaneMoveEdge) -> TerminalPane.ID? {
        guard let session = sessionStore.selectedSession, let pane = session.activePane else { return nil }
        return splitPane(on: edge, relativeTo: pane.id, in: session.id)
    }

    @discardableResult
    func splitPane(on edge: PaneMoveEdge, relativeTo sourcePaneID: TerminalPane.ID, in sessionID: TerminalSession.ID)
        -> TerminalPane.ID?
    {
        guard sessionStore.selectedSessionID == sessionID,
            let paneID = sessionStore.splitPane(on: edge, relativeTo: sourcePaneID, in: sessionID)
        else { return nil }

        ghosttyRuntime.noteInteractiveSplit(paneID, from: sourcePaneID)
        Self.announceSplit(on: edge)
        return paneID
    }

    static func announceSplit(on edge: PaneMoveEdge) {
        let announcement: String
        switch edge {
        case .left:
            announcement = String(
                localized: "Split pane left",
                comment: "VoiceOver announcement after creating a vertical split to the left of the target pane."
            )
        case .up:
            announcement = String(
                localized: "Split pane up",
                comment: "VoiceOver announcement after creating a horizontal split above the target pane."
            )
        case .right:
            announcement = String(
                localized: "Split pane right",
                comment: "VoiceOver announcement after creating a vertical split to the right of the target pane."
            )
        case .down:
            announcement = String(
                localized: "Split pane down",
                comment: "VoiceOver announcement after creating a horizontal split below the target pane."
            )
        }
        TerminalAccessibilityAnnouncer.announce(announcement)
    }

    func openLocalShellTab() {
        openShellTab(local: true)
    }

    func openTerminalBrowser() {
        guard !isAnySheetPresented, let session = sessionStore.selectedSession else { return }
        // A minimized window defers the surface that the browser launch waits for.
        appDelegate.surfacePrimaryWindowIfNotVisible()
        terminalBrowserSettings.requestOpen(in: session.id, from: session.activePaneID)
    }

    func openShellTab() {
        openShellTab(local: false)
    }

    func openShellTab(local: Bool) {
        guard !isAnySheetPresented, let session = sessionStore.selectedSession else { return }
        documentTabActions.perform {
            guard let paneID = sessionStore.openShellTab(in: session.id, local: local) else { return }
            PrimaryContentFocusRouter.requestTerminalFocus(sessionID: session.id, paneID: paneID, sessionStore: sessionStore)
        }
    }

    func closeActivePane() {
        guard let session = sessionStore.selectedSession else { return }
        requestClosePane(session.activePaneID, in: session.id, requiresActivePane: true)
    }

    func requestClosePane(_ paneID: TerminalPane.ID, in sessionID: TerminalSession.ID, requiresActivePane: Bool = false) {
        guard sessionStore.selectedSessionID == sessionID else { return }
        let key = "pane:\(paneID.uuidString)"
        guard remoteCloseRefreshesInFlight.insert(key).inserted else { return }
        let capturedIdentity = remoteCloseIdentity(for: [sessionID])
        Task { @MainActor in
            defer { remoteCloseRefreshesInFlight.remove(key) }
            await refreshRemoteCloseEvidence(in: [sessionID], paneIDs: [paneID])
            guard sessionStore.selectedSessionID == sessionID,
                !requiresActivePane || sessionStore.session(id: sessionID)?.activePaneID == paneID,
                remoteCloseIdentity(for: [sessionID]) == capturedIdentity
            else { return }
            performClosePane(paneID, in: sessionID)
        }
    }

    @MainActor
    private func performClosePane(_ targetPaneID: TerminalPane.ID, in sessionID: TerminalSession.ID) {
        guard let source = sessionStore.session(id: sessionID) else { return }
        if let group = source.layout.firstDocumentGroup, let companion = group.companion,
            group.companionTab?.document != nil,
            companion.anchorPaneID == targetPaneID
                || (group.entries.count == 2 && group.selectedTerminal?.id == targetPaneID)
        {
            var canReturnDocument = false
            documentTabActions.perform {
                canReturnDocument = true
            }
            guard canReturnDocument else { return }
        }
        let actionSession = workspaceActionSession(source)
        ghosttyRuntime.refreshTerminalQuitConfirmationRisks(in: sessionStore)
        guard let session = sessionStore.session(id: sessionID),
            let targetPane = session.layout.pane(id: targetPaneID)
        else { return }

        // Last pane = the workspace: route through the same soft-close funnel as
        // the sidebar X (confirm gate, floating-slot eviction, recently-closed
        // capture) instead of recycling the shell in place. ⇧⌘T reopens.
        // `alsoGateOnPaneActionConfirm: true` — this is still logically a pane
        // action (⌘W), so a user who only enabled the pane-confirm toggle
        // (not the workspace one) keeps that protection here too.
        if session.layout.paneCount == 1 {
            closeWorkspace(actionSession, alsoGateOnPaneActionConfirm: true)
            return
        }

        confirmAndClosePane(targetPane, session: session, actionSession: actionSession)
    }

    private func confirmAndClosePane(_ targetPane: TerminalPane, session: TerminalSession, actionSession: TerminalSession) {
        let targetPaneID = targetPane.id
        let action: DestructivePaneActionConfirmationPolicy.Action
        // One clock read for the gate, the risk-reason recompute, and the
        // silent-close log — see `logCloseRiskConfirmation`'s seam warning.
        let now = Date()
        switch DestructivePaneActionConfirmationPolicy.decision(
            session: session,
            workspaces: appSettingsStore.workspaces.value,
            targetPaneID: targetPaneID,
            now: now
        ) {
        case .unavailable:
            return
        case let .proceedWithoutPrompt(resolvedAction):
            logSilentBridgedCloseIfNeeded(for: targetPane, at: now)
            action = resolvedAction
        case let .prompt(resolvedAction):
            // `.prompt` is only ever returned when the policy already found
            // the target pane at risk (see `DestructivePaneActionConfirmationPolicy.decision`),
            // but recomputing here — rather than hardcoding `true` — keeps this
            // call site honest if that gate ever changes independently.
            let riskReason = targetPane.closeRiskReason(at: now)
            switch confirmDestructivePaneActionIfNeeded(
                resolvedAction,
                in: session,
                displayedTitle: actionSession.title,
                riskReason: riskReason,
                at: now,
                targetPane: targetPane
            ) {
            case .suppressed:
                return
            case .userCancelled:
                announcePaneActionCancelled(resolvedAction)
                return
            case .proceed:
                action = resolvedAction
            }
        }

        switch action {
        case .restartShell:
            // Single-pane sessions route to closeWorkspace(_:) above before this
            // policy runs, so the pane policy never resolves .restartShell here.
            assertionFailure("single-pane routes to closeWorkspace before the pane policy")
        case .closePane:
            closeConfirmedPane(targetPaneID, session: session, actionSession: actionSession)
        case .closeWorkspace:
            assertionFailure("workspace close does not route through the pane action policy")
        }
    }

    private func closeConfirmedPane(_ targetPaneID: TerminalPane.ID, session: TerminalSession, actionSession: TerminalSession) {
        let sessionID = session.id
        let refreshed = sessionStore.session(id: sessionID)
        switch DestructivePaneActionConfirmationPolicy.confirmedCloseAction(
            session: refreshed,
            targetPaneID: targetPaneID
        ) {
        case .alreadyClosed:
            return

        case .closeWorkspace:
            guard let refreshed else { return }
            var refreshedActionSession = refreshed
            refreshedActionSession.title = actionSession.title
            closeWorkspace(refreshedActionSession, alsoGateOnPaneActionConfirm: false)
            return

        case .closePane:
            guard
                case let .pane(closedPaneID) = sessionStore.closePane(
                    id: targetPaneID,
                    in: sessionID
                )
            else { return }
            ghosttyRuntime.discardSurface(for: closedPaneID)
            if session.activePaneID == targetPaneID,
                session.layout.firstDocumentGroup?.selectedTerminal?.id == targetPaneID,
                let document = sessionStore.session(id: sessionID)?.layout.firstDocumentGroup?.selectedTab
            {
                documentTabActions.requestFocus(for: document.id, in: sessionID)
            } else if session.layout.firstDocumentGroup?.companion?.tabID == targetPaneID,
                let active = sessionStore.session(id: sessionID)?.activePaneID
            {
                PrimaryContentFocusRouter.requestTerminalFocus(
                    sessionID: sessionID, paneID: active, sessionStore: sessionStore
                )
            }
            announcePaneClosed()
        }
    }

    @MainActor
    func refreshRemoteCloseEvidence(
        in workspaceIDs: [TerminalSession.ID],
        paneIDs: Set<TerminalPane.ID>? = nil
    ) async {
        var targets: [(TerminalSession.ID, TerminalPane.ID)] = []
        let now = Date()
        for workspaceID in workspaceIDs {
            guard let session = sessionStore.session(id: workspaceID) else { continue }
            for pane in session.panes where paneIDs?.contains(pane.id) ?? true {
                guard case .ssh(let execution) = pane.executionPlan,
                    execution.persistenceOwner == .localAmx,
                    pane.freshRemoteForegroundLiveness(at: now) == nil
                else { continue }
                targets.append((workspaceID, pane.id))
            }
        }
        let refreshes = targets.map { workspaceID, paneID in
            Task { @MainActor in
                await ghosttyRuntime.refreshRemoteForegroundLiveness(
                    workspaceID: workspaceID,
                    paneID: paneID,
                    in: sessionStore
                )
            }
        }
        for refresh in refreshes {
            await refresh.value
        }
    }

    struct RemoteClosePane: Equatable {
        let paneID: TerminalPane.ID
        let terminalSessionID: TerminalSessionID
        let executionPlan: PaneExecutionPlan
    }

    struct RemoteCloseIdentity: Equatable {
        let workspaces: [(TerminalSession.ID, [RemoteClosePane])]

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.workspaces.elementsEqual(rhs.workspaces) { left, right in
                left.0 == right.0 && left.1 == right.1
            }
        }
    }

    func remoteCloseIdentity(
        for workspaceIDs: [TerminalSession.ID]
    ) -> RemoteCloseIdentity {
        RemoteCloseIdentity(
            workspaces: workspaceIDs.compactMap { workspaceID in
                guard let session = sessionStore.session(id: workspaceID) else { return nil }
                return (
                    workspaceID,
                    session.panes.map {
                        .init(
                            paneID: $0.id,
                            terminalSessionID: $0.terminalSessionID,
                            executionPlan: $0.executionPlan
                        )
                    }
                )
            }
        )
    }

    /// Restart the active shell in place, for single- or multi-pane sessions.
    /// Always confirm this deliberate destructive command, like `clearWorkspace`,
    /// rather than applying the routed ⌘W risk gate. The dialog copy still branches
    /// on risk; only the decision to show the prompt is unconditional.
    func restartActiveShell() {
        guard let actionSession = selectedWorkspaceActionSession() else { return }
        ghosttyRuntime.refreshTerminalQuitConfirmationRisks(in: sessionStore)
        guard let refreshed = sessionStore.session(id: actionSession.id), let target = refreshed.activePane else { return }
        let now = Date()
        let riskReason = target.closeRiskReason(at: now)

        switch confirmDestructivePaneActionIfNeeded(
            .restartShell,
            in: refreshed,
            displayedTitle: actionSession.title,
            riskReason: riskReason,
            at: now,
            targetPane: target
        ) {
        case .suppressed:
            return
        case .userCancelled:
            announcePaneActionCancelled(.restartShell)
            return
        case .proceed:
            break
        }
        // The modal alert runs a nested event loop. An exit can select a
        // surviving split or replace the shell in the same pane.
        guard let selected = sessionStore.selectedSession, selected.id == refreshed.id,
            let current = selected.activePane, current.id == target.id,
            current.terminalSessionID == target.terminalSessionID
        else {
            announcePaneActionCancelled(.restartShell)
            return
        }
        GhosttySurfaceNSView.recycleAndAnnounce(
            sessionID: refreshed.id,
            sessionStore: sessionStore,
            runtime: ghosttyRuntime
        )
    }

    private func announcePaneClosed() {
        let announcement = String(
            localized: "Pane closed",
            comment: "VoiceOver announcement after a pane is closed inside the active workspace (multi-pane case)."
        )
        postAccessibilityAnnouncement(announcement)
    }

    private func announcePaneActionCancelled(_ action: DestructivePaneActionConfirmationPolicy.Action) {
        let announcement: String
        switch action {
        case .restartShell:
            announcement = String(
                localized: "Restart shell cancelled",
                comment: "VoiceOver announcement after cancelling a restart-shell confirmation dialog."
            )
        case .closePane:
            announcement = String(
                localized: "Close pane cancelled",
                comment: "VoiceOver announcement after cancelling a close-pane confirmation dialog."
            )
        case .closeWorkspace:
            assertionFailure("workspace close cancellation uses the workspace close path")
            return
        }
        postAccessibilityAnnouncement(announcement)
    }
}
