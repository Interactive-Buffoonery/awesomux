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
        if hideKeyAuxiliaryPanel() { return }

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

    private func hideKeyAuxiliaryPanel() -> Bool {
        sessionManagerController.hideIfKeyWindow()
            || worktreeManagerController.hideIfKeyWindow()
            || keyboardCheatsheetController.hideIfKeyWindow()
            || commandPaletteController.hideIfKeyWindow()
            || aboutPanelController.hideIfKeyWindow()
            || firstRunTourController.hideIfKeyWindow()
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
}
