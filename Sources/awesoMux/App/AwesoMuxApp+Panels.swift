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
    func requestSidebarFocus() {
        sidebarCommandTargetAvailability.refresh()
        guard sidebarCommandTargetAvailability.isAvailable else {
            ShortcutDiagnostics.log("stage=requestSidebarFocus blocked=noPrimaryContentWindow")
            return
        }
        guard !isAnySheetPresented else {
            ShortcutDiagnostics.log("stage=requestSidebarFocus blocked=sheetPresented")
            return
        }

        appDelegate.surfacePrimaryWindow()
        ShortcutDiagnostics.log("stage=requestSidebarFocus action=emitRequest")
        sidebarPresentationCommandMailbox.requestFocus()
    }

    func requestSidebarWidthToggle() {
        sidebarCommandTargetAvailability.refresh()
        guard sidebarCommandTargetAvailability.isAvailable else {
            ShortcutDiagnostics.log("stage=requestSidebarWidthToggle blocked=noPrimaryContentWindow")
            return
        }
        guard !isAnySheetPresented else {
            ShortcutDiagnostics.log("stage=requestSidebarWidthToggle blocked=sheetPresented")
            return
        }

        ShortcutDiagnostics.log("stage=requestSidebarWidthToggle action=emitRequest")
        sidebarWidthToggleRequestID = UUID()
    }

    func requestSidebarVisibilityToggle() {
        sidebarCommandTargetAvailability.refresh()
        guard sidebarCommandTargetAvailability.isAvailable else {
            ShortcutDiagnostics.log(
                "stage=requestSidebarVisibilityToggle blocked=noPrimaryContentWindow")
            return
        }
        guard !isAnySheetPresented else {
            ShortcutDiagnostics.log("stage=requestSidebarVisibilityToggle blocked=sheetPresented")
            return
        }
        ShortcutDiagnostics.log("stage=requestSidebarVisibilityToggle action=emitRequest")
        sidebarPresentationCommandMailbox.requestVisibilityToggle(
            currentIsHidden: isSidebarPersistentlyHidden)
    }

    func toggleFloatingPanel() {
        // The menu item disables on sheet-present, but the keyboard shortcut
        // still fires through SwiftUI's command system; guard here too.
        guard !isAnySheetPresented else { return }
        floatingPanelController.toggle(
            relativeTo: NSApp.mainWindow ?? NSApp.keyWindow,
            sessionStore: sessionStore,
            ghosttyRuntime: ghosttyRuntime,
            appSettingsStore: appSettingsStore
        )
    }

    func togglePopUpTerminal() {
        guard !isAnySheetPresented else { return }
        popUpTerminalController.toggle(
            relativeTo: NSApp.awesoMuxPrimaryContentWindow,
            sessionStore: sessionStore,
            ghosttyRuntime: ghosttyRuntime,
            appSettingsStore: appSettingsStore
        )
    }

    func toggleCommandPalette() {
        guard !isAnySheetPresented else { return }
        commandPaletteController.toggle(
            relativeTo: NSApp.mainWindow ?? NSApp.keyWindow,
            presenter: makeCommandPalettePresenter()
        )
    }

    func showKeyboardCheatsheet() {
        guard !isAnySheetPresented else { return }
        let balanceMount = balanceSplitsMount
        keyboardCheatsheetController.show(
            relativeTo: NSApp.mainWindow ?? NSApp.keyWindow,
            canRunShortcut: { canRunKeyboardCheatsheetShortcut(id: $0, balanceMount: balanceMount) },
            runShortcut: { runKeyboardCheatsheetShortcut(id: $0, balanceMount: balanceMount) }
        )
    }

    func toggleKeyboardCheatsheet() {
        guard !isAnySheetPresented else { return }
        let balanceMount = balanceSplitsMount
        keyboardCheatsheetController.toggle(
            relativeTo: NSApp.mainWindow ?? NSApp.keyWindow,
            canRunShortcut: { canRunKeyboardCheatsheetShortcut(id: $0, balanceMount: balanceMount) },
            runShortcut: { runKeyboardCheatsheetShortcut(id: $0, balanceMount: balanceMount) }
        )
    }

    func toggleSessionManager() {
        guard !isAnySheetPresented else { return }
        sessionManagerController.toggle(
            model: sessionManagerModel,
            relativeTo: NSApp.mainWindow ?? NSApp.keyWindow,
            onSelect: selectRecoveredDaemon
        )
    }

    var worktreeRepositorySelectionID: String? {
        guard let session = sessionStore.selectedSession,
            let pane = session.activePane,
            WorkspacePaneCapabilities.terminal(pane).localFileAccess
        else {
            return nil
        }
        return "\(session.id.uuidString)|\(pane.id.uuidString)|\(pane.workingDirectory)"
    }

    func refreshWorktreeRepositoryContext() async {
        // While the manager is open, its own operations (list/create) already
        // re-validate repository identity and fail closed on drift. Swapping
        // `worktreeManagerModel` out from under a VISIBLE panel here would
        // orphan the hosted view on the old model (the controller only
        // rehosts on the next explicit `show()`) and could race an in-flight
        // Create on that old model — simplest correct fix is to not do it.
        guard !worktreeManagerController.isVisible else { return }
        guard let selectionID = worktreeRepositorySelectionID,
            let pane = sessionStore.selectedSession?.activePane
        else {
            worktreeManagerModel = nil
            worktreeManagerController.dismiss()
            return
        }

        let outcome = await LocalGitRepositoryLocator().locate(
            startingAt: URL(fileURLWithPath: pane.workingDirectory)
        )
        guard selectionID == worktreeRepositorySelectionID,
            case .located(let context) = outcome
        else {
            if selectionID == worktreeRepositorySelectionID {
                worktreeManagerModel = nil
                worktreeManagerController.dismiss()
            }
            return
        }
        worktreeManagerModel = WorktreeManagerModel(
            repositoryContext: context,
            sessionStore: sessionStore
        )
    }

    func showWorktreeManager() {
        guard !isAnySheetPresented, let worktreeManagerModel else { return }
        worktreeManagerController.show(
            model: worktreeManagerModel,
            relativeTo: NSApp.mainWindow ?? NSApp.keyWindow,
            presentingCreateForm: false
        )
    }

    // Distinct from `showWorktreeManager`: the palette's "Create Worktree…"
    // should always land in the create flow, even if the panel is already
    // open on something else — `show`, not `toggle`, so a second invocation
    // never dismisses it instead.
    func presentWorktreeCreateForm() {
        guard !isAnySheetPresented, let worktreeManagerModel else { return }
        worktreeManagerController.show(
            model: worktreeManagerModel,
            relativeTo: NSApp.mainWindow ?? NSApp.keyWindow,
            presentingCreateForm: true
        )
    }

    func presentFindInActivePane() {
        healSheetWedgeBeforeGatedCommand()
        guard !isAnySheetPresented,
            let session = sessionStore.selectedSession
        else {
            return
        }
        if let find = UnifiedPatchFindResponder.focused(in: NSApp.keyWindow)?.present {
            find()
            return
        }
        if let search = DocumentSearch.focused(in: NSApp.keyWindow) {
            search.state.present()
            return
        }
        _ = ghosttyRuntime.presentSearch(in: session.activePaneID)
    }

    func presentScrollbackDumpForActivePane() {
        healSheetWedgeBeforeGatedCommand()
        guard !isAnySheetPresented,
            let session = sessionStore.selectedSession
        else {
            return
        }
        _ = ghosttyRuntime.presentScrollbackDump(in: session.activePaneID)
    }
}

extension AwesoMuxApp {
    /// Keyboard/VoiceOver access to reconnect. `beginManualReconnect` no-ops
    /// unless the active pane is showing the disconnected overlay.
    func reconnectActiveRemotePane() {
        guard let session = sessionStore.selectedSession else {
            return
        }
        _ = ghosttyRuntime.reconnectRemotePane(in: session.activePaneID)
    }

    /// The terminfo helper runs in a new local tab and asks for consent before
    /// connecting to the remote host.
    func setUpRemoteTerminalForActivePane() {
        guard let remote = sessionStore.selectedSession?.activePane?.executionPlan.remoteTarget,
            let command = AmxBackend.terminalSetupCommand(for: remote)
        else { return }
        runCommandInNewTab(command: command, tabTitle: remote.sshDestination, pinsTitle: false)
    }

    /// Selects the workspace that owns a daemon (reusing the same selection +
    /// terminal-focus path the command palette uses) so "Jump" lands the user on
    /// the exact live pane. The model resolves both the owning workspace and pane,
    /// so split workspaces do not fall back to whichever pane happened to be active.
    func jumpToDaemonOwner(_ id: TerminalSessionID) {
        guard let target = sessionManagerModel.jumpTarget(for: id) else {
            return
        }
        sessionStore.selectedSessionID = target.sessionID
        appDelegate.surfacePrimaryWindow()
        sessionStore.setActivePane(id: target.paneID, in: target.sessionID)
        PrimaryContentFocusRouter.requestTerminalFocus(
            sessionID: target.sessionID, paneID: target.paneID, sessionStore: sessionStore
        )
    }

    private func selectRecoveredDaemon(_ sessionID: TerminalSession.ID, _ paneID: TerminalPane.ID) {
        guard sessionStore.session(id: sessionID)?.layout.pane(id: paneID) != nil else { return }
        sessionStore.selectedSessionID = sessionID
        sessionStore.setActivePane(id: paneID, in: sessionID)
        appDelegate.surfacePrimaryWindow()
        PrimaryContentFocusRouter.requestTerminalFocus(sessionID: sessionID, paneID: paneID, sessionStore: sessionStore)
    }

    private var balanceSplitsMount: PrimaryPaneTree.Mount? {
        guard ghosttyRuntime.isReady,
            let session = sessionStore.selectedSession,
            let mount = primaryPaneTree.mount,
            mount.key == PrimaryPaneTreeContext.key(store: sessionStore, runtime: ghosttyRuntime, sessionID: session.id)
        else { return nil }
        return mount
    }

    var balanceSplitsTarget: (mount: PrimaryPaneTree.Mount, size: CGSize)? {
        guard !isAnySheetPresented,
            let session = sessionStore.selectedSession, case .split = session.layout,
            let mount = balanceSplitsMount,
            let size = primaryPaneTree.balanceSize(for: mount)
        else { return nil }
        return (mount, size)
    }

    @discardableResult
    func performBalanceSplits(expectedMount: PrimaryPaneTree.Mount?) -> Bool {
        if let target = balanceSplitsTarget, target.mount == expectedMount,
            sessionStore.balanceSplits(in: target.mount.key.sessionID, size: target.size)
        {
            return true
        }
        signalBalanceSplitsUnavailable()
        return false
    }

    func signalBalanceSplitsUnavailable() {
        NSSound.beep()
        let announcement = String(
            localized: "The current pane splits could not be balanced.",
            comment: "Accessibility announcement when Balance Splits is unavailable or the workspace is too small."
        )
        let toastID = UUID()
        quickRunToast = QuickRunToast(
            id: toastID,
            command: String(localized: "Balance Splits"),
            output: announcement,
            state: .notice(kicker: String(localized: "Unavailable"))
        )
        scheduleQuickRunToastDismissal(id: toastID)
        DispatchQueue.main.async {
            postAccessibilityAnnouncement(announcement)
        }
    }
}
