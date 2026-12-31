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
    var paneMenuCommands: some Commands {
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
                splitActivePane(on: .top)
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
                                Button("Split Up") { splitPane(on: .top, relativeTo: pane.id, in: session.id) }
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
                moveActivePane(toWorkspaceEdge: .top)
            }
            .keyboardShortcut(shortcut(KeyboardShortcutCatalog.movePaneUp))
            .disabled(!canMoveActivePane(toWorkspaceEdge: .top))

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
    }
}
