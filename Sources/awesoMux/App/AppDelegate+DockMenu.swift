import AppKit
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPIAccess
import DesignSystem
import os
import SwiftUI
import UniformTypeIdentifiers
@preconcurrency import UserNotifications

extension AppDelegate {
    // MARK: - Dock / menu bar command menu

    /// Right-click Dock menu. Rebuilt on every request so it always reflects the
    /// current recents. Every item targets the delegate (which holds the stores)
    /// or `NSApp`, never the key window, so the actions fire while the app is
    /// backgrounded without the user focusing the main window first. Items whose
    /// dependencies are not yet bound are disabled rather than crashing.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        makeDockCommandMenu()
    }

    /// Shared command set for the Dock right-click menu and the menu-bar
    /// mini-status item's secondary click. The Dock appends its own native Quit
    /// item; the status item intentionally mirrors only awesoMux-owned commands.
    func makeDockCommandMenu() -> NSMenu {
        let menu = NSMenu()
        // Own item enablement explicitly: NSMenu auto-enables any item whose
        // target responds to its action, which would override the pre-bind /
        // empty-recents disabled states below. (Mirrors PaneDragAndDrop.)
        menu.autoenablesItems = false

        // Open workspaces first, per the standard macOS Dock-menu pattern
        // (running documents/windows sit above app-level actions). Empty when
        // no window has opened yet or the store isn't bound — skip the section
        // and its separator entirely so the menu never shows a dangling divider.
        let openWorkspaces = makeOpenWorkspaceItems()
        if !openWorkspaces.isEmpty {
            openWorkspaces.forEach(menu.addItem)
            menu.addItem(.separator())
        }

        let newWorkspace = NSMenuItem(
            title: String(
                localized: "New Workspace",
                comment: "Dock right-click menu item that opens a new workspace."
            ),
            action: #selector(dockNewWorkspace),
            keyEquivalent: ""
        )
        newWorkspace.target = self
        newWorkspace.isEnabled = sessionStore != nil && appSettingsStore != nil
        applyShortcut(KeyboardShortcutCatalog.newWorkspace, to: newWorkspace)
        menu.addItem(newWorkspace)

        let recents = NSMenuItem(
            title: String(
                localized: "Recent Workspaces",
                comment: "Dock right-click menu item whose submenu lists recently closed workspaces to reopen."
            ),
            action: nil,
            keyEquivalent: ""
        )
        let recentsSubmenu = makeRecentWorkspacesSubmenu()
        recents.submenu = recentsSubmenu
        // Disable the parent when nothing is reopenable so it reads as
        // unavailable rather than opening an empty flyout.
        recents.isEnabled = recentsSubmenu.items.contains { $0.isEnabled }
        menu.addItem(recents)

        addPanelCommands(to: menu)

        menu.addItem(.separator())

        let settings = NSMenuItem(
            title: String(
                localized: "Settings…",
                comment: "Dock right-click menu item that opens the Settings window."
            ),
            action: #selector(dockOpenSettings),
            keyEquivalent: ""
        )
        settings.target = self
        settings.isEnabled = openSettings != nil
        settings.keyEquivalent = ","
        settings.keyEquivalentModifierMask = .command
        menu.addItem(settings)

        // No custom Quit item: macOS appends a native Quit to every Dock menu,
        // and it already routes through applicationShouldTerminate — so the
        // quit-risk confirmation gate is preserved without us adding one.
        return menu
    }

    private func addPanelCommands(to menu: NSMenu) {
        let floatingPanel = NSMenuItem(
            title: String(
                localized: "Show Floating Panel",
                comment: "Dock right-click menu item that shows the floating terminal panel."
            ),
            action: #selector(dockShowFloatingPanel),
            keyEquivalent: ""
        )
        floatingPanel.target = self
        floatingPanel.isEnabled =
            sessionStore != nil
            && ghosttyRuntime != nil
            && appSettingsStore != nil
            && floatingPanelController != nil
        applyShortcut(KeyboardShortcutCatalog.toggleFloatingPanel, to: floatingPanel)
        menu.addItem(floatingPanel)

        let popUpTerminal = NSMenuItem(
            title: String(
                localized: "Show Terminal Companion",
                comment: "Dock right-click menu item that shows the Terminal Companion."
            ),
            action: #selector(dockShowPopUpTerminal),
            keyEquivalent: ""
        )
        popUpTerminal.target = self
        popUpTerminal.isEnabled =
            sessionStore != nil
            && ghosttyRuntime != nil
            && appSettingsStore != nil
            && popUpTerminalController != nil
        applyShortcut(KeyboardShortcutCatalog.togglePopUpTerminal, to: popUpTerminal)
        menu.addItem(popUpTerminal)
    }

    func syncMenuBarMiniStatusItem() {
        menuBarMiniStatusItemController.update(
            visibility: appSettingsStore?.general.value.menuBarVisibility ?? .never,
            hasWorkspaceNeedingInput: sessionStore?.hasWorkspaceNeedingInputForMenuBar == true
        )
    }

    func menuBarAccentDidChange() {
        menuBarMiniStatusItemController.accentDidChange()
    }

    /// Live workspaces in sidebar order (groups in order, sessions within),
    /// each selecting its workspace and surfacing the window on click. The
    /// currently-selected workspace carries a checkmark. Empty when the store
    /// isn't bound yet.
    private func makeOpenWorkspaceItems() -> [NSMenuItem] {
        guard let sessionStore else { return [] }
        let rows = DockRecentWorkspaceMenu.openWorkspaceRows(
            groups: sessionStore.groups,
            liftedSessionIDs: sessionStore.liftedSessionIDs,
            pinnedSessionIDs: sessionStore.pinnedSessionIDs,
            activeID: sessionStore.selectedSessionID
        )
        let shortcuts = resolvedShortcuts(KeyboardShortcutCatalog.jumpWorkspaces)
        return rows.enumerated().map { index, row in
            let item = NSMenuItem(
                title: row.title,
                action: #selector(dockSelectOpenWorkspace(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = DockOpenWorkspaceToken(sessionID: row.sessionID)
            item.state = row.isActive ? .on : .off
            if shortcuts.indices.contains(index) {
                DockMenuShortcut.apply(shortcuts[index], to: item)
            }
            return item
        }
    }

    private func makeRecentWorkspacesSubmenu() -> NSMenu {
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        let recents = sessionStore?.recentWorkspaces() ?? []
        guard !recents.isEmpty else {
            let empty = NSMenuItem(
                title: String(
                    localized: "No Recent Workspaces",
                    comment: "Placeholder shown in the Dock menu's Recent Workspaces submenu when nothing has been closed recently."
                ),
                action: nil,
                keyEquivalent: ""
            )
            empty.isEnabled = false
            submenu.addItem(empty)
            return submenu
        }
        for (index, workspace) in recents.enumerated() {
            let item = NSMenuItem(
                title: DockRecentWorkspaceMenu.displayTitle(for: workspace),
                action: #selector(dockReopenRecentWorkspace(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = DockRecentWorkspaceToken(workspace: workspace)
            if index == 0 {
                applyShortcut(KeyboardShortcutCatalog.reopenClosedWorkspace, to: item)
            }
            submenu.addItem(item)
        }
        return submenu
    }

    private func applyShortcut(_ binding: KeyBinding, to item: NSMenuItem) {
        DockMenuShortcut.apply(resolvedShortcut(binding), to: item)
    }

    private func resolvedShortcut(_ binding: KeyBinding) -> KeyBinding {
        KeyboardShortcutCatalog.resolved(
            binding,
            keyboard: appSettingsStore?.keyboard.value ?? .defaultValue
        )
    }

    private func resolvedShortcuts(_ bindings: [KeyBinding]) -> [KeyBinding] {
        bindings.map(resolvedShortcut)
    }

    @objc
    private func dockNewWorkspace() {
        guard let sessionStore, let appSettingsStore else {
            NSSound.beep()
            return
        }
        sessionStore.addSession(groupName: appSettingsStore.workspaces.value.defaultGroup)
        surfacePrimaryWindow()
    }

    @objc
    private func dockReopenRecentWorkspace(_ sender: NSMenuItem) {
        guard let sessionStore,
            let token = sender.representedObject as? DockRecentWorkspaceToken
        else {
            NSSound.beep()
            return
        }
        // The entry may have been reopened or aged out since the menu was built;
        // reopen returns nil then. Only surface the window on an actual reopen so
        // success and no-op don't look identical to the user.
        guard sessionStore.reopen(token.workspace) != nil else {
            NSSound.beep()
            return
        }
        surfacePrimaryWindow()
    }

    @objc
    private func dockSelectOpenWorkspace(_ sender: NSMenuItem) {
        guard let sessionStore,
            let token = sender.representedObject as? DockOpenWorkspaceToken
        else {
            NSSound.beep()
            return
        }
        // The workspace may have closed since the menu was built, and the
        // store does NOT validate direct selectedSessionID assignments — a
        // stale id would render the no-selection state. Mirror the recents
        // handler: beep and keep the current selection instead.
        guard sessionStore.session(id: token.sessionID) != nil else {
            NSSound.beep()
            return
        }
        // Same select path the command palette / notification deep-link use;
        // setting selectedSessionID drives which workspace's panes render.
        sessionStore.selectedSessionID = token.sessionID
        surfacePrimaryWindow()
    }

    @objc
    private func dockShowFloatingPanel() {
        guard let sessionStore,
            let ghosttyRuntime,
            let appSettingsStore,
            let floatingPanelController
        else {
            NSSound.beep()
            return
        }
        floatingPanelController.show(
            relativeTo: NSApp.mainWindow ?? NSApp.keyWindow,
            sessionStore: sessionStore,
            ghosttyRuntime: ghosttyRuntime,
            appSettingsStore: appSettingsStore
        )
    }

    @objc
    private func dockShowPopUpTerminal() {
        guard let sessionStore,
            let ghosttyRuntime,
            let appSettingsStore,
            let popUpTerminalController
        else {
            NSSound.beep()
            return
        }
        surfacePrimaryWindow()
        showPopUpTerminalFromDock(
            sessionStore: sessionStore,
            ghosttyRuntime: ghosttyRuntime,
            appSettingsStore: appSettingsStore,
            controller: popUpTerminalController
        )
    }

    private func showPopUpTerminalFromDock(
        sessionStore: SessionStore,
        ghosttyRuntime: GhosttyRuntime,
        appSettingsStore: AppSettingsStore,
        controller: TerminalPanelController,
        attempt: Int = 0
    ) {
        guard let primaryWindow = NSApp.awesoMuxPrimaryContentWindow else {
            if attempt < 20 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    self?.showPopUpTerminalFromDock(
                        sessionStore: sessionStore,
                        ghosttyRuntime: ghosttyRuntime,
                        appSettingsStore: appSettingsStore,
                        controller: controller,
                        attempt: attempt + 1
                    )
                }
            } else {
                // The Dock path surfaced the primary window above; if it never
                // materialized, showing an unattached companion would strand it
                // with no parent observers once the window does appear. Fail
                // closed like the other Dock guards.
                NSSound.beep()
            }
            return
        }
        controller.show(
            relativeTo: primaryWindow,
            sessionStore: sessionStore,
            ghosttyRuntime: ghosttyRuntime,
            appSettingsStore: appSettingsStore
        )
    }

    @objc
    private func dockOpenSettings() {
        guard let openSettings else {
            NSSound.beep()
            return
        }
        openSettings()
    }
}
