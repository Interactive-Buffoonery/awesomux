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

        paneMenuCommands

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
