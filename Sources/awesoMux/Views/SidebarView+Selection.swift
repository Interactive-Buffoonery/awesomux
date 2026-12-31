import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import Foundation
import SwiftUI
import UniformTypeIdentifiers

extension SidebarView {

    /// Every sidebar path that creates a workspace goes through here, for the
    /// same reason `selectSession` is shared: so the INT-652 first-responder
    /// handoff can't drift between them (#285). The creating control still holds
    /// AppKit focus at this point, which would make the new surface's own
    /// mount-time reclaim decline.
    func createSession(_ create: () -> Void) {
        create()
        NewWorkspaceFocusHandoff.vacateFirstResponder(in: NSApp.keyWindow)
        guard let session = sessionStore.selectedSession else { return }
        // The native outline can retain focus after its creation action returns.
        // Hand off after the new surface mounts, just as workspace selection does.
        let sessionID = session.id
        let paneID = session.activePaneID
        DispatchQueue.main.async {
            guard
                PaneFocusCommandHandler.canRequestTerminalFocus(
                    sessionID: sessionID, paneID: paneID, sessionStore: sessionStore
                ),
                let surface = ghosttyRuntime.cachedSurfaceView(for: paneID),
                let window = surface.window,
                window.isKeyWindow, window.attachedSheet == nil
            else { return }
            window.makeFirstResponder(surface)
        }
    }

    var newWorkspaceMenu: NewWorkspaceMenu {
        NewWorkspaceMenu(
            groups: sessionStore.groups.map { ($0.id, $0.name) },
            onNewWorkspace: addWorkspaceInCurrentContext,
            onNewWorkspaceInGroup: addWorkspace(inGroupID:),
            onNewWorkspaceGroup: onNewWorkspaceGroup
        )
    }

    func addWorkspaceInCurrentContext() {
        // INT-330: the top-level "+" button targets the currently selected
        // workspace's group. Cold-start falls back to the configured default.
        createSession {
            if let selectedSession = sessionStore.selectedSession,
                let owner = sessionStore.groups.first(where: { group in
                    group.sessions.contains(where: { $0.id == selectedSession.id })
                })
            {
                sessionStore.addSession(groupName: owner.name)
            } else {
                sessionStore.addSession(
                    groupName: appSettingsStore.workspaces.value.defaultGroup
                )
            }
        }
    }

    // A group can be renamed or deleted while the menu is open. Passing its old
    // name to addSession would recreate the group.
    private func addWorkspace(inGroupID groupID: SessionGroup.ID) {
        guard let target = sessionStore.groups.first(where: { $0.id == groupID }) else {
            return
        }
        createSession {
            sessionStore.addSession(groupName: target.name)
        }
    }

    func moveKeyboardFocus(offset: Int, visibleRows: [SidebarVisibleRow]) {
        focusKeyboardTarget(
            SidebarVisibleRows.target(
                after: focusedRowTarget,
                in: visibleRows,
                offset: offset
            ),
            viaKeyboardNavigation: true
        )
    }

    func moveSearchFocus(
        offset: Int,
        searchResultIDs: [TerminalSession.ID],
        displayedTitles: [TerminalSession.ID: String]
    ) -> Bool {
        guard !searchResultIDs.isEmpty else {
            return false
        }
        guard
            let targetID = SidebarSearchFocus.target(
                after: focusedSearchSessionID,
                in: searchResultIDs,
                offset: offset
            )
        else {
            return false
        }
        focusedSearchSessionID = targetID
        if let session = sessionStore.session(id: targetID),
            let index = searchResultIDs.firstIndex(of: targetID)
        {
            accessibilityAnnouncer.announce(
                SidebarSearchFocus.accessibilityAnnouncement(
                    label: sidebarTitle(for: session, displayedTitles: displayedTitles),
                    position: index + 1,
                    count: searchResultIDs.count
                )
            )
        }
        return true
    }

    func commitSearchSelection(topMatchID: TerminalSession.ID?) {
        guard let targetID = focusedSearchSessionID ?? topMatchID,
            let session = sessionStore.session(id: targetID)
        else {
            return
        }
        selectSession(session)
        focusedSearchSessionID = nil
        searchText = ""
    }

    var nativeKeyboardFocusedKey: SidebarNativeOutlineView.Key? {
        guard isKeyboardNavigating, let focusedRowTarget else { return nil }
        switch focusedRowTarget {
        case let .group(id): return .group(id)
        case let .session(id): return .workspace(id)
        }
    }

    func activateNativeKeyboardRow(_ key: SidebarNativeOutlineView.Key) -> KeyPress.Result {
        switch key {
        case let .group(id):
            guard focusedRowTarget == .group(id) else { return .ignored }
            toggleGroup(id)
        case let .workspace(id):
            guard focusedRowTarget == .session(id), let session = sessionStore.session(id: id) else { return .ignored }
            focusedRowTarget = nil
            isKeyboardNavigating = false
            selectSession(session)
        case .newWorkspace: return .ignored
        }
        return .handled
    }

    func focusKeyboardTarget(
        _ target: SidebarVisibleRowTarget?,
        viaKeyboardNavigation: Bool = false
    ) {
        // The focus ring un-hides only on *explicit* keyboard navigation (arrow
        // / Home / End). Programmatic default-focus — e.g. auto-focusing the
        // selected row when the sidebar gains focus — must NOT trip it, or the
        // ring sits permanently on the mouse-selected row (the original bug).
        // Mouse clicks move focus through SwiftUI's `.focused` binding and never
        // reach here, so they also leave the ring hidden.
        if viaKeyboardNavigation {
            isKeyboardNavigating = true
        }
        focusedRowTarget = target
    }

    func defaultSidebarFocusTarget(
        in visibleRows: [SidebarVisibleRow]
    ) -> SidebarVisibleRowTarget? {
        if let selectedSessionID = sessionStore.selectedSessionID {
            let selectedTarget = SidebarVisibleRowTarget.session(selectedSessionID)
            if visibleRows.contains(where: { $0.target == selectedTarget }) {
                return selectedTarget
            }
        }

        return SidebarVisibleRows.firstTarget(in: visibleRows)
    }
}
