import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import Foundation
import SwiftUI
import UniformTypeIdentifiers

extension SidebarView {

    /// Selection can land inside a collapsed group via more than notification
    /// clicks (⌘+number, prev/next workspace) — expanding here covers all of them
    /// from one place instead of each caller.
    func revealInOriginGroup(_ sessionID: TerminalSession.ID?) {
        guard let sessionID,
            let group = sessionStore.groups.first(where: { group in
                group.sessions.contains { $0.id == sessionID }
            })
        else {
            return
        }
        // A pinned or lifted session renders in a synthetic section, not its
        // origin group; silently expanding that origin group would be a
        // surprising side effect (especially on the collapsed rail). Gated on
        // the setting so the default configuration keeps its old behavior.
        // The store's list already resolves the setting, the sticky, and
        // pinned precedence — re-deriving membership here could disagree
        // with the section actually on screen.
        let isLifted = sessionStore.liftedSessionIDs.contains(sessionID)
        guard !sessionStore.isPinned(sessionID), !isLifted else {
            return
        }
        collapsedGroupIDs.remove(group.id)
    }

    func handleFocusRequest(_ requestID: UUID?, visibleRows: [SidebarVisibleRow]) {
        if requestID != nil {
            ShortcutDiagnostics.log("stage=sidebarView receivedFocusRequest=true")
            if displayMode == .collapsed {
                ShortcutDiagnostics.log("stage=sidebarView action=focusRail")
                if let target = defaultSidebarFocusTarget(in: visibleRows) {
                    focusKeyboardTarget(target)
                } else {
                    focusedRowTarget = nil
                    emptyFocusRequestID += 1
                }
                return
            }

            guard !searchFieldAppearsFocused else {
                ShortcutDiagnostics.log("stage=sidebarView action=focusSearch skipped=alreadyFocused")
                return
            }

            // @FocusState won't re-fire if it already reads `true` (e.g. the
            // chord arrives while SwiftUI thinks the field is focused but the
            // AppKit field editor isn't first responder). Reset to false, then
            // re-assert true on the next runloop tick so SwiftUI re-applies
            // first responder even from the already-"focused" state.
            isSearchFocused = false
            DispatchQueue.main.async {
                ShortcutDiagnostics.log("stage=sidebarView action=focusSearch")
                isSearchFocused = true
            }
        }
    }

    private var searchFieldAppearsFocused: Bool {
        isSearchFocused && NSApp.keyWindow?.firstResponder is NSTextView
    }

    func focusNewWorkspaceAfterEmptyTransition(_ wasEmpty: Bool, _ isEmpty: Bool) {
        guard !wasEmpty, isEmpty else { return }
        DispatchQueue.main.async {
            guard sessionStore.groups.isEmpty else { return }
            focusedRowTarget = nil
            emptyFocusRequestID += 1
        }
    }

    // The palette shortcut is user-rebindable; resolve the live binding so the
    // rail tooltip tracks Settings instead of advertising a stale ⌘K.
    private var paletteShortcutSymbol: String {
        KeyboardShortcutCatalog.commandPaletteDisplaySymbol(
            keyboard: appSettingsStore.keyboard.value
        )
    }

    @ViewBuilder
    func searchHeader(
        topMatchID: TerminalSession.ID?,
        searchResultIDs: [TerminalSession.ID],
        displayedTitles: [TerminalSession.ID: String]
    ) -> some View {
        if displayMode == .collapsed {
            collapsedSearchHeader
        } else {
            expandedSearchHeader(
                topMatchID: topMatchID,
                searchResultIDs: searchResultIDs,
                displayedTitles: displayedTitles
            )
        }
    }

    private var collapsedSearchHeader: some View {
        VStack(spacing: 6) {
            Button {
                onToggleCommandPalette()
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.aw.railText)
            // Same family as a workspace tile's fill (SidebarSessionTile.swift
            // tileBackground), dimmed a notch so search reads as a utility
            // control rather than "one more workspace" next to the actual
            // tiles below it.
            .background(Color.aw.surface.elevated.opacity(0.6), in: RoundedRectangle(cornerRadius: AwRadius.panel))
            .accessibilityLabel("Search")
            .accessibilityHint("Opens the command palette to search workspaces and actions.")
            .help("Search workspaces and actions (\(paletteShortcutSymbol))")

            NewWorkspaceMenuButton(
                size: 40,
                cornerRadius: AwRadius.panel,
                restFill: Color.aw.surface.elevated.opacity(0.6),
                menu: newWorkspaceMenu
            )
            .equatable()
        }
        .padding(.top, 10)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
    }

    private func expandedSearchHeader(
        topMatchID: TerminalSession.ID?,
        searchResultIDs: [TerminalSession.ID],
        displayedTitles: [TerminalSession.ID: String]
    ) -> some View {
        let searchHelp = SidebarAgentStateSearchToken.localizedSearchHelp()

        return HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color.aw.railText)
                    .accessibilityHidden(true)

                SidebarSearchField(
                    text: $searchText,
                    isFocused: $isSearchFocused,
                    isEnabled: activeDragID == nil,
                    accessibilityHelp: searchHelp,
                    onMoveFocus: { offset in
                        moveSearchFocus(
                            offset: offset,
                            searchResultIDs: searchResultIDs,
                            displayedTitles: displayedTitles
                        )
                    },
                    onSubmit: {
                        commitSearchSelection(topMatchID: topMatchID)
                    },
                    onEscape: {
                        if !searchText.isEmpty {
                            searchText = ""
                            return true
                        }
                        return false
                    }
                )

                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.aw.railText)
                    .accessibilityLabel("Clear search")
                    .help("Clear Search")
                }
            }
            .frame(minHeight: AwSpacing.searchFieldHeight)
            .padding(.horizontal, 10)
            .background(Color.aw.surface.elevated, in: RoundedRectangle(cornerRadius: 7))
            .overlay {
                RoundedRectangle(cornerRadius: 7)
                    .stroke(Color.aw.border2, lineWidth: 0.5)
            }

            if isWorkspacesMode {
                NewWorkspaceSplitButton(
                    restFill: Color.aw.surface.elevated,
                    menu: newWorkspaceMenu,
                    primaryFocusRequestID: emptyFocusRequestID,
                    primaryFocusIsActive: sessionStore.groups.isEmpty
                )
                .equatable()
            } else {
                NewWorkspaceMenuButton(
                    size: AwSpacing.searchFieldHeight,
                    cornerRadius: 7,
                    restFill: Color.aw.surface.elevated,
                    menu: newWorkspaceMenu,
                    forAgents: true
                )
                .equatable()
                .overlay {
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(Color.aw.border2, lineWidth: 0.5)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }
}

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

    private var newWorkspaceMenu: NewWorkspaceMenu {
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

    private func moveSearchFocus(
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

    private func commitSearchSelection(topMatchID: TerminalSession.ID?) {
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

    private func defaultSidebarFocusTarget(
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

    /// Builds only the query-dependent projection. The filter-independent agent
    /// roster lives in `SidebarActivitySection`, whose equatable boundary is
    /// keyed to the session tree rather than `searchText`.
    func computedSnapshot(
        query: String,
        isFiltering: Bool,
        titles: [TerminalSession.ID: String]
    ) -> SidebarSnapshot {
        let projection = Self.searchProjection(
            groups: sessionStore.groups,
            query: query,
            titles: titles
        )

        // Float pinned sessions into the synthetic Pinned section and drop
        // them from their origin groups. The empty-group trim (visible only
        // while filtering) folds into the projection's input here.
        let pinnedProjection = SidebarPinnedProjection.apply(
            entries: isFiltering
                ? projection.entries.filter { !$0.sessions.isEmpty }
                : projection.entries,
            pinnedSessionIDs: sessionStore.pinnedSessionIDs,
            isFiltering: isFiltering,
            searchTopMatch: projection.topMatch
        )

        guard sessionStore.needsInputSectionEnabled else {
            return SidebarSnapshot(
                entries: pinnedProjection.entries,
                attention: [],
                pinned: pinnedProjection.pinned,
                topMatchID: pinnedProjection.topMatch
            )
        }

        // Runs over the pinned projection's REDUCED entries, so a pinned
        // workspace is already absent and can never be lifted twice — that is
        // the whole of "pinned wins". Needs Attention renders above Pinned, so it
        // also gets the last word on the filter's top match.
        let attentionProjection = SidebarAttentionProjection.apply(
            entries: pinnedProjection.entries,
            liftedSessionIDs: sessionStore.liftedSessionIDs,
            isFiltering: isFiltering,
            searchTopMatch: pinnedProjection.topMatch
        )

        return SidebarSnapshot(
            entries: attentionProjection.entries,
            attention: attentionProjection.attention,
            pinned: pinnedProjection.pinned,
            topMatchID: attentionProjection.topMatch
        )
    }
}

extension SidebarView {

    /// Kept as one recognizable projection call so search-haystack additions
    /// remain localized (including agent-state tokens).
    ///
    /// `titles` is the body-level coarse-channel map: search must match the
    /// name the ROW shows, or a fuzzy match highlights — and a VoiceOver user
    /// hears — a string no visible row carries (issue #327).
    ///
    /// `internal` so the haystack can be exercised against a real store's
    /// `groups` — the search-after-a-display-only-title-write case (issue #311)
    /// has to run the SAME projection the body does, not a re-declared copy.
    static func searchProjection(
        groups: [SessionGroup],
        query: String,
        titles: [TerminalSession.ID: String] = [:]
    ) -> SidebarSearchProjection.Output {
        SidebarSearchProjection.project(
            groups: groups,
            query: query,
            haystacks: { session in
                SidebarSearchHaystacks(
                    title: titles[session.id] ?? session.title,
                    location: session.sidebarLocation.searchText,
                    agentState: SidebarAgentStateSearchToken(
                        agentState: session.effectiveChromeState
                    )
                )
            }
        )
    }

    private func liftedRowActions(
        displayedTitles: [TerminalSession.ID: String]
    ) -> SidebarLiftedRowActions {
        SidebarLiftedRowActions(
            onSelect: selectSession,
            onTogglePin: { session in
                sessionStore.togglePin(sessionID: session.id)
            },
            onClose: {
                onCloseWorkspace(Self.workspaceActionSession($0, title: displayedTitles[$0.id]))
            },
            onClear: {
                onClearWorkspace(Self.workspaceActionSession($0, title: displayedTitles[$0.id]))
            },
            onRename: onRenameWorkspace,
            onSetEmoji: onSetWorkspaceEmoji,
            onRemoveEmoji: onRemoveWorkspaceEmoji,
            onAcknowledge: { session in
                sessionStore.markWorkspaceSeen(id: session.id)
            },
            onToggleNotificationsMute: { session in
                sessionStore.setNotificationsMuted(
                    id: session.id,
                    muted: !session.notificationsMuted
                )
            },
            canMakeWorkspaceManaged: canMakeWorkspaceManaged,
            onMakeWorkspaceManaged: onMakeWorkspaceManaged,
            onNewSessionHere: newSessionInLiftedOrigin,
            onMoveToGroup: { sessionID, destinationGroupID in
                moveSession(
                    sessionID,
                    toGroupID: destinationGroupID,
                    atIndex: SessionStore.appendIndex
                )
            }
        )
    }

    /// The synthetic Needs Attention section. Extracted from `body` as a
    /// `@ViewBuilder` func (matching `pinnedSection`) so its callback closures
    /// don't push the already-large body expression past the type-checker's
    /// budget.
    @ViewBuilder
    func attentionSection(
        attention: [LiftedSessionEntry],
        markSeenSessionIDs: Set<TerminalSession.ID>,
        density: SidebarDensity,
        isFiltering: Bool,
        jumpIndexBySessionID: [TerminalSession.ID: Int],
        duplicateDisambiguationBySessionID: [TerminalSession.ID: SidebarDuplicateDisambiguation],
        displayedTitles: [TerminalSession.ID: String]
    ) -> some View {
        SidebarAttentionSectionView(
            attention: attention,
            density: density,
            displayMode: displayMode,
            isFiltering: isFiltering,
            selectedSessionID: sessionStore.selectedSessionID,
            allGroups: sessionStore.groups,
            jumpIndexBySessionID: jumpIndexBySessionID,
            workspacesWithBackgroundedFloatingWork: workspacesWithBackgroundedFloatingWork,
            duplicateDisambiguationBySessionID: duplicateDisambiguationBySessionID,
            markSeenSessionIDs: markSeenSessionIDs,
            actions: liftedRowActions(displayedTitles: displayedTitles),
            onWorkspaceDragStarted: beginWorkspaceDrag,
            onDragEnded: clearSidebarDragState,
            focusedRowTarget: $focusedRowTarget,
            focusedSearchSessionID: focusedSearchSessionID,
            isKeyboardNavigating: $isKeyboardNavigating
        )
    }

    /// The synthetic Pinned section. Extracted from `body` as a `@ViewBuilder`
    /// func (the file's existing `searchHeader` pattern) so its callback closures
    /// don't push the already-large body expression past the type-checker's
    /// budget.
    @ViewBuilder
    func pinnedSection(
        pinned: [LiftedSessionEntry],
        markSeenSessionIDs: Set<TerminalSession.ID>,
        density: SidebarDensity,
        isFiltering: Bool,
        jumpIndexBySessionID: [TerminalSession.ID: Int],
        duplicateDisambiguationBySessionID: [TerminalSession.ID: SidebarDuplicateDisambiguation],
        displayedTitles: [TerminalSession.ID: String]
    ) -> some View {
        SidebarPinnedSectionView(
            pinned: pinned,
            density: density,
            displayMode: displayMode,
            isFiltering: isFiltering,
            selectedSessionID: sessionStore.selectedSessionID,
            allGroups: sessionStore.groups,
            jumpIndexBySessionID: jumpIndexBySessionID,
            workspacesWithBackgroundedFloatingWork: workspacesWithBackgroundedFloatingWork,
            duplicateDisambiguationBySessionID: duplicateDisambiguationBySessionID,
            markSeenSessionIDs: markSeenSessionIDs,
            actions: liftedRowActions(displayedTitles: displayedTitles),
            onMovePinned: { fromIndex, toIndex in
                movePinnedSession(
                    fromIndex: fromIndex,
                    toIndex: toIndex,
                    displayedTitles: displayedTitles
                )
            },
            onWorkspaceDragStarted: beginWorkspaceDrag,
            activeDragKind: activeDragKind,
            activeDragID: activeDragID,
            activeWorkspaceDragSourceID: activeWorkspaceDragSourceID,
            onDragRefreshed: refreshSidebarDrag,
            onDragEnded: clearSidebarDragState,
            onDragExited: scheduleSidebarDragStateClear,
            focusedRowTarget: $focusedRowTarget,
            focusedSearchSessionID: focusedSearchSessionID,
            isKeyboardNavigating: $isKeyboardNavigating
        )
    }

    /// "New Workspace Here" from a lifted tile (Needs Attention or Pinned) lands the
    /// new workspace in the session's origin group, matching the in-group tile.
    private func newSessionInLiftedOrigin(_ session: TerminalSession) {
        guard
            let origin = sessionStore.groups.first(where: { group in
                group.sessions.contains { $0.id == session.id }
            })
        else {
            return
        }
        createSession {
            sessionStore.addSession(
                workingDirectory: session.workingDirectory,
                groupName: origin.name
            )
        }
    }

    /// Selects a workspace and hands keyboard focus to its active pane. Shared
    /// by the in-group tile path and the Pinned section so the INT-652
    /// first-responder handoff can't drift between them.
    func selectSession(_ session: TerminalSession) {
        sessionStore.selectedSessionID = session.id
        // Hand keyboard focus to the workspace's active pane directly (same
        // move as the command palette's jump). The mount-time vacancy reclaim
        // alone can't do this promptly here: the clicked row holds AppKit focus
        // and SwiftUI only reconciles it away ~0.5s later, which reads as a dead
        // keyboard (INT-652). One runloop hop so the switch render has mounted
        // the surface into the window first.
        let paneID = session.activePaneID
        DispatchQueue.main.async {
            guard let surface = ghosttyRuntime.cachedSurfaceView(for: paneID),
                let window = surface.window
            else {
                return
            }
            window.makeFirstResponder(surface)
        }
    }

    /// The title the sidebar row currently shows, including an older scored
    /// snapshot while a title search match owns its highlight ranges.
    func sidebarTitle(
        for session: TerminalSession,
        displayedTitles: [TerminalSession.ID: String]
    ) -> String {
        displayedTitles[session.id] ?? session.displayTitle()
    }

    /// Carries the caller-selected title through the existing callback type.
    /// App actions use the ID to refetch current mutable state; only this copied
    /// title is presentation provenance for sheets and announcements.
    static func workspaceActionSession(
        _ session: TerminalSession,
        title: String?
    ) -> TerminalSession {
        var actionSession = session
        actionSession.title = title ?? session.displayTitle()
        return actionSession
    }

    func toggleGroup(_ id: SessionGroup.ID) {
        if collapsedGroupIDs.contains(id) {
            collapsedGroupIDs.remove(id)
        } else {
            collapsedGroupIDs.insert(id)
        }
    }

    func clearFilters() {
        searchText = ""
    }
}
