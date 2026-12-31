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
    @CommandsBuilder
    var applicationCommands: some Commands {
        AboutCommands(aboutPanelController: aboutPanelController)
        SettingsCommands(
            reloadConfiguration: reloadGhosttyConfiguration,
            reloadShortcut: shortcut(KeyboardShortcutCatalog.reloadGhosttyConfiguration)
        )
        NewWorkspaceCommands(
            sessionStore: sessionStore,
            appSettingsStore: appSettingsStore,
            shortcut: shortcut(KeyboardShortcutCatalog.newWorkspace)
        )

        CommandGroup(after: .appInfo) {
            Button(
                String(
                    localized: "Check for Updates…",
                    comment: "App menu command that explicitly checks for awesoMux updates"
                )
            ) {
                updateController.checkForUpdates()
            }
            .disabled(!updateController.canCheckForUpdates)
        }

        CommandGroup(after: .newItem) {
            Button(
                String(localized: "Set Remote File Context…", comment: "Command to configure the active pane remote file context")
            ) {
                setRemoteFileContext()
            }
            .disabled(sessionStore.selectedSession?.activePane?.executionPlan != .local || isAnySheetPresented)
            Button("Open Markdown File…") {
                openMarkdownFile()
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.openMarkdownFile))
            .disabled(sessionStore.selectedSession == nil || isAnySheetPresented)

            Button("Open in IDE…") {
                openSelectedWorkspaceInIDE()
            }
            .disabled(!canOpenSelectedSessionInIDE || isAnySheetPresented)
        }

        // Cmd-W binding lives in `.saveItem` (the File-menu Save slot, which
        // awesoMux doesn't use) so SwiftUI's built-in Close-Window command
        // doesn't reclaim the chord. See `docs/adr/0002-window-close-keybinding-model.md`
        // for why Cmd-W = close-pane (last pane now closes the workspace via
        // closeWorkspace(_:) rather than the ADR's original silent recycle).
        //
        // Empty-state fallback: when no session is selected, Cmd-W closes
        // the app window via `performClose:` — the user has nothing to
        // close at the pane layer, and a swallowed shortcut is a worse
        // outcome than honouring the macOS muscle-memory of "Cmd-W
        // dismisses the foreground window."
        CommandGroup(replacing: .saveItem) {
            Button(closeShortcutTitle) {
                closeActivePaneOrWindow()
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.closePane))
        }

        // MARK: - View menu

        CommandGroup(after: .sidebar) {
            Button("Mission Control", action: presentMissionControl)
                .keyboardShortcut(shortcut(KeyboardShortcutCatalog.missionControl))
                .disabled(
                    isAnySheetPresented || !sidebarCommandTargetAvailability.isAvailable
                        || !hasMissionControlWorkspaces)

            Button("Focus Sidebar", action: requestSidebarFocus)
                .keyboardShortcut(shortcut(KeyboardShortcutCatalog.focusSidebar))
                .disabled(
                    isAnySheetPresented || !sidebarCommandTargetAvailability.isAvailable)

            Button("Collapse/Expand Sidebar", action: requestSidebarWidthToggle)
                .keyboardShortcut(shortcut(KeyboardShortcutCatalog.toggleSidebarWidth))
                .disabled(
                    isAnySheetPresented || !sidebarCommandTargetAvailability.isAvailable)

            Button(sidebarVisibilityMenuTitle, action: requestSidebarVisibilityToggle)
                .keyboardShortcut(shortcut(KeyboardShortcutCatalog.toggleSidebarVisibility))
                .disabled(
                    isAnySheetPresented || !sidebarCommandTargetAvailability.isAvailable)

            Divider()

            Button(floatingPanelMenuTitle) {
                toggleFloatingPanel()
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.toggleFloatingPanel))
            .disabled(isAnySheetPresented)

            Button(popUpTerminalMenuTitle) {
                togglePopUpTerminal()
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.togglePopUpTerminal))
            .disabled(isAnySheetPresented)

            Button(commandPaletteMenuTitle) {
                // A `.keyboardShortcut` auto-repeats while held. Gate repeats only here:
                // sidebar and palette callers must not depend on ambient `NSApp.currentEvent`,
                // which reflects the last dispatched event rather than their invocation.
                guard !(NSApp.currentEvent?.type == .keyDown && NSApp.currentEvent?.isARepeat == true) else {
                    ShortcutDiagnostics.log("stage=commandPaletteMenuAction repeat=true action=ignore")
                    return
                }
                toggleCommandPalette()
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.toggleCommandPalette))
            .disabled(isAnySheetPresented)

            Button("Session Manager") {
                toggleSessionManager()
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.sessionManager))
            .disabled(isAnySheetPresented)

            // AppKit appends its own "Enter Full Screen" below this group.
            // Without a trailing separator our items run straight into it.
            Divider()
        }

        // MARK: - Workspace menu

        CommandMenu("Workspace") {
            Button("New Workspace in Current Directory") {
                sessionStore.addSession(
                    workingDirectory: sessionStore.selectedSession?.workingDirectory
                )
                appDelegate.surfacePrimaryWindow()
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.newWorkspaceInCurrentDirectory))
            .disabled(sessionStore.selectedSession == nil)

            Button("New Workspace Group…") {
                requestNewWorkspaceGroup()
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.newWorkspaceGroup))
            .disabled(isAnySheetPresented)

            Button("New Remote Workspace Group…") {
                requestNewRemoteWorkspaceGroup()
            }
            .disabled(isAnySheetPresented)

            // An empty group tree gives `SSHWorkspaceGroupTargeting` no destination,
            // so the command would silently do nothing.
            Button("Connect via SSH…") { requestConnectViaSSH() }
                .disabled(isAnySheetPresented || sessionStore.groups.isEmpty)

            Button("Make This Workspace Managed…") {
                requestManagedSSHWorkspaceConversion()
            }
            .disabled(selectedManagedSSHConversionTarget == nil || isAnySheetPresented)

            Button(
                String(
                    localized: "Manage Worktrees…",
                    comment: "Workspace menu action that opens Worktree Manager."
                )
            ) {
                showWorktreeManager()
            }
            .disabled(worktreeManagerModel == nil || isAnySheetPresented)

            Divider()

            Button("Rename Workspace…") {
                requestRenameSelectedWorkspace()
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.renameWorkspace))
            .disabled(sessionStore.selectedSession == nil || isAnySheetPresented)

            Button(
                sessionStore.selectedSession?.emoji == nil
                    ? String(localized: "Set Emoji…", comment: "Opens the emoji editor for a workspace with no emoji.")
                    : String(localized: "Replace Emoji…", comment: "Opens the emoji editor to replace the workspace emoji.")
            ) {
                if let session = sessionStore.selectedSession { requestSetWorkspaceEmoji(session) }
            }
            .disabled(sessionStore.selectedSession == nil || isAnySheetPresented)

            if let session = sessionStore.selectedSession, session.emoji != nil {
                Button(String(localized: "Remove Emoji", comment: "Clears the workspace emoji badge.")) {
                    sessionStore.setWorkspaceEmoji(id: session.id, emoji: nil)
                }
                .disabled(isAnySheetPresented)
            }

            Button(
                sessionStore.selectedSession.map { sessionStore.isPinned($0.id) } == true
                    ? String(
                        localized: "Unpin Workspace",
                        comment: "Main-menu action that removes the selected workspace from the sidebar's pinned section.")
                    : String(
                        localized: "Pin Workspace",
                        comment: "Main-menu action that pins the selected workspace to the top of the sidebar.")
            ) {
                guard let selected = sessionStore.selectedSession else { return }
                sessionStore.togglePin(sessionID: selected.id)
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.togglePinWorkspace))
            .disabled(sessionStore.selectedSession == nil || isAnySheetPresented)

            // Presets capture the whole workspace's split arrangement, not a
            // single pane — `saveLayoutPresetForSelectedWorkspace()` is scoped
            // to the workspace, and ADR-0027 documents them living here.
            Button("Save Layout as Preset…") {
                saveLayoutPresetForSelectedWorkspace()
            }
            .disabled(sessionStore.selectedSession == nil || isAnySheetPresented)

            Button("Apply Layout Preset…") {
                applyLayoutPresetViaPicker()
            }
            .disabled(sessionStore.selectedSession == nil || isAnySheetPresented)

            Divider()

            Button("Close Workspace") {
                closeSelectedSession()
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.closeWorkspace))
            .disabled(sessionStore.selectedSessionID == nil || isAnySheetPresented)

            Button("Reopen Closed Workspace") {
                reopenMostRecentlyClosedWorkspace()
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.reopenClosedWorkspace))
            .disabled(!sessionStore.canReopenClosedWorkspace)

            // The Dock "Recent Workspaces" twin identifies entries by sessionID:
            // at most one reopen entry per sessionID, drained before restore.
            let recentWorkspaces = sessionStore.recentWorkspaces(
                limit: SessionStore.maxRecentlyClosed
            )
            Menu("Recently Closed") {
                ForEach(recentWorkspaces, id: \.sessionID) { entry in
                    Button(DockRecentWorkspaceMenu.displayTitle(for: entry)) {
                        reopenRecentWorkspace(entry)
                    }
                }
            }
            .disabled(recentWorkspaces.isEmpty)

            Divider()

            // Separate Clear from reversible actions: it is permanent and unrecoverable.
            Button("Clear Workspace") {
                clearSelectedSession()
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.clearWorkspace))
            .disabled(sessionStore.selectedSessionID == nil || isAnySheetPresented)

            Divider()

            Button("Mark Workspace as Seen") {
                if let id = sessionStore.selectedSessionID {
                    sessionStore.markWorkspaceSeen(id: id)
                }
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.acknowledgeWorkspace))
            .disabled(!selectedSessionCanMarkSeen || isAnySheetPresented)

            Button("Next Agent Needing Me") {
                focusNextAgentNeedingAttention()
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.nextAgentNeedingAttention))
            .disabled(isAnySheetPresented)

            Button("Focus Permission Prompt") {
                focusPermissionPrompt()
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.focusPermissionPrompt))
            .disabled(sessionStore.selectedSessionID == nil || isAnySheetPresented)

            Button("Clear All Notifications") {
                sessionStore.acknowledgeAllSessions()
            }
            .disabled(!sessionStore.hasAttentionToDismiss || isAnySheetPresented)

            Divider()

            let jumpRows = DockRecentWorkspaceMenu.openWorkspaceRows(
                groups: sessionStore.groups,
                liftedSessionIDs: sessionStore.liftedSessionIDs,
                pinnedSessionIDs: sessionStore.pinnedSessionIDs,
                activeID: sessionStore.selectedSessionID
            )
            ForEach(
                Array(shortcuts(KeyboardShortcutCatalog.jumpWorkspaces).enumerated()),
                id: \.element.id
            ) { offset, binding in
                // Label with the real workspace title ⌘N lands on; both this
                // list and the jump action resolve through the same lifted-first
                // order, so index ↔ title stays aligned. Out-of-range slots keep
                // the generic "Jump to Workspace N" and stay rendered but
                // disabled: SwiftUI releases an unrendered row's chord.
                Button(offset < jumpRows.count ? jumpRows[offset].title : binding.action) {
                    runWorkspaceJumpShortcut(atFlatIndex: offset)
                }
                .keyboardShortcut(binding)
                .disabled(!canRunWorkspaceShortcut(hasTarget: hasWorkspace(atFlatIndex: offset)))
            }

            Button("Previous Workspace") {
                runPreviousWorkspaceShortcut()
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.previousWorkspace))
            .disabled(!canRunWorkspaceShortcut(hasTarget: hasMultipleSessions))

            Button("Next Workspace") {
                runNextWorkspaceShortcut()
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.nextWorkspace))
            .disabled(!canRunWorkspaceShortcut(hasTarget: hasMultipleSessions))

            if let shortcutDiagnosticsURL = ShortcutDiagnostics.fileURL {
                Divider()

                Button("Copy Shortcut Diagnostics Path") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(shortcutDiagnosticsURL.path, forType: .string)
                }
            }

            #if DEBUG
                Divider()

                Button("Debug: Fire Needs Attention on Active Workspace") {
                    if let id = sessionStore.selectedSessionID {
                        sessionStore.markSessionNeedsAttention(id: id, unreadNotificationDelta: 1)
                    }
                }
                .disabled(sessionStore.selectedSessionID == nil)

                Button("Debug: Set Active Workspace Waiting") {
                    if let id = sessionStore.selectedSessionID {
                        sessionStore.setDebugAgentState(
                            id: id,
                            agentState: .waiting,
                            clearsAttention: true
                        )
                    }
                }
                .disabled(sessionStore.selectedSessionID == nil)
            #endif
        }

        // MARK: - Pane menu

        CommandMenu("Pane") {
            Button("Split Right") {
                splitActivePane(on: .right)
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.splitRight))
            .disabled(sessionStore.selectedSession == nil)

            Button("Split Down") {
                splitActivePane(on: .down)
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.splitDown))
            .disabled(sessionStore.selectedSession == nil)

            Button("Split Left") {
                splitActivePane(on: .left)
            }
            .disabled(sessionStore.selectedSession == nil)

            Button("Split Up") {
                splitActivePane(on: .up)
            }
            .disabled(sessionStore.selectedSession == nil)

            if let session = sessionStore.selectedSession, session.layout.splitTreePaneIDs.count > 1 {
                Menu("Split Relative to Pane") {
                    ForEach(session.layout.splitTreePaneIDs, id: \.self) { paneID in
                        if let pane = session.layout.splitTreePane(id: paneID),
                            let number = session.layout.visiblePaneNumber(for: paneID)
                        {
                            Menu(String(localized: "Pane \(number) · \(pane.title)")) {
                                Button("Split Left") { splitPane(on: .left, relativeTo: pane.id, in: session.id) }
                                Button("Split Right") { splitPane(on: .right, relativeTo: pane.id, in: session.id) }
                                Button("Split Up") { splitPane(on: .up, relativeTo: pane.id, in: session.id) }
                                Button("Split Down") { splitPane(on: .down, relativeTo: pane.id, in: session.id) }
                            }
                        }
                    }
                }
            }

            Button("Balance Splits") { [mount = balanceSplitsTarget?.mount] in
                performBalanceSplits(expectedMount: mount)
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.balanceSplits))
            .disabled(balanceSplitsTarget == nil)

            Divider()

            // Same conditional as the File-menu binding: closeActivePane()
            // routes single-pane sessions through closeWorkspace(_:), so
            // the title has to match what actually happens.
            Button(closePaneMenuTitle) {
                closeActivePane()
            }
            .disabled(sessionStore.selectedSessionID == nil || isAnySheetPresented)

            Button("Rename Pane…") {
                requestRenameActivePane()
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.renamePane))
            .disabled((sessionStore.selectedSession?.layout.paneCount ?? 0) <= 1 || isAnySheetPresented)

            Divider()

            Button("Find in Pane") {
                presentFindInActivePane()
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.find))
            .disabled(sessionStore.selectedSessionID == nil || isAnySheetPresented)

            Button("Show Scrollback") {
                presentScrollbackDumpForActivePane()
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.scrollbackDump))
            .disabled(sessionStore.selectedSessionID == nil || isAnySheetPresented)

            Button(
                String(
                    localized: "Browse Project Transcripts",
                    comment: "Heading of the current-project agent transcript browser"
                )
            ) {
                browseProjectTranscripts()
            }
            .disabled(sessionStore.selectedSessionID == nil || isAnySheetPresented)

            // Keep the command enabled when the transcript is unavailable: the user can
            // act on the reason reported instead of guessing why it is disabled.
            Button(
                String(
                    localized: "Open Agent Transcript",
                    comment: "Workspace menu item that opens the active pane's agent session as a document"
                )
            ) {
                openAgentTranscriptForActivePane()
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.openAgentTranscript))
            .disabled(sessionStore.selectedSessionID == nil || isAnySheetPresented)

            // Keep the command enabled when no branch diff is available so it can
            // explain the reason. Several causes are actionable by the user.
            Button(
                String(
                    localized: "Show Branch Changes",
                    comment: "Workspace menu item that opens the active pane's branch diff as a document"
                )
            ) {
                showBranchChangesForActivePane()
            }
            .disabled(sessionStore.selectedSessionID == nil || isAnySheetPresented)
            Divider()

            Button(
                String(
                    localized: "Open Pull Request",
                    comment: "Menu command to open the local branch’s live pull request")
            ) {
                openPullRequestForActivePane()
            }
            .disabled(sessionStore.selectedSession?.activePane == nil || isAnySheetPresented)

            Button(KeyboardShortcutCatalog.openGitHubIssueTitle, action: openGitHubIssueForActivePane)
                .disabled(sessionStore.selectedSession?.activePane == nil || isAnySheetPresented)

            Button("Grow Active Pane") {
                sessionStore.resizeActiveSplit(by: 0.05)
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.growActivePane))
            .disabled(!selectedSessionHasMultiplePanes)

            Button("Shrink Active Pane") {
                sessionStore.resizeActiveSplit(by: -0.05)
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.shrinkActivePane))
            .disabled(!selectedSessionHasMultiplePanes)

            Divider()

            Button("Previous Pane") {
                paneFocusCommandHandler.focusPane(.previous)
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.previousPane))
            .disabled(!selectedSessionHasMultiplePanes)

            Button("Next Pane") {
                paneFocusCommandHandler.focusPane(.next)
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.nextPane))
            .disabled(!selectedSessionHasMultiplePanes)

            // Always render every slot. Per ADR-0002 SwiftUI claims a chord
            // even when the command is disabled, so a rendered row is how
            // awesoMux holds ⌥⌘N; dropping the row hands the chord to
            // libghostty. Matches the ⌘1–9 workspace jump rows above.
            ForEach(
                Array(shortcuts(KeyboardShortcutCatalog.focusPaneBindings).enumerated()),
                id: \.element.id
            ) { offset, binding in
                let paneIndex = offset + 1
                Button(binding.action) {
                    paneFocusCommandHandler.focusPane(at: paneIndex)
                }
                .keyboardShortcut(binding)
                .disabled(paneIndex > selectedSessionPaneCount)
            }

            // The transcript tab's Resume button refuses first responder, so this
            // command provides access with Full Keyboard Access.
            Button(
                String(
                    localized: "Resume Agent Session",
                    comment: "Workspace menu item that stages the selected transcript's resume command in its terminal"
                )
            ) {
                resumeSelectedTranscriptSession()
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.resumeAgentSession))
            // Gated like its neighbours, NOT on whether a transcript tab is
            // selected. A disabled command does not consume its key
            // equivalent, so gating on the tab let ⌃⌘R fall through to
            // libghostty, which echoed a CSI-u sequence into the shell.
            // With no transcript selected the command now runs and says so.
            .disabled(sessionStore.selectedSessionID == nil || isAnySheetPresented)

            Divider()

            Button("Move Pane Up") {
                moveActivePane(toWorkspaceEdge: .up)
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.movePaneUp))
            .disabled(!canMoveActivePane(toWorkspaceEdge: .up))

            Button("Move Pane Down") {
                moveActivePane(toWorkspaceEdge: .down)
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.movePaneDown))
            .disabled(!canMoveActivePane(toWorkspaceEdge: .down))

            Button("Move Pane Left") {
                moveActivePane(toWorkspaceEdge: .left)
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.movePaneLeft))
            .disabled(!canMoveActivePane(toWorkspaceEdge: .left))

            Button("Move Pane Right") {
                moveActivePane(toWorkspaceEdge: .right)
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.movePaneRight))
            .disabled(!canMoveActivePane(toWorkspaceEdge: .right))

            Button("Swap Pane With Next") {
                swapActivePaneWithNext()
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.swapPaneWithNext))
            .disabled(!canSwapActivePaneWithNext)

            Divider()

            // Cross-workspace moves, grouped apart from the
            // in-workspace rearrange rows above. Deliberately chordless —
            // no `KeyboardShortcutCatalog` entry, so ADR-0002's
            // render-the-row-to-hold-the-chord rule has nothing to hold.
            Button("Move Pane to New Workspace") {
                moveActivePaneToNewWorkspace()
            }
            .disabled(!canMoveActivePaneToNewWorkspace)

            Button("Return Pane to Source Workspace") {
                returnActivePaneToSourceWorkspace()
            }
            .disabled(!canReturnActivePaneToSourceWorkspace)

            Divider()

            Button(KeyboardShortcutCatalog.openTerminalBrowser.action, action: openTerminalBrowser)
                .keyboardShortcut(shortcut(KeyboardShortcutCatalog.openTerminalBrowser))
                .disabled(sessionStore.selectedSessionID == nil || isAnySheetPresented)

            Button(KeyboardShortcutCatalog.browserSettingsTitle) { openSettingsWindow(section: .browser) }
                .disabled(isAnySheetPresented)

            let activePaneIsRemote = sessionStore.selectedSession?.activePane?.executionPlan.remoteTarget != nil
            Button(
                activePaneIsRemote ? String(localized: "New Remote Terminal") : KeyboardShortcutCatalog.newShellTab.action,
                action: openShellTab
            )
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.newShellTab))
            .disabled(sessionStore.selectedSessionID == nil || isAnySheetPresented)

            if activePaneIsRemote {
                Button(String(localized: "New Local Terminal"), action: openLocalShellTab)
                    .disabled(sessionStore.selectedSessionID == nil || isAnySheetPresented)
            }

            // The tab strip's close buttons refuse first responder, so these commands
            // provide keyboard access. `selectDocumentTab` posts the same "Now showing"
            // VoiceOver announcement as other selection paths.
            Button(String(localized: "Previous Tab")) {
                selectAdjacentDocumentTab(offset: -1)
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.previousDocumentTab))
            .disabled(!selectedSessionHasMultipleDocumentTabs)

            Button(String(localized: "Next Tab")) {
                selectAdjacentDocumentTab(offset: 1)
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.nextDocumentTab))
            .disabled(!selectedSessionHasMultipleDocumentTabs)

            Button(
                KeyboardShortcutCatalog.companionTabTitle(
                    isCompanion: sessionStore.selectedSession?.layout.firstDocumentGroup?.companion != nil
                )
            ) {
                if let id = sessionStore.selectedSessionID { toggleCompanionTab(in: id) }
            }
            .disabled(
                isAnySheetPresented || AppDialog.primary?.attachedSheet != nil
                    || sessionStore.selectedSession?.layout.canToggleCompanion != true
            )

            Button(String(localized: "Close Tab")) {
                closeSelectedDocumentTab()
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.closeDocumentTab))
            .disabled(!selectedSessionHasDocumentTabs)
        }

        CommandGroup(replacing: .help) {
            Button("Keyboard Shortcuts") {
                // A real `.keyboardShortcut` auto-repeats its action while
                // held. Keep this scoped to the menu action so Settings and
                // palette callers never depend on ambient `NSApp.currentEvent`.
                guard !(NSApp.currentEvent?.type == .keyDown && NSApp.currentEvent?.isARepeat == true) else {
                    ShortcutDiagnostics.log("stage=keyboardCheatsheetMenuAction repeat=true action=ignore")
                    return
                }
                toggleKeyboardCheatsheet()
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.showKeyboardCheatsheet))
            .disabled(isAnySheetPresented)

            // Use the sidebar footer's feedback URL and picker so Help provides the
            // same flow through the keyboard and outside the sidebar.
            Button("Report a Bug or Suggest a Feature…") {
                NSWorkspace.shared.open(SidebarStatusFooter.feedbackURL)
            }
        }
    }
}
