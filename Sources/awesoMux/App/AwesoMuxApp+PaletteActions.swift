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
    var paletteActions: PaletteAppActions {
        PaletteAppActions(
            newWorkspace: {
                sessionStore.addSession(
                    groupName: appSettingsStore.workspaces.value.defaultGroup
                )
                appDelegate.surfacePrimaryWindow()
            },
            newWorkspaceInCurrentDirectory: {
                sessionStore.addSession(
                    workingDirectory: sessionStore.selectedSession?.workingDirectory
                )
                appDelegate.surfacePrimaryWindow()
            },
            newWorkspaceGroup: requestNewWorkspaceGroup,
            newRemoteWorkspaceGroup: requestNewRemoteWorkspaceGroup,
            connectViaSSH: { requestConnectViaSSH() },
            makeThisWorkspaceManaged: { requestManagedSSHWorkspaceConversion() },
            renameWorkspace: requestRenameSelectedWorkspace,
            renamePane: requestRenameActivePane,
            resetPaneTitle: requestResetActivePaneTitle,
            closeWorkspace: closeSelectedSession,
            clearWorkspace: clearSelectedSession,
            reopenClosedWorkspace: reopenMostRecentlyClosedWorkspace,
            reopenRecent: reopenRecentWorkspace,
            splitRight: {
                splitActivePane(on: .right)
            },
            splitDown: {
                splitActivePane(on: .down)
            },
            splitLeft: { splitActivePane(on: .left) },
            splitUp: { splitActivePane(on: .top) },
            balanceSplits: { [mount = balanceSplitsTarget?.mount] in
                performBalanceSplits(expectedMount: mount)
            },
            closePane: closeActivePane,
            restartShell: restartActiveShell,
            find: presentFindInActivePane,
            scrollbackDump: presentScrollbackDumpForActivePane,
            browseProjectTranscripts: browseProjectTranscripts,
            openAgentTranscript: openAgentTranscriptForActivePane,
            showBranchChanges: showBranchChangesForActivePane,
            openPullRequest: { openPullRequestForActivePane() },
            openGitHubIssue: openGitHubIssueForActivePane,
            reconnectRemotePane: reconnectActiveRemotePane,
            setUpRemoteTerminal: setUpRemoteTerminalForActivePane,
            growActivePane: {
                sessionStore.resizeActiveSplit(by: 0.05)
            },
            shrinkActivePane: {
                sessionStore.resizeActiveSplit(by: -0.05)
            },
            previousPane: {
                paneFocusCommandHandler.focusPane(.previous)
            },
            nextPane: {
                paneFocusCommandHandler.focusPane(.next)
            },
            previousDocumentTab: {
                selectAdjacentDocumentTab(offset: -1)
            },
            nextDocumentTab: {
                selectAdjacentDocumentTab(offset: 1)
            },
            toggleCompanionTab: {
                if let id = sessionStore.selectedSessionID { toggleCompanionTab(in: id) }
            },
            closeDocumentTab: closeSelectedDocumentTab,
            openTerminalBrowser: openTerminalBrowser,
            browserSettings: { openSettingsWindow(section: .browser) },
            newShellTab: openShellTab,
            newLocalShellTab: openLocalShellTab,
            resumeAgentSession: resumeSelectedTranscriptSession,
            movePaneUp: {
                moveActivePane(toWorkspaceEdge: .top)
            },
            movePaneDown: {
                moveActivePane(toWorkspaceEdge: .down)
            },
            movePaneLeft: {
                moveActivePane(toWorkspaceEdge: .left)
            },
            movePaneRight: {
                moveActivePane(toWorkspaceEdge: .right)
            },
            swapPaneWithNext: swapActivePaneWithNext,
            movePaneToNewWorkspace: moveActivePaneToNewWorkspace,
            returnPaneToSourceWorkspace: returnActivePaneToSourceWorkspace,
            focusPane: { paneIndex in
                paneFocusCommandHandler.focusPane(at: paneIndex)
            },
            acknowledgeWorkspace: {
                if let id = sessionStore.selectedSessionID {
                    // Workspace-scoped like the menu item and banner button
                    // that share this command's name — the active-pane-only
                    // ack silently no-ops when attention sits on a sibling
                    // pane in a split.
                    sessionStore.markWorkspaceSeen(id: id)
                }
            },
            nextAgentNeedingAttention: focusNextAgentNeedingAttention,
            focusPermissionPrompt: focusPermissionPrompt,
            clearAllNotifications: {
                sessionStore.acknowledgeAllSessions()
            },
            toggleFloatingPanel: toggleFloatingPanel,
            togglePopUpTerminal: togglePopUpTerminal,
            toggleCommandPalette: toggleCommandPalette,
            missionControl: presentMissionControl,
            focusSidebar: requestSidebarFocus,
            toggleSidebarWidth: requestSidebarWidthToggle,
            toggleSidebarVisibility: requestSidebarVisibilityToggle,
            jumpWorkspace: { index in
                selectWorkspace(atFlatIndex: index)
                if sessionStore.selectedSessionID != nil {
                    appDelegate.surfacePrimaryWindow()
                }
            },
            previousWorkspace: {
                selectWorkspaceRelative(offset: -1)
                if sessionStore.selectedSessionID != nil {
                    appDelegate.surfacePrimaryWindow()
                }
            },
            nextWorkspace: {
                selectWorkspaceRelative(offset: 1)
                if sessionStore.selectedSessionID != nil {
                    appDelegate.surfacePrimaryWindow()
                }
            },
            togglePinWorkspace: {
                guard let id = sessionStore.selectedSessionID else { return }
                sessionStore.togglePin(sessionID: id)
            },
            recenterPalette: {
                commandPaletteController.recenter()
            },
            openSettings: { openSettingsWindow() },
            reloadGhosttyConfiguration: reloadGhosttyConfiguration,
            openInIDE: openSelectedWorkspaceInIDE,
            showKeyboardCheatsheet: toggleKeyboardCheatsheet,
            setRemoteFileContext: setRemoteFileContext,
            openMarkdownFile: openMarkdownFile,
            viewFiles: requestViewFiles,
            openSessionManager: toggleSessionManager,
            saveLayoutPreset: saveLayoutPresetForSelectedWorkspace,
            applyLayoutPreset: applyLayoutPresetViaPicker,
            openRecentLink: { value, sessionID, paneID in
                Task { @MainActor in
                    await GhosttyRuntime.openRecentLink(
                        value,
                        in: sessionID,
                        associatedWith: paneID,
                        sessionStore: sessionStore
                    )
                }
            },
            openWorktreeManager: showWorktreeManager,
            createWorktree: presentWorktreeCreateForm,
            openWorktree: showWorktreeManager,
            showWelcomeTour: { firstRunTourController.show() }
        )
    }

    func openSelectedWorkspaceInIDE() {
        guard appSettingsStore.workspaces.value.openInIDEEnabled,
            !isAnySheetPresented,
            let session = sessionStore.selectedSession,
            IDEOpenTarget.isEligible(session: session)
        else {
            return
        }

        appDelegate.surfacePrimaryWindowIfNotVisible()
        IDEOpener.openInIDE(session: session, settings: appSettingsStore)
    }
}
