import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import Foundation
import UnicodeHygiene

extension PaletteCommandContext {
    func searchCommands() -> [PaletteCommand] {
        [
            PaletteCommand(
                id: KeyboardShortcutCatalog.find.id,
                title: "Find in Pane",
                subtitle: findDocument?.title ?? selected?.activePane?.title,
                keywords: ["search", "terminal", "scrollback", "document", "transcript"],
                shortcut: KeyboardShortcutCatalog.find,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: findDocument == nil ? .pane : .documentTab,
                run: actions.find
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.scrollbackDump.id,
                title: "Show Scrollback",
                subtitle: selected?.activePane?.title,
                keywords: ["search", "terminal", "copy", "dump"],
                shortcut: KeyboardShortcutCatalog.scrollbackDump,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.scrollbackDump
            ),
            PaletteCommand(
                id: "browseProjectTranscripts",
                title: String(
                    localized: "Browse Project Transcripts",
                    comment: "Heading of the current-project agent transcript browser"
                ),
                subtitle: selected?.activePane?.workingDirectory,
                keywords: ["agent", "transcript", "project", "history", "claude", "codex"],
                shortcut: nil,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.browseProjectTranscripts
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.openAgentTranscript.id,
                title: "Open Agent Transcript",
                subtitle: selected?.activePane?.title,
                keywords: ["agent", "transcript", "session", "history", "log", "resume", "review", "claude", "codex", "pi"],
                shortcut: KeyboardShortcutCatalog.openAgentTranscript,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.openAgentTranscript
            ),
        ]
    }

    func repositoryCommands() -> [PaletteCommand] {
        [
            PaletteCommand(
                // Stable raw id, and no shortcut: same posture as Reconnect
                // Remote Pane below. The chord space that reads as "changes"
                // is taken, and a command whose cost is a subprocess does not
                // want to be one keystroke away from a repeat.
                id: "showBranchChanges",
                title: "Show Branch Changes",
                subtitle: selected?.activePane?.title,
                keywords: ["git", "diff", "branch", "changes", "review", "compare"],
                shortcut: nil,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.showBranchChanges
            ),
            PaletteCommand(
                id: "openPullRequest",
                title: String(localized: "Open Pull Request", comment: "Command to open the connected pull request for the current branch"),
                subtitle: selected?.activePane?.title,
                keywords: ["github", "pr", "review", "checks", "discussion"],
                shortcut: nil,
                isEnabled: selected?.activePane != nil && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.openPullRequest
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.openGitHubIssueID,
                title: KeyboardShortcutCatalog.openGitHubIssueTitle,
                subtitle: selected?.activePane?.title,
                keywords: ["github", "issue", "discussion"],
                shortcut: nil,
                isEnabled: selected?.activePane != nil && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.openGitHubIssue
            ),
        ]
    }

    func remotePaneCommands() -> [PaletteCommand] {
        [
            PaletteCommand(
                id: "reconnectRemotePane",
                title: "Reconnect Remote Pane",
                subtitle: selected?.activePane?.title,
                keywords: ["remote", "ssh", "reconnect", "disconnected", "retry"],
                shortcut: nil,
                isEnabled: selectedActivePaneIsDisconnected,
                selectionScope: .pane,
                run: actions.reconnectRemotePane
            ),
            PaletteCommand(
                id: "setUpRemoteTerminal",
                title: String(
                    localized: "Set Up Ghostty Terminal on Remote Host…",
                    comment: "Command that offers to install the xterm-ghostty terminal definition on the active pane's SSH host"
                ),
                subtitle: selected?.activePane?.executionPlan.remoteTarget?.sshDestination,
                keywords: ["ssh", "remote", "terminfo", "xterm-ghostty", "term", "colors"],
                shortcut: nil,
                isEnabled: selectedPaneIsRemote
                    && AmxBackend.hasTerminalSetupHelper,
                selectionScope: .pane,
                run: actions.setUpRemoteTerminal
            ),
        ]
    }

    func paneNavigationCommands() -> [PaletteCommand] {
        [
            PaletteCommand(
                id: KeyboardShortcutCatalog.growActivePane.id,
                title: "Grow Active Pane",
                subtitle: nil,
                keywords: ["resize", "larger"],
                shortcut: KeyboardShortcutCatalog.growActivePane,
                isEnabled: selectedHasMultiplePanes,
                selectionScope: .pane,
                run: actions.growActivePane
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.shrinkActivePane.id,
                title: "Shrink Active Pane",
                subtitle: nil,
                keywords: ["resize", "smaller"],
                shortcut: KeyboardShortcutCatalog.shrinkActivePane,
                isEnabled: selectedHasMultiplePanes,
                selectionScope: .pane,
                run: actions.shrinkActivePane
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.previousPane.id,
                title: "Previous Pane",
                subtitle: nil,
                keywords: ["focus", "terminal"],
                shortcut: KeyboardShortcutCatalog.previousPane,
                isEnabled: selectedHasMultiplePanes,
                selectionScope: .pane,
                run: actions.previousPane
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.nextPane.id,
                title: "Next Pane",
                subtitle: nil,
                keywords: ["focus", "terminal"],
                shortcut: KeyboardShortcutCatalog.nextPane,
                isEnabled: selectedHasMultiplePanes,
                selectionScope: .pane,
                run: actions.nextPane
            ),
        ]
    }

    func browserAndShellCommands() -> [PaletteCommand] {
        [
            PaletteCommand(
                id: KeyboardShortcutCatalog.openTerminalBrowser.id,
                title: KeyboardShortcutCatalog.openTerminalBrowser.action,
                subtitle: nil,
                keywords: ["browser", "terminal", "tab"],
                shortcut: KeyboardShortcutCatalog.openTerminalBrowser,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.openTerminalBrowser
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.browserSettingsID,
                title: KeyboardShortcutCatalog.browserSettingsTitle,
                subtitle: nil,
                keywords: ["browser", "settings"],
                shortcut: nil,
                isEnabled: !availability.isAnySheetPresented,
                selectionScope: .none,
                run: actions.browserSettings
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.newShellTab.id,
                title: selectedPaneIsRemote
                    ? String(localized: "New Remote Terminal", comment: "Command that opens a shell tab on the active pane's SSH host.")
                    : KeyboardShortcutCatalog.newShellTab.action,
                subtitle: nil,
                keywords: ["shell", "terminal", "tab"],
                shortcut: KeyboardShortcutCatalog.newShellTab,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.newShellTab
            ),
            PaletteCommand(
                id: "newLocalShellTab",
                title: String(localized: "New Local Terminal", comment: "Command that opens a shell tab on this Mac from an SSH pane."),
                subtitle: nil,
                keywords: ["shell", "terminal", "tab"],
                shortcut: nil,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                isContextuallyAvailable: selectedPaneIsRemote,
                selectionScope: .pane,
                run: actions.newLocalShellTab
            ),
        ]
    }
}
