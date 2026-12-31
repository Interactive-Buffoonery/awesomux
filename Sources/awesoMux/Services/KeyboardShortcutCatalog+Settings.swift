import AwesoMuxConfig
import AppKit
import Carbon.HIToolbox
import SwiftUI
import UnicodeHygiene

extension KeyboardShortcutCatalog {
    static func settingsSections(keyboard: KeyboardConfig) -> [KeyboardShortcutSection] {
        [
            generalSection(keyboard: keyboard),
            workspaceSection(keyboard: keyboard),
            paneSection(keyboard: keyboard),
            panelSection(keyboard: keyboard),
            searchSection(keyboard: keyboard),
            miscSection(keyboard: keyboard),
        ]
    }

    private static func generalSection(keyboard: KeyboardConfig) -> KeyboardShortcutSection {
        KeyboardShortcutSection(
            title: "General",
            entries: [
                KeyboardShortcutEntry(
                    resolved(Self.reloadGhosttyConfiguration, keyboard: keyboard),
                    detail: String(localized: "Apply Ghostty configuration without restarting terminals")),
                KeyboardShortcutEntry(resolved(Self.newWorkspace, keyboard: keyboard), detail: "Create a new workspace"),
                KeyboardShortcutEntry(
                    resolved(Self.newWorkspaceInCurrentDirectory, keyboard: keyboard),
                    detail: "Create a workspace from the selected workspace directory",
                    keywords: ["cwd"]
                ),
                KeyboardShortcutEntry(resolved(Self.newWorkspaceGroup, keyboard: keyboard), detail: "Create a sidebar workspace group"),
                KeyboardShortcutEntry(
                    resolved(Self.openTerminalBrowser, keyboard: keyboard),
                    detail: String(localized: "Open Terminal Browser beside the active pane", comment: "Keyboard shortcut description")),
                KeyboardShortcutEntry(
                    resolved(Self.newShellTab, keyboard: keyboard), detail: String(localized: "Open a shell in a workspace tab")),
                KeyboardShortcutEntry(
                    resolved(Self.openMarkdownFile, keyboard: keyboard), detail: "Open a Markdown file in a document pane"),
                KeyboardShortcutEntry(
                    resolved(Self.previousDocumentTab, keyboard: keyboard),
                    detail: String(localized: "Switch to the previous tab"),
                    keywords: ["document", "tab"]),
                KeyboardShortcutEntry(
                    resolved(Self.nextDocumentTab, keyboard: keyboard),
                    detail: String(localized: "Switch to the next tab"),
                    keywords: ["document", "tab"]),
                KeyboardShortcutEntry(
                    resolved(Self.closeDocumentTab, keyboard: keyboard),
                    detail: String(localized: "Close the selected tab"),
                    keywords: ["document", "tab"]),
                KeyboardShortcutEntry(
                    resolved(Self.resumeAgentSession, keyboard: keyboard),
                    detail: "Stage the selected transcript's resume command in its terminal",
                    keywords: ["agent", "transcript", "resume", "session", "claude", "codex", "pi"]),
                KeyboardShortcutEntry(resolved(Self.renameWorkspace, keyboard: keyboard), detail: "Rename the selected workspace"),
                KeyboardShortcutEntry(resolved(Self.closeWorkspace, keyboard: keyboard), detail: "Close the selected workspace"),
                KeyboardShortcutEntry(
                    resolved(Self.clearWorkspace, keyboard: keyboard), detail: "Permanently close the selected workspace — no reopen",
                    keywords: ["clear", "permanent", "delete"]),
                KeyboardShortcutEntry(
                    resolved(Self.reopenClosedWorkspace, keyboard: keyboard), detail: "Restore the most recent eligible workspace"),
            ]
        )
    }

    private static func workspaceSection(keyboard: KeyboardConfig) -> KeyboardShortcutSection {
        KeyboardShortcutSection(
            title: "Workspaces",
            entries: [
                KeyboardShortcutEntry(
                    resolved(Self.acknowledgeWorkspace, keyboard: keyboard),
                    detail: String(
                        localized: "Mark notifications seen without approving requests", comment: "Keyboard shortcut description")),
                KeyboardShortcutEntry(
                    resolved(Self.nextAgentNeedingAttention, keyboard: keyboard),
                    detail: String(localized: "Go to the next agent needing attention", comment: "Keyboard shortcut description")),
                KeyboardShortcutEntry(
                    resolved(Self.focusSidebar, keyboard: keyboard),
                    detail: String(
                        localized: "Move keyboard focus to sidebar search", comment: "Keyboard shortcut description"
                    )),
                KeyboardShortcutEntry(
                    resolved(Self.missionControl, keyboard: keyboard),
                    detail: String(localized: "Browse workspaces and focus a pane")),
                KeyboardShortcutEntry(resolved(Self.toggleSidebarWidth, keyboard: keyboard), detail: "Collapse or expand the sidebar"),
                KeyboardShortcutEntry(resolved(Self.toggleSidebarVisibility, keyboard: keyboard), detail: "Hide or show the sidebar"),
            ]
                + resolved(Self.jumpWorkspaces, keyboard: keyboard).map {
                    KeyboardShortcutEntry($0, detail: "Jump by flattened sidebar order")
                } + [
                    KeyboardShortcutEntry(resolved(Self.previousWorkspace, keyboard: keyboard), detail: "Move to the previous workspace"),
                    KeyboardShortcutEntry(resolved(Self.nextWorkspace, keyboard: keyboard), detail: "Move to the next workspace"),
                    KeyboardShortcutEntry(
                        resolved(Self.togglePinWorkspace, keyboard: keyboard), detail: "Pin or unpin the selected workspace in the sidebar",
                        keywords: ["pin", "favorite"]),
                ]
        )
    }

    private static func paneSection(keyboard: KeyboardConfig) -> KeyboardShortcutSection {
        KeyboardShortcutSection(
            title: "Panes",
            entries: [
                KeyboardShortcutEntry(resolved(Self.splitRight, keyboard: keyboard), detail: "Create a vertical split"),
                KeyboardShortcutEntry(resolved(Self.splitDown, keyboard: keyboard), detail: "Create a horizontal split"),
                KeyboardShortcutEntry(
                    resolved(Self.balanceSplits, keyboard: keyboard),
                    detail: String(localized: "Redistribute space across the workspace’s split panes")),
                KeyboardShortcutEntry(resolved(Self.renamePane, keyboard: keyboard), detail: "Pin a custom active pane title"),
                KeyboardShortcutEntry(
                    resolved(Self.closePane, keyboard: keyboard),
                    detail: "Close the active pane; closes the workspace when it's the last pane"),
                KeyboardShortcutEntry(resolved(Self.find, keyboard: keyboard), detail: "Search terminal scrollback"),
                KeyboardShortcutEntry(resolved(Self.scrollbackDump, keyboard: keyboard), detail: "Open scrollback in a text sheet"),
                KeyboardShortcutEntry(
                    resolved(Self.openAgentTranscript, keyboard: keyboard),
                    detail: "Open this pane's agent session as a Markdown document",
                    keywords: ["agent", "transcript", "session", "history", "log", "resume", "claude", "codex", "pi"]),
                KeyboardShortcutEntry(resolved(Self.previousPane, keyboard: keyboard), detail: "Move focus within the pane tree"),
                KeyboardShortcutEntry(resolved(Self.nextPane, keyboard: keyboard), detail: "Move focus within the pane tree"),
                KeyboardShortcutEntry(resolved(Self.growActivePane, keyboard: keyboard), detail: "Resize the active split larger"),
                KeyboardShortcutEntry(resolved(Self.shrinkActivePane, keyboard: keyboard), detail: "Resize the active split smaller"),
                KeyboardShortcutEntry(
                    resolved(Self.movePaneUp, keyboard: keyboard), detail: "Move the active pane toward the workspace edge"),
                KeyboardShortcutEntry(
                    resolved(Self.movePaneDown, keyboard: keyboard), detail: "Move the active pane toward the workspace edge"),
                KeyboardShortcutEntry(
                    resolved(Self.movePaneLeft, keyboard: keyboard), detail: "Move the active pane toward the workspace edge"),
                KeyboardShortcutEntry(
                    resolved(Self.movePaneRight, keyboard: keyboard), detail: "Move the active pane toward the workspace edge"),
                KeyboardShortcutEntry(
                    resolved(Self.swapPaneWithNext, keyboard: keyboard), detail: "Swap with the next pane in depth-first order"),
                KeyboardShortcutEntry(
                    resolved(Self.focusPermissionPrompt, keyboard: keyboard), detail: "Move focus to the active remote permission prompt",
                    keywords: ["permission", "allow", "deny", "remote", "agent", "prompt"]),
            ]
                + resolved(Self.focusPaneBindings, keyboard: keyboard).map {
                    KeyboardShortcutEntry($0, detail: "Focus pane by depth-first order")
                }
        )
    }

    private static func panelSection(keyboard: KeyboardConfig) -> KeyboardShortcutSection {
        KeyboardShortcutSection(
            title: "Terminal Panels",
            entries: [
                KeyboardShortcutEntry(
                    resolved(Self.toggleFloatingPanel, keyboard: keyboard), detail: "Show or hide the workspace floating panel"),
                KeyboardShortcutEntry(
                    resolved(Self.togglePopUpTerminal, keyboard: keyboard), detail: "Show or minimize the Terminal Companion"),
            ]
        )
    }

    private static func searchSection(keyboard: KeyboardConfig) -> KeyboardShortcutSection {
        KeyboardShortcutSection(
            title: "Search",
            entries: [
                KeyboardShortcutEntry(resolved(Self.toggleCommandPalette, keyboard: keyboard), detail: "Search workspaces and actions"),
                KeyboardShortcutEntry(
                    resolved(Self.showKeyboardCheatsheet, keyboard: keyboard),
                    detail: "Show all keyboard shortcuts",
                    keywords: ["cheatsheet", "help", "shortcuts"]
                ),
            ]
        )
    }

    private static func miscSection(keyboard: KeyboardConfig) -> KeyboardShortcutSection {
        KeyboardShortcutSection(
            title: "Misc",
            entries: [
                KeyboardShortcutEntry(resolved(Self.sessionManager, keyboard: keyboard), detail: "Open background session management")
            ]
        )
    }
}

struct KeyboardShortcutSection: Identifiable {
    let title: String
    let entries: [KeyboardShortcutEntry]

    var id: String { title }
}

extension View {
    func keyboardShortcut(_ binding: KeyBinding) -> some View {
        keyboardShortcut(binding.isAssigned ? KeyboardShortcut(binding.key, modifiers: binding.modifiers) : nil)
    }
}

@MainActor
enum CurrentKeyboardShortcuts {
    static var keyboard = KeyboardConfig.defaultValue {
        didSet {
            bindingsByID = resolvedBindings(for: keyboard)
        }
    }

    private static var bindingsByID = resolvedBindings(for: .defaultValue)

    static func binding(id: String) -> KeyBinding? {
        bindingsByID[id]
    }

    private static func resolvedBindings(for keyboard: KeyboardConfig) -> [String: KeyBinding] {
        Dictionary(
            uniqueKeysWithValues: KeyboardShortcutCatalog.allBindings(keyboard: keyboard)
                .map { ($0.id, $0) }
        )
    }
}
