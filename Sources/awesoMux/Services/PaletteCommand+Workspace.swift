import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import Foundation
import UnicodeHygiene

extension PaletteCommandContext {
    func workspaceCreationCommands() -> [PaletteCommand] {
        [
            PaletteCommand(
                id: KeyboardShortcutCatalog.newWorkspace.id,
                title: "New Workspace",
                subtitle: nil,
                keywords: ["create", "tab", "session"],
                shortcut: KeyboardShortcutCatalog.newWorkspace,
                isEnabled: true,
                selectionScope: .none,
                run: actions.newWorkspace
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.newWorkspaceInCurrentDirectory.id,
                title: "New Workspace in Current Directory",
                subtitle: selected?.workingDirectory,
                keywords: ["create", "cwd", "directory", "session"],
                shortcut: KeyboardShortcutCatalog.newWorkspaceInCurrentDirectory,
                isEnabled: hasSelectedSession,
                selectionScope: .pane,
                run: actions.newWorkspaceInCurrentDirectory
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.newWorkspaceGroup.id,
                title: "New Workspace Group",
                subtitle: nil,
                keywords: ["create", "folder", "project"],
                shortcut: KeyboardShortcutCatalog.newWorkspaceGroup,
                isEnabled: !availability.isAnySheetPresented,
                selectionScope: .none,
                run: actions.newWorkspaceGroup
            ),
            PaletteCommand(
                id: "newRemoteWorkspaceGroup",
                title: "New Remote Workspace Group",
                subtitle: "Every pane SSHes to a host",
                keywords: ["ssh", "remote", "server", "connect"],
                shortcut: nil,
                isEnabled: !availability.isAnySheetPresented,
                selectionScope: .none,
                run: actions.newRemoteWorkspaceGroup
            ),
        ]
    }

    func connectionsAndNamesCommands() -> [PaletteCommand] {
        [
            PaletteCommand(
                id: "connectViaSSH",
                title: "Connect via SSH",
                subtitle: "Create a managed SSH workspace",
                keywords: ["ssh", "remote", "server", "connect"],
                shortcut: nil,
                isEnabled: !availability.isAnySheetPresented,
                selectionScope: .workspace,
                run: actions.connectViaSSH
            ),
            PaletteCommand(
                id: "makeThisWorkspaceManaged",
                title: "Make This Workspace Managed…",
                subtitle: managedSSHConversionTarget?.sshDestination,
                keywords: ["ssh", "remote", "managed", "convert", "reconnect"],
                shortcut: nil,
                isEnabled: managedSSHConversionTarget != nil && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.makeThisWorkspaceManaged
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.renameWorkspace.id,
                title: "Rename Workspace",
                subtitle: presentedSelectedTitle,
                keywords: ["edit", "title", "name"],
                shortcut: KeyboardShortcutCatalog.renameWorkspace,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .workspace,
                run: actions.renameWorkspace
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.renamePane.id,
                title: "Rename Pane",
                subtitle: selected?.activePane?.title,
                keywords: ["edit", "pane", "title", "name"],
                shortcut: KeyboardShortcutCatalog.renamePane,
                isEnabled: selectedPaneOwnsTitle && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.renamePane
            ),
        ]
    }

    func workspaceClosingCommands() -> [PaletteCommand] {
        [
            PaletteCommand(
                id: "resetPaneTitle",
                title: "Reset Pane Title",
                subtitle: selected?.activePane?.title,
                keywords: ["pane", "title", "reset", "terminal", "unpin", "clear"],
                shortcut: nil,
                // Only when the active pane carries a user-pinned title — the
                // keyboard/VoiceOver path to un-pin (a11y); inline edit +
                // context menu are pointer-only.
                isEnabled: selectedPaneOwnsTitle && selectedActivePaneIsUserEdited,
                selectionScope: .pane,
                run: actions.resetPaneTitle
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.closeWorkspace.id,
                title: "Close Workspace",
                subtitle: presentedSelectedTitle,
                keywords: ["remove", "session"],
                shortcut: KeyboardShortcutCatalog.closeWorkspace,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .workspace,
                run: actions.closeWorkspace
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.clearWorkspace.id,
                title: "Clear Workspace",
                subtitle: presentedSelectedTitle,
                keywords: ["remove", "permanent", "delete", "forget"],
                shortcut: KeyboardShortcutCatalog.clearWorkspace,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .workspace,
                run: actions.clearWorkspace
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.reopenClosedWorkspace.id,
                title: "Reopen Closed Workspace",
                subtitle: "Kept for 24 hours",
                keywords: ["restore", "recent", "undo"],
                shortcut: KeyboardShortcutCatalog.reopenClosedWorkspace,
                isEnabled: sessionStore.canReopenClosedWorkspace,
                selectionScope: .none,
                run: actions.reopenClosedWorkspace
            ),
        ]
    }

    func splitCommands() -> [PaletteCommand] {
        [
            PaletteCommand(
                id: KeyboardShortcutCatalog.splitRight.id,
                title: "Split Right",
                subtitle: nil,
                keywords: ["divide", "vertical", "pane"],
                shortcut: KeyboardShortcutCatalog.splitRight,
                isEnabled: hasSelectedSession,
                selectionScope: .pane,
                run: actions.splitRight
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.splitDown.id,
                title: "Split Down",
                subtitle: nil,
                keywords: ["divide", "horizontal", "pane"],
                shortcut: KeyboardShortcutCatalog.splitDown,
                isEnabled: hasSelectedSession,
                selectionScope: .pane,
                run: actions.splitDown
            ),
            PaletteCommand(
                id: "splitLeft",
                title: String(localized: "Split Left", comment: "Command palette action to split to the left of the selected pane."),
                subtitle: nil,
                keywords: ["divide", "vertical", "pane"],
                shortcut: nil,
                isEnabled: hasSelectedSession,
                selectionScope: .pane,
                run: actions.splitLeft
            ),
            PaletteCommand(
                id: "splitUp",
                title: String(localized: "Split Up", comment: "Command palette action to split above the selected pane."),
                subtitle: nil,
                keywords: ["divide", "horizontal", "pane"],
                shortcut: nil,
                isEnabled: hasSelectedSession,
                selectionScope: .pane,
                run: actions.splitUp
            ),
        ]
    }

    func paneLifecycleCommands() -> [PaletteCommand] {
        [
            PaletteCommand(
                id: KeyboardShortcutCatalog.balanceSplits.id,
                title: String(localized: "Balance Splits"),
                subtitle: nil,
                keywords: ["equal", "size", "resize", "pane", "layout"],
                shortcut: KeyboardShortcutCatalog.balanceSplits,
                isEnabled: availability.canBalanceSplits,
                selectionScope: .workspace,
                run: actions.balanceSplits
            ),
            PaletteCommand(
                id: KeyboardShortcutCatalog.closePane.id,
                // actions.closePane routes single-pane sessions through
                // closeWorkspace(_:) (mirrors closeActivePane()'s App-menu
                // conditional), so the palette title has to match.
                // Like every row here, the title snapshots at
                // palette-open (see the daemon-row snapshot comment in
                // AwesoMuxApp); a layout change while the palette floats can
                // stale it until the next summon. Live retitling needs
                // render-time recompute in PalettePresenter — do that if the
                // window bites for real.
                title: closePaneTitle(for: selected),
                subtitle: nil,
                keywords: ["remove", "terminal"],
                shortcut: KeyboardShortcutCatalog.closePane,
                isEnabled: hasSelectedSession && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.closePane
            ),
            PaletteCommand(
                id: "restartShell",
                title: "Restart Shell",
                subtitle: selected?.activePane?.title,
                // Explicit command replacement for the old single-pane ⌘W
                // silent recycle (ADR-0002 amendment) — recycles the active
                // pane's shell in place. Not gated on isSinglePane: recycling
                // the active pane works the same for a multi-pane session.
                keywords: ["restart", "shell", "recycle", "fresh", "reset"],
                shortcut: nil,
                isEnabled: hasSelectedSession && selected?.activePane?.isBrowser != true && !availability.isAnySheetPresented,
                selectionScope: .pane,
                run: actions.restartShell
            ),
        ]
    }
}
