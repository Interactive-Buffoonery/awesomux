import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import Foundation
import UnicodeHygiene

extension PaletteCommandContext {
    func documentNavigationCommands() -> [PaletteCommand] {
        [
            PaletteCommand(
                id: KeyboardShortcutCatalog.previousDocumentTab.id,
                title: String(localized: "Previous Tab"),
                subtitle: nil,
                keywords: ["document", "markdown", "tab", "switch"],
                shortcut: KeyboardShortcutCatalog.previousDocumentTab,
                isEnabled: selectedHasMultipleDocumentTabs,
                selectionScope: .documentTab,
                run: actions.previousDocumentTab
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.nextDocumentTab.id,
                title: String(localized: "Next Tab"),
                subtitle: nil,
                keywords: ["document", "markdown", "tab", "switch"],
                shortcut: KeyboardShortcutCatalog.nextDocumentTab,
                isEnabled: selectedHasMultipleDocumentTabs,
                selectionScope: .documentTab,
                run: actions.nextDocumentTab
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.toggleCompanionTabID,
                title: KeyboardShortcutCatalog.companionTabTitle(
                    isCompanion: selected?.layout.firstDocumentGroup?.companion != nil
                ),
                subtitle: nil,
                keywords: ["tab", "split"],
                shortcut: nil,
                isEnabled: !availability.isAnySheetPresented
                    && selected?.layout.canToggleCompanion == true,
                selectionScope: .documentTab,
                run: actions.toggleCompanionTab
            ),
        ]
    }

    func documentActionsCommands() -> [PaletteCommand] {
        [
            PaletteCommand(
                id: KeyboardShortcutCatalog.closeDocumentTab.id,
                title: String(localized: "Close Tab"),
                subtitle: selected?.layout.firstDocumentGroup?.selectedTab?.title,
                keywords: ["document", "markdown", "tab"],
                shortcut: KeyboardShortcutCatalog.closeDocumentTab,
                isEnabled: selectedHasDocumentTabs,
                selectionScope: .documentTab,
                run: actions.closeDocumentTab
            ),
            PaletteCommand(
                id: "viewFiles",
                title: String(
                    localized: "View Files",
                    comment: "Command palette action that opens the Markdown file browser"
                ),
                subtitle: nil,
                keywords: ["files", "markdown", "browse", "folder"],
                shortcut: nil,
                isEnabled: selectedCanViewFiles,
                selectionScope: .pane,
                run: actions.viewFiles
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.resumeAgentSession.id,
                title: "Resume Agent Session",
                subtitle: selectedTranscriptTab?.title,
                keywords: ["agent", "transcript", "resume", "session", "claude", "codex", "pi"],
                shortcut: KeyboardShortcutCatalog.resumeAgentSession,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                // The menu keeps its broader gate to consume the shortcut.
                isContextuallyAvailable: selectedTranscriptTab != nil,
                selectionScope: .documentTab,
                run: actions.resumeAgentSession
            ),
        ]
    }

    func verticalMovesCommands() -> [PaletteCommand] {
        [
            PaletteCommand(
                id: KeyboardShortcutCatalog.movePaneUp.id,
                title: "Move Pane Up",
                subtitle: nil,
                keywords: ["rearrange", "terminal"],
                shortcut: KeyboardShortcutCatalog.movePaneUp,
                isEnabled: canMoveActivePane(
                    id: activePaneID,
                    toWorkspaceEdge: .top,
                    in: selectedSessionID,
                    sessionStore: sessionStore
                ),
                selectionScope: .pane,
                run: actions.movePaneUp
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.movePaneDown.id,
                title: "Move Pane Down",
                subtitle: nil,
                keywords: ["rearrange", "terminal"],
                shortcut: KeyboardShortcutCatalog.movePaneDown,
                isEnabled: canMoveActivePane(
                    id: activePaneID,
                    toWorkspaceEdge: .down,
                    in: selectedSessionID,
                    sessionStore: sessionStore
                ),
                selectionScope: .pane,
                run: actions.movePaneDown
            ),
        ]
    }

    func horizontalMovesCommands() -> [PaletteCommand] {
        [
            PaletteCommand(
                id: KeyboardShortcutCatalog.movePaneLeft.id,
                title: "Move Pane Left",
                subtitle: nil,
                keywords: ["rearrange", "terminal"],
                shortcut: KeyboardShortcutCatalog.movePaneLeft,
                isEnabled: canMoveActivePane(
                    id: activePaneID,
                    toWorkspaceEdge: .left,
                    in: selectedSessionID,
                    sessionStore: sessionStore
                ),
                selectionScope: .pane,
                run: actions.movePaneLeft
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.movePaneRight.id,
                title: "Move Pane Right",
                subtitle: nil,
                keywords: ["rearrange", "terminal"],
                shortcut: KeyboardShortcutCatalog.movePaneRight,
                isEnabled: canMoveActivePane(
                    id: activePaneID,
                    toWorkspaceEdge: .right,
                    in: selectedSessionID,
                    sessionStore: sessionStore
                ),
                selectionScope: .pane,
                run: actions.movePaneRight
            ),
        ]
    }

    func paneTransfersCommands() -> [PaletteCommand] {
        [
            PaletteCommand(
                id: KeyboardShortcutCatalog.swapPaneWithNext.id,
                title: "Swap Pane With Next",
                subtitle: nil,
                keywords: ["rearrange", "terminal"],
                shortcut: KeyboardShortcutCatalog.swapPaneWithNext,
                isEnabled: canSwapActivePane(
                    id: activePaneID,
                    with: nextSwapPaneID,
                    in: selectedSessionID,
                    sessionStore: sessionStore
                ),
                selectionScope: .pane,
                run: actions.swapPaneWithNext
            ),
            PaletteCommand(
                id: "movePaneToNewWorkspace",
                title: "Move Pane to New Workspace",
                subtitle: nil,
                keywords: ["promote", "split", "workspace", "detach"],
                // Chordless: no `KeyboardShortcutCatalog` entry exists to bind,
                // and `KeyBinding` cannot represent the absence of one.
                shortcut: nil,
                isEnabled: canMovePaneToNewWorkspace(
                    id: activePaneID,
                    in: selectedSessionID,
                    sessionStore: sessionStore
                ),
                selectionScope: .pane,
                run: actions.movePaneToNewWorkspace
            ),
            PaletteCommand(
                id: "returnPaneToSourceWorkspace",
                title: "Return Pane to Source Workspace",
                subtitle: nil,
                keywords: ["demote", "undo", "workspace", "split"],
                shortcut: nil,
                isEnabled: canReturnPaneToSourceWorkspace(
                    in: selectedSessionID,
                    sessionStore: sessionStore
                ),
                selectionScope: .workspace,
                run: actions.returnPaneToSourceWorkspace
            ),
        ]
    }
}
