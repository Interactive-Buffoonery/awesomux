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
    /// Pops the head of the recently-closed buffer and restores the
    /// workspace from its captured layout. The store path preserves uncontested
    /// session/split/pane ids (reminting only on live collision) and re-validates per-pane working directories
    /// (missing paths fall back to `~`); libghostty surfaces will be spawned
    /// lazily by `GhosttySurfaceView` on render, so no preemptive runtime
    /// wiring is needed here.
    ///
    /// VoiceOver announcement on completion: a sighted user gets sidebar
    /// movement + selection-highlight feedback for free; a VoiceOver user
    /// without this post would get only the menu-dismiss sound and no idea
    /// what happened. Mirrors `scheduleDockBadgeAnnouncement`'s pattern.
    /// Posting on `.main` keeps the announcement queued after the menu has
    /// dismissed so it isn't swallowed by the menu's own AX traffic.
    func reopenMostRecentlyClosedWorkspace() {
        let restoredID = sessionStore.reopenMostRecentlyClosed()
        if restoredID != nil {
            appDelegate.surfacePrimaryWindow()
        }
        DispatchQueue.main.async {
            let announcement: String
            if let restoredID,
                let session = self.sessionStore.session(id: restoredID)
            {
                announcement = String(
                    localized: "Reopened workspace \(Self.compactTitle(session.title))",
                    comment: "VoiceOver announcement after Cmd-Shift-T reopens a closed workspace; argument is the workspace title."
                )
            } else {
                announcement = String(
                    localized: "No recently closed workspace to reopen",
                    comment: "VoiceOver announcement when Cmd-Shift-T is invoked but the recently-closed cache is empty or fully expired."
                )
            }
            NSAccessibility.post(
                element: NSApplication.shared,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: announcement,
                    .priority: NSAccessibilityPriorityLevel.medium.rawValue,
                ]
            )
        }
    }

    /// A recently-closed entry may have reopened or aged out since the submenu
    /// or palette was built. If `reopen` returns nil, beep instead of surfacing
    /// the window. VoiceOver feedback mirrors `reopenMostRecentlyClosedWorkspace`.
    func reopenRecentWorkspace(_ entry: RecentlyClosedWorkspace) {
        let restoredID = sessionStore.reopen(entry)
        guard restoredID != nil else {
            signalReopenEntryUnavailable()
            return
        }
        appDelegate.surfacePrimaryWindow()
        DispatchQueue.main.async {
            guard let restoredID,
                let session = self.sessionStore.session(id: restoredID)
            else {
                return
            }
            let announcement = String(
                localized: "Reopened workspace \(Self.compactTitle(session.title))",
                comment:
                    "VoiceOver announcement after a recently-closed workspace is reopened from the picker; argument is the workspace title."
            )
            NSAccessibility.post(
                element: NSApplication.shared,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: announcement,
                    .priority: NSAccessibilityPriorityLevel.medium.rawValue,
                ]
            )
        }
    }

    /// Feedback for a Recently Closed entry that went stale between list
    /// build and selection (reopened from another surface, or TTL-expired).
    /// The beep alone is invisible to VoiceOver — announce the miss so a
    /// screen-reader user can tell "stale entry" from "nothing happened".
    /// Deferred like the reopen success path so the menu's own AX traffic
    /// doesn't swallow it.
    func signalReopenEntryUnavailable() {
        NSSound.beep()
        DispatchQueue.main.async {
            let announcement = String(
                localized: "That workspace is no longer available to reopen",
                comment: "VoiceOver announcement when a Recently Closed entry was already reopened or expired before the user selected it."
            )
            NSAccessibility.post(
                element: NSApplication.shared,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: announcement,
                    .priority: NSAccessibilityPriorityLevel.medium.rawValue,
                ]
            )
        }
    }

    func signalPaletteTargetUnavailable() {
        NSSound.beep()
        DispatchQueue.main.async {
            let announcement = String(
                localized: "The command palette changed. Open it and choose again.",
                comment:
                    "VoiceOver announcement when a command palette action is rejected because its captured target or availability changed."
            )
            NSAccessibility.post(
                element: NSApplication.shared,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: announcement,
                    .priority: NSAccessibilityPriorityLevel.medium.rawValue,
                ]
            )
        }
    }

    var selectedSessionHasMultiplePanes: Bool {
        sessionStore.selectedSession?.layout.hasMultiplePanes ?? false
    }

    var selectedSessionPaneCount: Int {
        sessionStore.selectedSession?.layout.visiblePaneCount ?? 0
    }

    var selectedSessionHasMultipleDocumentTabs: Bool {
        (sessionStore.selectedSession?.layout.firstDocumentGroup?.stripEntries.count ?? 0) > 1
    }

    var selectedSessionHasDocumentTabs: Bool {
        !(sessionStore.selectedSession?.layout.firstDocumentGroup?.entries.isEmpty ?? true)
    }

    /// The selected document tab, when it is an app-rendered agent transcript.
    /// Scoped to the selection rather than the whole group: Resume stages the
    /// selected document's own session.
    var selectedSessionTranscriptTab: DocumentPane? {
        sessionStore.selectedSession?.layout.firstDocumentGroup?.selectedTab
            .flatMap { $0.agentTranscriptIdentity == nil ? nil : $0 }
    }

    var canOpenSelectedSessionInIDE: Bool {
        guard appSettingsStore.workspaces.value.openInIDEEnabled,
            let session = sessionStore.selectedSession
        else {
            return false
        }
        return IDEOpenTarget.isEligible(session: session)
    }

    func toggleCompanionTab(in sessionID: TerminalSession.ID) {
        guard !isAnySheetPresented, AppDialog.primary?.attachedSheet == nil,
            sessionStore.selectedSessionID == sessionID
        else { return }
        documentTabActions.perform {
            guard let session = sessionStore.session(id: sessionID), let group = session.layout.firstDocumentGroup,
                let tabToMove = group.companionTab ?? group.tabToShowSideBySide
            else { return }
            // Returning a tab must not take the keyboard from another terminal. The palette
            // holds focus itself, so then trust the active pane when only terminals are shown.
            let typingInTerminal =
                NSApp.awesoMuxPrimaryContentWindow?.firstResponder is GhosttySurfaceNSView
                || (group.companionTab?.terminal != nil && group.selectedTerminal != nil)
            let keepsFocus = group.companion != nil && typingInTerminal && session.activePaneID != tabToMove.id
            documentTabActions.captureScroll(in: sessionID, tabID: tabToMove.id)
            guard let tab = sessionStore.toggleCompanion(in: sessionID, keepingFocus: keepsFocus) else { return }
            if keepsFocus {
                PrimaryContentFocusRouter.requestTerminalFocus(
                    sessionID: sessionID, paneID: session.activePaneID, sessionStore: sessionStore
                )
            } else if let browser = group.selectedTerminal, browser.isBrowser {
                PrimaryContentFocusRouter.requestTerminalFocus(
                    sessionID: sessionID, paneID: browser.id, sessionStore: sessionStore
                )
            } else if tab.terminal != nil {
                PrimaryContentFocusRouter.requestTerminalFocus(
                    sessionID: sessionID, paneID: tab.id, sessionStore: sessionStore
                )
            } else {
                documentTabActions.requestFocus(for: tab.id, in: sessionID)
            }
            TerminalAccessibilityAnnouncer.announce(
                group.companion == nil
                    ? String(localized: "Moved tab below the terminal")
                    : String(localized: "Moved tab back to tabs")
            )
        }
    }

    /// Cycle the selected document tab by `offset`, wrapping at both ends.
    /// Do not switch while a comment draft is open: remounting the document view
    /// would destroy typed text, bypassing `DocumentComposeGuard`'s protection
    /// for agent-driven opens. Mouse selection already dismisses the transient
    /// popover before switching and needs no guard.
    func selectAdjacentDocumentTab(offset: Int) {
        guard let session = sessionStore.selectedSession,
            let targetTabID = session.layout.firstDocumentGroup?.adjacentTabID(offset: offset)
        else {
            return
        }
        documentTabActions.selectTab(targetTabID, in: session.id, store: sessionStore)
    }

    /// The tab pill's close X refuses first responder, so this command provides
    /// Full Keyboard Access. Apply the tab-cycling compose guard: closing the
    /// selected tab would destroy an open draft.
    func closeSelectedDocumentTab() {
        if let session = sessionStore.selectedSession,
            let pane = session.layout.firstDocumentGroup?.selectedTerminal
        {
            requestClosePane(pane.id, in: session.id)
            return
        }
        documentTabActions.perform {
            guard let session = sessionStore.selectedSession,
                let selectedTab = session.layout.firstDocumentGroup?.selectedTab
            else {
                return
            }
            guard PullRequestDraftCloseGuard.closeTab(selectedTab, in: session.id, store: sessionStore)
            else { return }
            SessionPersistence.scheduleGeneratedDocumentPrune(keeping: sessionStore)
            // Same announcement as the pill's close X (TerminalPaneView) so the
            // outcome is spoken regardless of which affordance closed the tab.
            TerminalAccessibilityAnnouncer.announce(
                String(
                    localized: "Closed \(selectedTab.title)",
                    comment: "VoiceOver announcement after closing a document tab"
                )
            )
        }
    }

    var selectedSessionCanMarkSeen: Bool {
        guard let session = sessionStore.selectedSession else {
            return false
        }
        return sessionStore.canMarkWorkspaceSeen(id: session.id)
    }

    var selectedManagedSSHConversionTarget: RemoteTarget? {
        guard let session = sessionStore.selectedSession else { return nil }
        return sessionStore.managedSSHConversionSuggestion(
            sessionID: session.id,
            paneID: session.activePaneID
        )
    }

    // Counts sessions across all groups, not groups: "Previous/Next Workspace"
    // walks the flattened session list, so the commands are only meaningful when
    // there's more than one session to move between.
    var hasMultipleSessions: Bool {
        sessionStore.groups.reduce(0) { count, group in
            count + group.sessions.count
        } > 1
    }

    func hasWorkspace(atFlatIndex index: Int) -> Bool {
        index >= 0
            && index
                < sessionStore.groups.reduce(0) { count, group in
                    count + group.sessions.count
                }
    }

    func canRunWorkspaceShortcut(hasTarget: Bool) -> Bool {
        WorkspaceCommandShortcutPolicy.canRun(
            isAnySheetPresented: isAnySheetPresented,
            isCommandPaletteVisible: commandPaletteController.isVisible,
            hasTarget: hasTarget
        )
    }

    func runWorkspaceJumpShortcut(atFlatIndex index: Int) {
        guard canRunWorkspaceShortcut(hasTarget: hasWorkspace(atFlatIndex: index)) else {
            return
        }
        selectWorkspace(atFlatIndex: index)
    }

    func runPreviousWorkspaceShortcut() {
        guard canRunWorkspaceShortcut(hasTarget: hasMultipleSessions) else {
            return
        }
        selectWorkspaceRelative(offset: -1)
        if sessionStore.selectedSessionID != nil {
            appDelegate.surfacePrimaryWindowIfNotVisible()
        }
    }

    func runNextWorkspaceShortcut() {
        guard canRunWorkspaceShortcut(hasTarget: hasMultipleSessions) else {
            return
        }
        selectWorkspaceRelative(offset: 1)
        if sessionStore.selectedSessionID != nil {
            appDelegate.surfacePrimaryWindowIfNotVisible()
        }
    }

    // Resolve jumps and Previous/Next from the sidebar's lifted-first visual
    // order so digit shortcuts land on the tile showing that badge. Navigation
    // stays filter-blind; the sidebar's filtered badge snapshot is view-local.
    private func workspaceNavigationOrder() -> [TerminalSession.ID] {
        WorkspaceNavigationOrder.liftedFirstSessionIDs(
            in: sessionStore.groups,
            liftedSessionIDs: sessionStore.liftedSessionIDs,
            pinnedSessionIDs: sessionStore.pinnedSessionIDs
        )
    }

    func selectWorkspace(atFlatIndex index: Int) {
        let order = workspaceNavigationOrder()
        guard order.indices.contains(index) else {
            return
        }
        sessionStore.selectedSessionID = order[index]
    }

    func selectWorkspaceRelative(offset: Int) {
        guard
            let step = WorkspaceNavigationOrder.step(
                offset: offset,
                currentSelection: sessionStore.selectedSessionID,
                run: workspaceTraversalRun,
                freshOrder: workspaceNavigationOrder()
            )
        else {
            workspaceTraversalRun = nil
            return
        }
        sessionStore.selectedSessionID = step.selection
        workspaceTraversalRun = step.run
    }
}
