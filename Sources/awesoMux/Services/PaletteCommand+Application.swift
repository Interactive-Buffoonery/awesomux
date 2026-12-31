import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import Foundation
import UnicodeHygiene

extension PaletteCommandContext {
    func settingsCommands() -> [PaletteCommand] {
        [
            PaletteCommand(
                id: "openSettings",
                title: "Open Settings",
                subtitle: nil,
                keywords: ["preferences", "configuration"],
                shortcut: nil,
                isEnabled: true,
                selectionScope: .none,
                run: actions.openSettings
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.reloadGhosttyConfiguration.id,
                title: KeyboardShortcutCatalog.reloadGhosttyConfiguration.action,
                subtitle: nil,
                keywords: ["reload", "ghostty", "configuration", "settings", "refresh"],
                shortcut: KeyboardShortcutCatalog.reloadGhosttyConfiguration,
                isEnabled: true,
                selectionScope: .none,
                run: actions.reloadGhosttyConfiguration
            ),
            PaletteCommand(
                id: "showWelcomeTour",
                title: "Show Welcome Tour",
                subtitle: nil,
                keywords: ["onboarding", "help", "intro", "dave"],
                shortcut: nil,
                isEnabled: true,
                selectionScope: .none,
                run: actions.showWelcomeTour
            ),
            PaletteCommand(
                id: "openInIDE",
                title: "Open in IDE…",
                subtitle: selected?.activePane?.title,
                keywords: ["open", "ide", "editor", "project", "worktree"],
                shortcut: nil,
                isEnabled: hasSelectedSession
                    && !availability.isAnySheetPresented
                    && availability.isOpenInIDEEnabled
                    && selected.map(IDEOpenTarget.isEligible(session:)) == true,
                selectionScope: .pane,
                run: actions.openInIDE
            ),
        ]
    }

    func filesAndSessionsCommands() -> [PaletteCommand] {
        [
            PaletteCommand(
                id: KeyboardShortcutCatalog.showKeyboardCheatsheet.id,
                title: "Keyboard Shortcuts",
                subtitle: nil,
                keywords: ["cheatsheet", "help", "keys"],
                shortcut: KeyboardShortcutCatalog.showKeyboardCheatsheet,
                isEnabled: !availability.isAnySheetPresented,
                selectionScope: .none,
                run: actions.showKeyboardCheatsheet
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.setRemoteFileContextID,
                title: String(localized: "Set Remote File Context…", comment: "Command to configure the active pane remote file context"),
                subtitle: nil,
                keywords: ["ssh", "remote", "markdown", "file", "context", "alias"],
                shortcut: nil,
                isEnabled: selected?.activePane?.executionPlan == .local && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.setRemoteFileContext
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.openMarkdownFile.id,
                title: "Open Markdown File…",
                subtitle: nil,
                keywords: ["document", "markdown", "viewer", "open", "pane", "remote"],
                shortcut: KeyboardShortcutCatalog.openMarkdownFile,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.openMarkdownFile
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.sessionManager.id,
                title: "Open Session Manager",
                subtitle: nil,
                keywords: ["background", "sessions", "daemons", "bridges", "detached"],
                shortcut: KeyboardShortcutCatalog.sessionManager,
                isEnabled: !availability.isAnySheetPresented,
                selectionScope: .none,
                run: actions.openSessionManager
            ),
        ]
    }

    func layoutsCommands() -> [PaletteCommand] {
        [
            PaletteCommand(
                id: "saveLayoutPreset",
                title: "Save Layout as Preset…",
                subtitle: nil,
                keywords: ["layout", "preset", "split", "save", "template"],
                shortcut: nil,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.saveLayoutPreset
            ),
            PaletteCommand(
                id: "applyLayoutPreset",
                title: "Apply Layout Preset…",
                subtitle: nil,
                keywords: ["layout", "preset", "split", "apply", "template"],
                shortcut: nil,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.applyLayoutPreset
            ),
        ]
    }

    func worktreesCommands() -> [PaletteCommand] {
        [
            PaletteCommand(
                id: "createWorktree",
                title: String(
                    localized: "Create Worktree…",
                    comment: "Command palette action that opens Worktree Manager for worktree creation."
                ),
                subtitle: nil,
                keywords: ["git", "worktree", "branch", "create"],
                shortcut: nil,
                isEnabled: availability.isWorktreeManagerAvailable,
                selectionScope: .none,
                run: actions.createWorktree
            ),
            PaletteCommand(
                id: "openWorktree",
                title: String(
                    localized: "Open Worktree…",
                    comment: "Command palette action that opens Worktree Manager for worktree selection."
                ),
                subtitle: nil,
                keywords: ["git", "worktree", "open", "select"],
                shortcut: nil,
                isEnabled: availability.isWorktreeManagerAvailable,
                selectionScope: .none,
                run: actions.openWorktree
            ),
            PaletteCommand(
                id: "manageWorktrees",
                title: String(
                    localized: "Manage Worktrees…",
                    comment: "Command palette action that opens Worktree Manager."
                ),
                subtitle: nil,
                keywords: ["git", "worktree", "manage", "list"],
                shortcut: nil,
                isEnabled: availability.isWorktreeManagerAvailable,
                selectionScope: .none,
                run: actions.openWorktreeManager
            ),
        ]
    }
}
