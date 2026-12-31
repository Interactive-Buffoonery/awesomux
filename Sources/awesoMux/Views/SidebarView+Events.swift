import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import Foundation
import SwiftUI
import UniformTypeIdentifiers

extension SidebarView {
    func keyboardNavigation(_ sidebarContent: AnyView, rotorEntries: [SidebarWorkspaceRotorEntry], visibleRows: [SidebarVisibleRow])
        -> some View
    {
        sidebarContent
            .background(Color.awesoMux.surface.sidebar)
            .onHover { pointerInside in
                guard
                    let publication = SidebarDragPointerPolicy.hoverPublication(
                        isDragActive: activeDragID != nil || nativeDragKind != nil,
                        pointerInside: pointerInside
                    )
                else { return }
                onSidebarHover(publication)
            }
            .accessibilityRotor("Workspaces") {
                ForEach(isWorkspacesMode ? rotorEntries : []) { entry in
                    AccessibilityRotorEntry(Text(verbatim: entry.label), id: entry.id, in: workspaceRotorNamespace) {
                        if !sessionStore.isPinned(entry.id), !sessionStore.liftedSessionIDs.contains(entry.id),
                            let owner = sessionStore.groups.first(where: { $0.sessions.contains { $0.id == entry.id } })
                        {
                            collapsedGroupIDs.remove(owner.id)
                        }
                    }
                }
            }
            .onMoveCommand { direction in
                guard isWorkspacesMode, focusedRowTarget != nil else { return }
                switch direction {
                case .up:
                    moveKeyboardFocus(offset: -1, visibleRows: visibleRows)
                case .down:
                    moveKeyboardFocus(offset: 1, visibleRows: visibleRows)
                default:
                    break
                }
            }
            .onKeyPress(.home) {
                guard isWorkspacesMode, focusedRowTarget != nil else { return .ignored }
                focusKeyboardTarget(SidebarVisibleRows.firstTarget(in: visibleRows), viaKeyboardNavigation: true)
                return .handled
            }
            .onKeyPress(.end) {
                guard isWorkspacesMode, focusedRowTarget != nil else { return .ignored }
                focusKeyboardTarget(SidebarVisibleRows.lastTarget(in: visibleRows), viaKeyboardNavigation: true)
                return .handled
            }
    }

    func observeSearch(_ content: some View, isFiltering: Bool, searchResultIDs: [TerminalSession.ID]) -> some View {
        content
            .onDisappear {
                // The clear scheduler can hold a pending main-actor task for up
                // to `activeTimeout` after a drag starts. If the sidebar is torn
                // down inside that window (window closed, view replaced) nothing
                // else cancels it — disarm it here so it doesn't outlive the view.
                dragClearScheduler.cancel()
            }
            .onChange(of: isFiltering) { _, filtering in
                if filtering {
                    clearSidebarDragState()
                } else {
                    focusedSearchSessionID = nil
                }
            }
            .onChange(of: searchResultIDs) { previousIDs, ids in
                focusedSearchSessionID = SidebarSearchFocus.reconcile(
                    focusedSearchSessionID,
                    from: previousIDs,
                    to: ids
                )
            }
            .onChange(of: isSearchFocused) { _, focused in
                if !focused {
                    focusedSearchSessionID = nil
                }
            }
            .onChange(of: displayMode) { _, mode in
                searchText = SidebarSearchModePolicy.query(
                    afterChangingTo: mode,
                    currentQuery: searchText
                )
            }
    }

    func observePreferences(_ content: some View) -> some View {
        content
            .onAppear {
                // Reappearing must preserve the window's manual footer choice.
                if !hasAppliedDefaultSidebar {
                    activityPanelOpen = appSettingsStore.appearance.value.defaultSidebar == .agents
                    hasAppliedDefaultSidebar = true
                }
                sessionStore.undoManager = undoManager
                // The setter's didSet refreshes the sticky and @Observable publishes
                // even a false→false write, so the default-off launch would
                // invalidate the sidebar for nothing.
                let enabled = appSettingsStore.appearance.value.promoteWorkspacesNeedingInput
                if sessionStore.needsInputSectionEnabled != enabled {
                    sessionStore.needsInputSectionEnabled = enabled
                }
            }
            .onChange(of: undoManager) { _, undoManager in
                sessionStore.undoManager = undoManager
            }
            .onChange(of: appSettingsStore.appearance.value.promoteWorkspacesNeedingInput) { _, enabled in
                sessionStore.needsInputSectionEnabled = enabled
            }
            // Changing the default is an explicit choice of view, so it applies now.
            .onChange(of: appSettingsStore.appearance.value.defaultSidebar) { _, mode in
                if mode == .agents { searchText = "" }
                activityPanelOpen = mode == .agents
            }
    }

    func observeSelection(_ content: some View, displayedTitles: [TerminalSession.ID: String], visibleRows: [SidebarVisibleRow])
        -> some View
    {
        content
            .onChange(of: sessionStore.selectedSessionID) { _, newValue in
                // The Workspaces list is hidden here, so expanding now would be
                // invisible; a return to Workspaces reveals the selection instead.
                guard isWorkspacesMode else {
                    sessionPendingRevealInWorkspaces = newValue
                    return
                }
                revealInOriginGroup(newValue)
            }
            .onChange(of: isWorkspacesMode) { _, isWorkspaces in
                guard isWorkspaces else { return }
                // Only a selection or return made in Agents reveals: a group the user
                // collapsed around the selection must survive switching views.
                if sessionPendingRevealInWorkspaces == sessionStore.selectedSessionID {
                    revealInOriginGroup(sessionPendingRevealInWorkspaces)
                }
                sessionPendingRevealInWorkspaces = nil
            }
            .onChange(of: sessionStore.groups.isEmpty, focusNewWorkspaceAfterEmptyTransition)
            .onChange(of: sessionStore.pinnedSessionIDs) { oldIDs, newIDs in
                pinnedSessionsChanged(oldIDs, newIDs, displayedTitles: displayedTitles)
            }
            .onChange(of: sessionStore.liftedSessionIDs) { oldIDs, newIDs in
                liftedSessionsChanged(oldIDs, newIDs, displayedTitles: displayedTitles)
            }
            .onChange(of: activityPanelOpen) { _, open in
                if !open { activityPanelScrollTarget = nil }
            }
            .onChange(of: focusRequestID) { _, requestID in
                handleFocusRequest(requestID, visibleRows: visibleRows)
            }
            .onChange(of: focusedRowTarget) { _, target in
                guard isWorkspacesMode else { return }
                guard let sessionID = SidebarVisibleRows.sessionID(for: target) else {
                    return
                }
                sessionStore.selectedSessionID = sessionID
            }
    }

    private func pinnedSessionsChanged(
        _ oldIDs: [TerminalSession.ID], _ newIDs: [TerminalSession.ID], displayedTitles: [TerminalSession.ID: String]
    ) {
        // Single all-paths hook for pin/unpin side effects (sidebar menu,
        // ⌥⌘P, command palette all mutate this array). A pure reorder
        // leaves the ID set unchanged (added/removed both empty → no-op),
        // so it doesn't collide with `movePinnedSession`'s announcement.
        let added = Set(newIDs).subtracting(oldIDs)
        let removed = Set(oldIDs).subtracting(newIDs)
        // Skip wholesale replacement (state restore) — a real toggle is
        // exactly one net add or one net remove.
        guard added.count + removed.count == 1 else {
            return
        }
        if let addedID = added.first, let session = sessionStore.session(id: addedID) {
            accessibilityAnnouncer.announce(
                "Pinned \(sidebarTitle(for: session, displayedTitles: displayedTitles))"
            )
        }
        if let removedID = removed.first,
            let session = sessionStore.session(id: removedID),
            let group = sessionStore.groups.first(where: { group in
                group.sessions.contains { $0.id == removedID }
            })
        {
            // An unpinned workspace that still needs input moves to the Needs
            // Input section, not back to its group — announcing a return and
            // expanding the group would both be wrong.
            if sessionStore.needsInputSectionEnabled,
                SidebarAttentionProjection.isLifted(
                    session,
                    stickySessionID: nil,
                    unansweredTurnPaneIDs: sessionStore.unansweredTurnPaneIDs
                )
            {
                accessibilityAnnouncer.announce(
                    String(
                        localized:
                            "Unpinned \(sidebarTitle(for: session, displayedTitles: displayedTitles)), moved to Needs Attention",
                        comment:
                            "VoiceOver announcement when unpinning a workspace that still needs input; the placeholder is the workspace title"
                    )
                )
            } else {
                // Auto-expand the origin group so the returning tile isn't
                // hidden under a collapsed header. A pin pruned on close has
                // no live session → this lookup fails → no-op, as intended.
                collapsedGroupIDs.remove(group.id)
                accessibilityAnnouncer.announce(
                    "Unpinned \(sidebarTitle(for: session, displayedTitles: displayedTitles)), returned to \(group.name)"
                )
            }
        }
    }

    private func liftedSessionsChanged(
        _ oldIDs: [TerminalSession.ID], _ newIDs: [TerminalSession.ID], displayedTitles: [TerminalSession.ID: String]
    ) {
        guard isWorkspacesMode else {
            let removedID = SidebarLiftedSectionTransition.singleRemoval(from: oldIDs, to: newIDs)
            if let removedID, removedID == sessionStore.selectedSessionID {
                sessionPendingRevealInWorkspaces = removedID
            }
            return
        }
        // Twin of the pin handler above, for the other synthetic section. A
        // workspace leaving Needs Attention while its origin group is collapsed
        // otherwise just vanishes — no expand, nothing spoken.
        // An addition driven by an attention reason stays silent, because
        // WorkspaceAttentionAnnouncementTracker already speaks a workspace
        // entering needs-attention and two announcements for one event is
        // worse than none.
        //
        // The unanswered-turn source gets its own, because the tracker
        // structurally cannot reach it: the tracker speaks a crossing into
        // `.needsAttention`/`.done`/`.error`, and an idle prompt leaves the
        // pane at `.waiting` with no attention reason by design. Sighted
        // users get the row moving to the top of the sidebar; without this
        // there is no non-visual channel at all.
        if let addedID = SidebarLiftedSectionTransition.singleAddition(
            from: oldIDs,
            to: newIDs
        ),
            let session = sessionStore.session(id: addedID),
            SidebarLiftedSectionTransition.announcesArrival(
                of: session,
                unansweredTurnPaneIDs: sessionStore.unansweredTurnPaneIDs
            )
        {
            accessibilityAnnouncer.announce(
                String(
                    localized:
                        "\(sidebarTitle(for: session, displayedTitles: displayedTitles)) is waiting for a reply, moved to Needs Attention",
                    comment:
                        "VoiceOver announcement when a workspace whose finished turn went unanswered moves into the Needs Attention section; the placeholder is the workspace title"
                )
            )
        }
        guard
            let removedID = SidebarLiftedSectionTransition.singleRemoval(
                from: oldIDs,
                to: newIDs
            ),
            let session = sessionStore.session(id: removedID),
            // A lifted workspace that was pinned moves to the Pinned section,
            // not back to its group — the pin handler owns that announcement.
            !sessionStore.isPinned(removedID),
            let group = sessionStore.groups.first(where: { group in
                group.sessions.contains { $0.id == removedID }
            })
        else {
            return
        }
        // A closed workspace has no live session → the lookup above fails →
        // no-op, same as the pin handler's pruned-pin case.
        collapsedGroupIDs.remove(group.id)
        accessibilityAnnouncer.announce(
            String(
                localized:
                    "\(sidebarTitle(for: session, displayedTitles: displayedTitles)) left Needs Attention, returned to \(group.name)",
                comment:
                    "VoiceOver announcement when a workspace stops needing input; first placeholder is the workspace title, second is its group name"
            )
        )
    }
}
