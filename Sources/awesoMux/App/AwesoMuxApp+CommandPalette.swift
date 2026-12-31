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
    func makeCommandPalettePresenter() -> PalettePresenter {
        let balanceMount = balanceSplitsTarget?.mount
        let sessionTitles = sessionStore.sidebarResolvedTitles()
        let workspaceTarget = sessionStore.selectedSession.map { session in
            PaletteWorkspaceActionTarget(
                sessionID: session.id,
                activePaneID: session.activePaneID,
                isSinglePane: session.layout.paneCount == 1,
                selectedDocumentTabID: session.layout.firstDocumentGroup?.selectedTabID,
                displayedTitle: sessionTitles[session.id] ?? session.displayTitle()
            )
        }
        return PalettePresenter(
            sessionGroups: sessionStore.groups,
            sessionTitles: sessionTitles,
            commands: currentPaletteCommands(
                selectedWorkspaceTitle: workspaceTarget?.displayedTitle
            ),
            workspaceTarget: workspaceTarget,
            selectSession: { sessionID in
                guard let session = sessionStore.session(id: sessionID) else {
                    signalPaletteTargetUnavailable()
                    return false
                }
                sessionStore.selectedSessionID = sessionID
                appDelegate.surfacePrimaryWindow()
                PrimaryContentFocusRouter.requestTerminalFocus(
                    sessionID: sessionID, paneID: session.activePaneID, sessionStore: sessionStore
                )
                return true
            },
            runCommand: { invocation in
                runPaletteCommand(invocation, balanceMount: balanceMount)
            },
            runQuickRun: { invocation, surface in
                runQuickRun(invocation, surface: surface)
            }
        )
    }

    private func runPaletteCommand(
        _ invocation: PaletteCommandInvocation, balanceMount: PrimaryPaneTree.Mount?
    ) -> Bool {
        // Every selection-sensitive command, including the special workspace
        // cases below, must fail closed before it can act on its snapshot.
        guard
            invocation.canResolveAgainstCurrentSelection(
                sessionID: sessionStore.selectedSessionID,
                paneID: sessionStore.selectedSession?.activePaneID,
                documentTabID: sessionStore.selectedSession?.layout.firstDocumentGroup?.selectedTabID,
                isSinglePane: sessionStore.selectedSession.map { $0.layout.paneCount == 1 }
            )
        else {
            if invocation.commandID == KeyboardShortcutCatalog.balanceSplits.id {
                signalBalanceSplitsUnavailable()
            } else {
                signalPaletteTargetUnavailable()
            }
            return false
        }

        if invocation.commandID == KeyboardShortcutCatalog.balanceSplits.id {
            return performBalanceSplits(expectedMount: balanceMount)
        }

        if let target = invocation.workspaceTarget {
            switch invocation.commandID {
            case KeyboardShortcutCatalog.renameWorkspace.id:
                guard let session = sessionStore.session(id: target.sessionID) else {
                    signalPaletteTargetUnavailable()
                    return false
                }
                guard !isAnySheetPresented else {
                    signalPaletteTargetUnavailable()
                    return false
                }
                requestRenameWorkspace(session)
                return true
            case KeyboardShortcutCatalog.closeWorkspace.id:
                guard !isAnySheetPresented else {
                    signalPaletteTargetUnavailable()
                    return false
                }
                guard var session = sessionStore.session(id: target.sessionID) else {
                    signalPaletteTargetUnavailable()
                    return false
                }
                session.title = target.displayedTitle
                closeWorkspace(session)
                return true
            case KeyboardShortcutCatalog.clearWorkspace.id:
                guard var session = sessionStore.session(id: target.sessionID) else {
                    signalPaletteTargetUnavailable()
                    return false
                }
                guard !isAnySheetPresented else {
                    signalPaletteTargetUnavailable()
                    return false
                }
                session.title = target.displayedTitle
                clearWorkspace(session)
                return true
            default:
                break
            }
        }

        guard runPaletteCommand(id: invocation.commandID) else {
            signalPaletteTargetUnavailable()
            return false
        }
        return true
    }

    private func runPaletteCommand(id commandID: PaletteCommand.ID) -> Bool {
        let registryCommand = PaletteCommandRegistry.command(id: commandID, in: currentRegistryPaletteCommands())
        let command =
            registryCommand
            ?? PaletteCommandRegistry.command(id: commandID, in: currentPaletteCommands())
        guard let command,
            command.isEnabled
        else {
            // A custom command deleted between palette-open and Enter is
            // absent from the freshly rebuilt list, so it lands here instead
            // of reaching `runCustomCommand`'s stale-id guard. Route it there
            // so the "no longer exists" feedback actually fires.
            if let customCommandID = PaletteCommand.customCommandUUID(fromID: commandID) {
                runCustomCommand(id: customCommandID)
                return true
            }
            if let setupID = PaletteCommand.agentSetupUUID(fromID: commandID) {
                runAgentSetup(id: setupID)
                return true
            }
            // An entry reopened elsewhere or TTL-expired is absent from the rebuilt
            // palette list. The palette has already dismissed, so match menu/Dock
            // stale-entry feedback rather than silently ignoring the command.
            if commandID.hasPrefix(PaletteCommandRegistry.reopenRecentIDPrefix) {
                signalReopenEntryUnavailable()
                return true
            }
            return false
        }
        command.run()
        return true
    }

    func canRunKeyboardCheatsheetShortcut(
        id commandID: KeyboardShortcutEntry.ID, balanceMount: PrimaryPaneTree.Mount?
    ) -> Bool {
        if commandID == KeyboardShortcutCatalog.balanceSplits.id {
            guard let target = balanceSplitsTarget else { return false }
            return target.mount == balanceMount
        }
        let commands = currentRegistryPaletteCommands()
        guard let command = PaletteCommandRegistry.command(id: commandID, in: commands) else {
            return false
        }
        return command.isEnabled
    }

    func runKeyboardCheatsheetShortcut(
        id commandID: KeyboardShortcutEntry.ID, balanceMount: PrimaryPaneTree.Mount?
    ) -> Bool {
        if commandID == KeyboardShortcutCatalog.balanceSplits.id {
            return performBalanceSplits(expectedMount: balanceMount)
        }
        return runPaletteCommand(id: commandID)
    }
}

extension AwesoMuxApp {
    private func currentRegistryPaletteCommands(selectedWorkspaceTitle: String? = nil) -> [PaletteCommand] {
        sidebarCommandTargetAvailability.refresh()
        let presentedWorkspaceTitle =
            selectedWorkspaceTitle
            ?? sessionStore.selectedSession.flatMap {
                sessionStore.sidebarResolvedTitle(for: $0.id)
            }
        return PaletteCommandRegistry.commands(
            sessionStore: sessionStore,
            availability: PaletteCommandAvailability(
                isAnySheetPresented: isAnySheetPresented,
                isOpenInIDEEnabled: appSettingsStore.workspaces.value.openInIDEEnabled,
                isSidebarHidden: isSidebarPersistentlyHidden,
                isSidebarCommandTargetAvailable: sidebarCommandTargetAvailability.isAvailable,
                isWorktreeManagerAvailable: worktreeManagerModel != nil && !isAnySheetPresented,
                canBalanceSplits: balanceSplitsTarget != nil
            ),
            actions: paletteActions,
            selectedWorkspaceTitle: presentedWorkspaceTitle,
            keyboard: keyboardConfig
        )
    }

    private func currentPaletteCommands(selectedWorkspaceTitle: String? = nil) -> [PaletteCommand] {
        var commands = currentRegistryPaletteCommands(selectedWorkspaceTitle: selectedWorkspaceTitle)
        // One jump command per owned or detachedRestorable daemon — the only two
        // lifecycles that have a reachable workspace pane to land on. The daemon
        // rows are snapshotted from the model at palette-open time (matching the
        // existing pattern for sessionGroups), so the list reflects the state
        // when the palette was summoned rather than trying to live-update.
        for row in sessionManagerModel.rows
        where row.lifecycle == .owned || row.lifecycle == .detachedRestorable {
            let daemonID = row.id
            let label = row.owner ?? row.id.rawValue
            commands.append(
                PaletteCommand(
                    id: "daemonJump.\(row.id.rawValue)",
                    title: "Jump to Session: \(label)",
                    subtitle: "Background session",
                    keywords: ["session", "daemon", "jump", "bridge", "background"],
                    shortcut: nil,
                    isEnabled: true,
                    selectionScope: .none,
                    run: { [self] in
                        jumpToDaemonOwner(daemonID)
                    }
                ))
        }
        for customCommand in customCommandStore.commands {
            let commandID = customCommand.id
            commands.append(
                .customCommand(
                    customCommand,
                    selectionScope: .pane,
                    run: { [self] in
                        runCustomCommand(id: commandID)
                    }))
        }
        for (index, setup) in agentSetupStore.setups.enumerated() where setup.enabled {
            commands.append(
                .agentSetup(setup, position: index + 1) { [self] in
                    runAgentSetup(id: setup.id)
                })
        }
        // One direct-apply row per checked-in layout preset, snapshotted at
        // palette-open time like the daemon rows above. The source session and
        // its anchor are captured HERE and baked into the command id, so a
        // stale row (selection or active pane changed while the palette sat
        // open) cannot silently resolve against a different session's
        // same-named preset when `runPaletteCommand` rebuilds this list fresh
        // at Enter time — the id simply won't be present in the rebuild and
        // the row is a no-op, matching every other id-keyed palette command.
        // The preset name and file are still re-validated and re-read at run
        // time (via `applyLayoutPreset`'s own load), so a preset deleted
        // between summon and Enter still fails with the normal load alert.
        if !isAnySheetPresented, let selected = sessionStore.selectedSession {
            let anchor = layoutPresetAnchorDirectory(for: selected)
            let sessionID = selected.id
            for presetName in LayoutPresetStore.listPresetNames(forWorkingDirectory: anchor) {
                commands.append(
                    PaletteCommand(
                        id: "applyLayoutPreset.\(sessionID).\(anchor).\(presetName)",
                        title: "Apply Layout: \(presetName)",
                        subtitle: "Layout preset",
                        keywords: ["layout", "preset", "split", "apply"],
                        shortcut: nil,
                        isEnabled: true,
                        selectionScope: .pane,
                        run: { [self] in
                            applyLayoutPreset(named: presetName, sessionID: sessionID, anchorDirectory: anchor)
                        }
                    ))
            }
        }
        return commands
    }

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
            splitUp: { splitActivePane(on: .up) },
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
                moveActivePane(toWorkspaceEdge: .up)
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
