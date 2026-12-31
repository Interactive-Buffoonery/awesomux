import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import Foundation
import UnicodeHygiene

extension PaletteCommandContext {
    func agentAttentionCommands() -> [PaletteCommand] {
        [
            PaletteCommand(
                id: KeyboardShortcutCatalog.nextAgentNeedingAttention.id,
                title: String(localized: "Next Agent Needing Me", comment: "Navigate to the next actionable agent pane"),
                subtitle: nil,
                keywords: ["agent", "attention", "waiting", "permission", "question", "next"],
                shortcut: KeyboardShortcutCatalog.nextAgentNeedingAttention,
                isEnabled: !availability.isAnySheetPresented,
                selectionScope: .none,
                run: actions.nextAgentNeedingAttention
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.acknowledgeWorkspace.id,
                title: String(localized: "Mark Workspace as Seen", comment: "Clear workspace notifications without approving requests"),
                subtitle: nil,
                keywords: ["mark", "read", "clear", "notification"],
                shortcut: KeyboardShortcutCatalog.acknowledgeWorkspace,
                isEnabled: selectedNeedsAcknowledgement,
                selectionScope: .workspace,
                run: actions.acknowledgeWorkspace
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.focusPermissionPrompt.id,
                title: "Focus Permission Prompt",
                subtitle: selected?.activePane?.title,
                keywords: ["permission", "allow", "deny", "remote", "agent", "prompt", "authorize"],
                shortcut: KeyboardShortcutCatalog.focusPermissionPrompt,
                // Always offered when a session is selected: the registry can't
                // see per-attach coordinators, so the command no-ops when no
                // prompt is active rather than gating on prompt presence here.
                isEnabled: hasSelectedSession,
                selectionScope: .workspace,
                run: actions.focusPermissionPrompt
            ),
            PaletteCommand(
                id: "clearAllNotifications",
                title: "Clear All Notifications",
                subtitle: nil,
                keywords: ["acknowledge", "mark", "read"],
                shortcut: nil,
                isEnabled: sessionStore.hasAttentionToDismiss,
                selectionScope: .none,
                run: actions.clearAllNotifications
            ),
        ]
    }

    func panelsCommands() -> [PaletteCommand] {
        [
            PaletteCommand(
                id: KeyboardShortcutCatalog.toggleFloatingPanel.id,
                title: "Toggle Floating Panel",
                subtitle: nil,
                keywords: ["shell", "quick", "terminal"],
                shortcut: KeyboardShortcutCatalog.toggleFloatingPanel,
                isEnabled: !availability.isAnySheetPresented,
                selectionScope: .workspace,
                run: actions.toggleFloatingPanel
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.togglePopUpTerminal.id,
                title: "Toggle Terminal Companion",
                subtitle: "Terminal companion across workspaces",
                keywords: ["shell", "global", "terminal", "popup", "pocket"],
                shortcut: KeyboardShortcutCatalog.togglePopUpTerminal,
                isEnabled: !availability.isAnySheetPresented,
                selectionScope: .none,
                run: actions.togglePopUpTerminal
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.toggleCommandPalette.id,
                title: "Command Palette",
                subtitle: nil,
                keywords: ["search", "actions", "commands"],
                shortcut: KeyboardShortcutCatalog.toggleCommandPalette,
                isEnabled: !availability.isAnySheetPresented,
                selectionScope: .none,
                run: actions.toggleCommandPalette
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.missionControl.id,
                title: String(localized: "Mission Control"),
                subtitle: String(localized: "Browse workspaces and focus a pane"),
                keywords: ["overview", "grid", "workspace", "pane", "split", "attention"],
                shortcut: KeyboardShortcutCatalog.missionControl,
                isEnabled: workspaceCount > 0 && !availability.isAnySheetPresented
                    && availability.isSidebarCommandTargetAvailable,
                selectionScope: .none,
                run: actions.missionControl
            ),
        ]
    }

    func sidebarCommands() -> [PaletteCommand] {
        [
            PaletteCommand(
                id: KeyboardShortcutCatalog.focusSidebar.id,
                title: "Focus Sidebar",
                subtitle: nil,
                keywords: ["search", "workspaces", "sessions"],
                shortcut: KeyboardShortcutCatalog.focusSidebar,
                isEnabled: !availability.isAnySheetPresented
                    && availability.isSidebarCommandTargetAvailable,
                selectionScope: .none,
                run: actions.focusSidebar
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.toggleSidebarWidth.id,
                title: "Collapse/Expand Sidebar",
                subtitle: nil,
                keywords: ["toggle", "rail", "workspace list"],
                shortcut: KeyboardShortcutCatalog.toggleSidebarWidth,
                isEnabled: !availability.isAnySheetPresented
                    && availability.isSidebarCommandTargetAvailable,
                selectionScope: .none,
                run: actions.toggleSidebarWidth
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.toggleSidebarVisibility.id,
                title: SidebarVisibilityActionTitle.resolve(isHidden: availability.isSidebarHidden),
                subtitle: nil,
                keywords: ["toggle", "hide", "show", "workspace list"],
                shortcut: KeyboardShortcutCatalog.toggleSidebarVisibility,
                isEnabled: !availability.isAnySheetPresented
                    && availability.isSidebarCommandTargetAvailable,
                selectionScope: .none,
                run: actions.toggleSidebarVisibility
            ),
        ]
    }

    func workspaceNavigationCommands() -> [PaletteCommand] {
        [
            PaletteCommand(
                id: KeyboardShortcutCatalog.previousWorkspace.id,
                title: "Previous Workspace",
                subtitle: nil,
                keywords: ["session", "back"],
                shortcut: KeyboardShortcutCatalog.previousWorkspace,
                isEnabled: workspaceCount > 1,
                selectionScope: .workspace,
                run: actions.previousWorkspace
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.nextWorkspace.id,
                title: "Next Workspace",
                subtitle: nil,
                keywords: ["session", "forward"],
                shortcut: KeyboardShortcutCatalog.nextWorkspace,
                isEnabled: workspaceCount > 1,
                selectionScope: .workspace,
                run: actions.nextWorkspace
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.togglePinWorkspace.id,
                title: KeyboardShortcutCatalog.togglePinWorkspace.action,
                subtitle: presentedSelectedTitle,
                keywords: ["pin", "unpin", "favorite", "sidebar"],
                shortcut: KeyboardShortcutCatalog.togglePinWorkspace,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .workspace,
                run: actions.togglePinWorkspace
            ),
            PaletteCommand(
                id: "recenterPalette",
                title: "Reset Palette Position",
                subtitle: nil,
                keywords: ["center", "recenter", "move", "position", "palette"],
                shortcut: nil,
                isEnabled: true,
                selectionScope: .none,
                run: actions.recenterPalette
            ),
        ]
    }
}
