import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum SidebarDragPointerPolicy {
    static func hoverPublication(
        isDragActive: Bool,
        pointerInside: Bool
    ) -> Bool? {
        if isDragActive, !pointerInside { return nil }
        return pointerInside
    }

    static func clearPublication(
        wasDragActive: Bool,
        resampledPointerInside: Bool
    ) -> Bool? {
        wasDragActive ? resampledPointerInside : nil
    }
}

struct SidebarView: View {
    private static let localHostnames = LocalHostnames.resolve()

    @Bindable var sessionStore: SessionStore
    let ghosttyRuntime: GhosttyRuntime
    let workspacesWithBackgroundedFloatingWork: Set<TerminalSession.ID>
    let promotedSessionID: TerminalSession.ID?
    let promotionPulseSessionID: TerminalSession.ID?
    let onCloseWorkspace: (TerminalSession) -> Void
    let onClearWorkspace: (TerminalSession) -> Void
    let onCloseWorkspaceGroup: (SessionGroup) -> Void
    let onRenameWorkspace: (TerminalSession) -> Void
    let onSetWorkspaceEmoji: (TerminalSession) -> Void
    let onRemoveWorkspaceEmoji: (TerminalSession) -> Void
    let onRenameWorkspaceGroup: (SessionGroup) -> Void
    let onNewWorkspaceGroup: () -> Void
    let onConnectViaSSH: (SessionGroup) -> Void
    let canMakeWorkspaceManaged: (TerminalSession) -> Bool
    let onMakeWorkspaceManaged: (TerminalSession) -> Void
    let onOpenQuickSettings: () -> Void
    let onShowWelcomeTour: () -> Void
    /// Opens the command palette from the collapsed rail's search button —
    /// the rail is too narrow for the inline search field (INT-537).
    let onToggleCommandPalette: () -> Void
    /// Jump to an exact agent pane from the activity panel (INT-722). Wired by
    /// the app to select and focus that pane without answering its request.
    let onFocusPane: (TerminalSession.ID, UUID) -> Void
    let focusRequestID: UUID?
    /// Live sidebar width (updated per divider tick). Read in `body` (via the
    /// computed `displayMode`) so the sidebar re-renders — and its layout mode
    /// switches live as the drag crosses width bands — without re-rendering
    /// `ContentView` or the terminal pane (INT-535).
    let sidebarLiveWidth: SidebarLiveWidth
    let resampleSidebarPointer: () -> Bool?
    let onSidebarHover: (Bool) -> Void

    @State private var searchText = ""
    @State private var collapsedGroupIDs = Set<SessionGroup.ID>()
    @State private var activeDragKind: SidebarDragKind?
    @State private var nativeDragKind: SidebarDragKind?
    @State private var activeDragID: UUID?
    @State private var activeGroupDragSourceID: SessionGroup.ID?
    @State private var activeWorkspaceDragSourceID: TerminalSession.ID?
    @State private var activeWorkspaceDragSourceGroupID: SessionGroup.ID?
    /// Whether the active workspace drag started from a pinned tile. Frozen at
    /// drag start (not read live from the store) so a mid-drag ⌥⌘P pin/unpin
    /// can't flip which delegate family accepts the drop. Group drop targets
    /// reject when true and the pinned-section delegate accepts only when
    /// true — cross-boundary pin/unpin drags are out of scope for v1.
    @State private var activeWorkspaceDragSourceWasPinned = false
    @State private var dragClearScheduler = SidebarDragClearScheduler()
    @State private var accessibilityAnnouncer = SidebarAccessibilityAnnouncer()
    @State private var activityPanelOpen = false
    @State private var hasAppliedDefaultSidebar = false
    @State private var collapsedAgentSections = Set<AgentActivityRoster.Section>()
    @State private var collapsedPreviewAgentSections = Set<AgentActivityRoster.Section>()
    @Environment(\.awAccent) private var footerAccent
    @Environment(\.colorSchemeContrast) private var footerContrast
    @State private var agentPreviewOpen = false
    @State private var workspacePreviewOpen = false
    @State private var sessionPendingRevealInWorkspaces: TerminalSession.ID?
    @State private var activityPanelScrollRequestID = UUID()
    @State private var activityPanelScrollTarget: AgentDisplayState?
    @State private var lastDragWatchdogRefresh = Date.distantPast
    @State private var sidebarDragClearDeadline: Date?
    @State private var groupFrames: [SessionGroup.ID: CGRect] = [:]
    @State private var groupFrameCache = SidebarDragFrameCache<SessionGroup.ID>()
    @State private var groupDropIndex: Int?
    @State private var isSearchFocused = false
    @State private var focusedSearchSessionID: TerminalSession.ID?
    @Namespace private var workspaceRotorNamespace
    @FocusState private var focusedRowTarget: SidebarVisibleRowTarget?
    @State private var emptyFocusRequestID = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.undoManager) private var undoManager
    @Environment(AppSettingsStore.self) private var appSettingsStore
    @State private var isCommandKeyHeld = false
    // Focus-visible: the accent `awFocusRing` should only show while the user is
    // actually navigating by keyboard, not on the mouse-selected row. (The blue
    // macOS *system* ring is suppressed entirely via `.focusEffectDisabled()`.)
    // Set true only on explicit keyboard navigation — `focusKeyboardTarget(
    // viaKeyboardNavigation: true)` — never on programmatic default/auto-focus,
    // and cleared on any pointer interaction (tap/hover). Mouse users still see
    // the selected row via its tinted border.
    @State private var isKeyboardNavigating = false
    private let groupCoordinateSpaceName = "sidebar-groups"

    /// Rendered layout mode. Derived from the live width so it switches as a drag
    /// crosses width bands. Computed (not a stored param) so every use reads the
    /// live width reactively and re-renders only this pane (INT-535).
    private var displayMode: SidebarWidthMode {
        SidebarWidthPolicy.mode(for: sidebarLiveWidth.value)
    }

    var body: some View {
        // A display-only OSC title write updates storage without publishing
        // `groups` (issue #311), so nothing below re-derives on its own. The
        // store's single live-title gate releases both halves of what this body
        // needs at the same moment (issue #327): it publishes every affected
        // box's COARSE mirror — the values `sidebarResolvedTitles()` below reads
        // — and bumps the shared generation counter. Both fires matter: reading
        // the boxes makes this body depend on the coalesced values it projects
        // from; reading the counter is the one-store-property summary of that
        // same tick, pinned by a source-contract test.
        _ = sessionStore.liveTitleGeneration
        // ONE resolved title per roster session, from the same coarse mirror
        // the rows render (`liveTitleBox(for:)` seeds unrendered sessions from
        // storage). Every surface below that names a workspace derives from
        // this map, never straight from `session.title`, so a row and the
        // haystack / ordinals / rotor / agent panel beside it can never
        // disagree (issue #327, WCAG 4.1.2):
        let sidebarTitles = sessionStore.sidebarResolvedTitles()
        let unansweredPaneIDs = sessionStore.unansweredTurnPaneIDs
        let markSeenSessionIDs = Set(
            sessionStore.groups.flatMap(\.sessions).filter { session in
                session.panes.contains { $0.canMarkSeen || unansweredPaneIDs.contains($0.id) }
            }.map(\.id))
        // Trim once at the body and thread the normalized query through every
        // dependent computation. Two readers of `searchText` previously
        // disagreed on whether whitespace-only input meant "filtering": the
        // trim happened in `computedSnapshot` but not here, so a single space
        // would force-expand collapsed groups while the snapshot rendered as
        // unfiltered.
        let normalizedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let isFiltering = !normalizedQuery.isEmpty
        let snapshot = computedSnapshot(
            query: normalizedQuery,
            isFiltering: isFiltering,
            titles: sidebarTitles
        )
        let displayedTitles = snapshot.displayedTitles(fallingBackTo: sidebarTitles)
        // Disambiguate across lifted AND in-group tiles, keyed by each lifted
        // tile's ORIGIN group identity — feeding lifted entries under a
        // synthetic group would change the "N of M" qualifiers a lifted tile
        // shares with its still-in-group twin (INT-737 review).
        let liftedEntries = snapshot.attention + snapshot.pinned
        let disambiguationInput: [SidebarGroupEntry] =
            liftedEntries.isEmpty
            ? snapshot.entries
            : snapshot.entries
                + liftedEntries.map { liftedEntry in
                    SidebarGroupEntry(
                        group: liftedEntry.originGroup,
                        unfilteredIndex: liftedEntry.originGroupUnfilteredIndex,
                        sessions: [liftedEntry.entry]
                    )
                }
        let duplicateDisambiguationBySessionID =
            SidebarDuplicateDisambiguator.disambiguationBySessionID(
                for: disambiguationInput,
                titles: displayedTitles,
                localHostnames: Self.localHostnames
            )
        let density = SidebarDensity(compact: appSettingsStore.general.value.sidebarCompactMode)
        let visibleGroupIDs = snapshot.entries.map { $0.group.id }
        // The rotor already flattens the sidebar in render order — synthetic
        // sections first, then groups — so it is the single definition of that
        // order here rather than a second hand-built concatenation that could
        // drift from it. Jump digits and the search result ring both read it, and
        // it must stay in lockstep with
        // WorkspaceNavigationOrder.liftedFirstSessionIDs, which the ⌘-digit ACTION
        // resolves from (guarded by SidebarAttentionChainingTests).
        let rotorEntries = SidebarVisibleRows.rotorEntries(
            attention: snapshot.attention,
            pinned: snapshot.pinned,
            for: snapshot.entries,
            titles: displayedTitles
        )
        let orderedVisibleSessionIDs = rotorEntries.map(\.id)
        let jumpIndexBySessionID = Dictionary(
            orderedVisibleSessionIDs
                .enumerated()
                .map { ($0.element, $0.offset + 1) },
            uniquingKeysWith: { first, _ in first }
        )
        let searchResultIDs = isFiltering ? orderedVisibleSessionIDs : []
        let visibleRows = SidebarVisibleRows.rows(
            attention: snapshot.attention,
            pinned: snapshot.pinned,
            for: snapshot.entries,
            collapsedGroupIDs: collapsedGroupIDs,
            isFiltering: isFiltering,
            titles: displayedTitles
        )
        // Computed once per render and captured by the preference-change
        // closure below, which would otherwise rebuild this set on every
        // layout pass during a drag.
        let visibleGroupIDSet = Set(visibleGroupIDs)
        let dragGroupFrames = groupFrameCache.frames(
            stored: groupFrames,
            isDragActive: activeDragID != nil
        )
        let structuralAnimation: Animation? =
            reduceMotion || isFiltering
            ? nil
            : .easeOut(duration: 0.12)

        // Precompute group→index map once per render so SidebarGroupView's
        // currentGroupIndex parameter is O(1) instead of O(N) per ForEach
        // iteration (was O(N²) over the whole sidebar).
        //
        // `uniquingKeysWith:` (not `uniqueKeysWithValues:`) so a corrupted
        // snapshot with duplicate group IDs doesn't trap fatally at render
        // time — we keep the first occurrence (the one rendered first in
        // the sidebar) and ignore later collisions.
        let groupIndexLookup: [SessionGroup.ID: Int] = Dictionary(
            sessionStore.groups.enumerated().map { ($0.element.id, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )

        let entryByGroupID = Dictionary(snapshot.entries.map { ($0.group.id, $0) }, uniquingKeysWith: { first, _ in first })
        let workspaceLocation = Dictionary(
            snapshot.entries.flatMap { entry in
                entry.sessions.enumerated().map { ($0.element.session.id, (entry.group.id, $0.offset)) }
            }, uniquingKeysWith: { first, _ in first })

        let makeGroupView: @MainActor (SidebarGroupEntry) -> SidebarGroupView = { entry in
            SidebarGroupView(
                                group: entry.group,
                                entries: entry.sessions,
                                density: density,
                                tint: ProjectTint(
                    group: entry.group,
                                    index: entry.unfilteredIndex
                                ),
                                workspacesWithBackgroundedFloatingWork: workspacesWithBackgroundedFloatingWork,
                                promotedSessionID: promotedSessionID,
                                promotionPulseSessionID: promotionPulseSessionID,
                                // Force-expand groups while a filter is active so
                                // matched sessions don't hide under a collapsed
                                // header — phantom counts confuse search users.
                                isCollapsed: !isFiltering
                                    && collapsedGroupIDs.contains(entry.group.id),
                                isFiltering: isFiltering,
                                displayMode: displayMode,
                                duplicateDisambiguationBySessionID:
                                    duplicateDisambiguationBySessionID,
                                displayedTitles: displayedTitles,
                                allGroups: sessionStore.groups,
                                jumpIndexBySessionID: jumpIndexBySessionID,
                                selectedSessionID: sessionStore.selectedSessionID,
                                onToggle: {
                                    toggleGroup(entry.group.id)
                                },
                                onSelect: selectSession,
                                onNewSessionInGroup: {
                                    createSession {
                                        sessionStore.addSession(groupName: entry.group.name)
                                    }
                                },
                                onConnectViaSSH: onConnectViaSSH,
                                canMakeWorkspaceManaged: canMakeWorkspaceManaged,
                                onMakeWorkspaceManaged: onMakeWorkspaceManaged,
                                onNewSessionHere: { session in
                                    createSession {
                                        sessionStore.addSession(
                                            workingDirectory: session.workingDirectory,
                                            groupName: entry.group.name
                                        )
                                    }
                                },
                                onNewGroup: onNewWorkspaceGroup,
                                onRenameGroup: {
                                    onRenameWorkspaceGroup(entry.group)
                                },
                                onSetGroupColor: { color in
                                    sessionStore.setGroupColor(id: entry.group.id, color: color)
                                },
                                onCloseGroup: {
                                    onCloseWorkspaceGroup(entry.group)
                                },
                markSeenSessionIDs: markSeenSessionIDs,
                                onAcknowledge: { session in
                    sessionStore.markWorkspaceSeen(id: session.id)
                                },
                                onMoveSession: { sessionID, groupID, index in
                                    moveSession(
                                        sessionID,
                                        toGroupID: groupID,
                                        atIndex: index
                                    )
                                },
                                onMoveGroup: moveGroup(fromIndex:toIndex:),
                activeDragKind: activeDragKind ?? nativeDragKind,
                                activeDragID: activeDragID,
                                activeWorkspaceDragSourceID: activeWorkspaceDragSourceID,
                                activeWorkspaceDragSourceGroupID: activeWorkspaceDragSourceGroupID,
                                activeDragSourceIsPinned: activeWorkspaceDragSourceWasPinned,
                                onGroupDragStarted: beginGroupDrag,
                                onWorkspaceDragStarted: beginWorkspaceDrag,
                                onDragRefreshed: refreshSidebarDrag,
                                onDragEnded: clearSidebarDragState,
                                onDragExited: scheduleSidebarDragStateClear,
                                // Pass the raw Optional — SidebarGroupView gates
                                // Move Group actions on non-nil to prevent the
                                // wrong-row mutation that would otherwise result
                                // from a duplicate-ID snapshot (the `?? 0`
                                // fallback would route both occurrences' move
                                // actions to the FIRST occurrence's index).
                                currentGroupIndex: groupIndexLookup[entry.group.id],
                                totalGroupCount: sessionStore.groups.count,
                                onUncollapse: {
                                    collapsedGroupIDs.remove(entry.group.id)
                                },
                                onClose: {
                                    onCloseWorkspace(
                                        Self.workspaceActionSession($0, title: displayedTitles[$0.id])
                                    )
                                },
                                onClear: {
                                    onClearWorkspace(
                                        Self.workspaceActionSession($0, title: displayedTitles[$0.id])
                                    )
                                },
                                onRename: {
                                    onRenameWorkspace($0)
                                },
                                onSetEmoji: onSetWorkspaceEmoji,
                                onRemoveEmoji: onRemoveWorkspaceEmoji,
                                onToggleNotificationsMute: { session in
                                    sessionStore.setNotificationsMuted(
                                        id: session.id,
                                        muted: !session.notificationsMuted
                                    )
                                },
                                onTogglePin: { session in
                                    sessionStore.togglePin(sessionID: session.id)
                                },
                                focusedRowTarget: $focusedRowTarget,
                                focusedSearchSessionID: focusedSearchSessionID,
                                isKeyboardNavigating: $isKeyboardNavigating
                            )
        }

        // Bound the existing workspace tree's type before choosing a sidebar mode.
        let workspaceContent = AnyView(
            GeometryReader { scrollViewport in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: density.groupStackSpacing) {
                        if !snapshot.attention.isEmpty {
                            attentionSection(
                                attention: snapshot.attention,
                                markSeenSessionIDs: markSeenSessionIDs,
                                density: density,
                                isFiltering: isFiltering,
                                jumpIndexBySessionID: jumpIndexBySessionID,
                                duplicateDisambiguationBySessionID: duplicateDisambiguationBySessionID,
                                displayedTitles: displayedTitles
                            )
                        }

                        if !snapshot.pinned.isEmpty {
                            pinnedSection(
                                pinned: snapshot.pinned,
                                markSeenSessionIDs: markSeenSessionIDs,
                                density: density,
                                isFiltering: isFiltering,
                                jumpIndexBySessionID: jumpIndexBySessionID,
                                duplicateDisambiguationBySessionID: duplicateDisambiguationBySessionID,
                                displayedTitles: displayedTitles
                            )
                        }

                        if sessionStore.groups.isEmpty,
                            !isFiltering,
                            displayMode == .collapsed
                        {
                            CollapsedEmptySidebarAction(
                                onNewWorkspace: addWorkspaceInCurrentContext,
                                focusRequestID: emptyFocusRequestID
                            )
                        }

                        if !isFiltering, displayMode != .collapsed {
                            SidebarNativeOutlineView(
                                groups: sessionStore.groups.map { group in
                                    SidebarNativeOutlineView.Group(
                                        id: group.id,
                                        name: group.name,
                                        workspaces: (entryByGroupID[group.id]?.sessions ?? []).map {
                                            entry in
                                            SidebarNativeOutlineView.Workspace(
                                                id: entry.session.id,
                                                title: displayedTitles[entry.session.id] ?? entry.session.title,
                                                path: entry.session.workingDirectory
                                            )
                                        }
                                    )
                                },
                                collapsedIDs: collapsedGroupIDs,
                                selectedID: sessionStore.selectedSessionID,
                                select: { id in
                                    isKeyboardNavigating = false
                                    focusedRowTarget = nil
                                    if let session = sessionStore.groups.flatMap(\.sessions).first(where: { $0.id == id }) {
                                        selectSession(session)
                                    }
                                },
                                collapse: { id, collapsed in
                                    if collapsed { collapsedGroupIDs.insert(id) } else { collapsedGroupIDs.remove(id) }
                                },
                                moveWorkspace: { id, group, index in moveSession(id, toGroupID: group, atIndex: index) },
                                moveGroup: { id, index in moveGroup(id: id, preRemovalIndex: index) },
                                keyboardSelect: { id in
                                    focusKeyboardTarget(.session(id), viaKeyboardNavigation: true)
                                },
                                keyboardFocusedKey: nativeKeyboardFocusedKey,
                                incomingWorkspace: activeDragKind == .workspace && !activeWorkspaceDragSourceWasPinned
                                    ? activeWorkspaceDragSourceID.flatMap { id in
                                        activeDragID.map { WorkspaceDragItem(sessionID: id, dragID: $0) }
                                    } : nil,
                                dragActivityChanged: { kind in
                                    nativeDragKind = kind
                                    if kind != nil {
                                        onSidebarHover(true)
                                    } else if let inside = resampleSidebarPointer() {
                                        onSidebarHover(inside)
                                    }
                                },
                                activateGroup: { id in
                                    isKeyboardNavigating = false
                                    focusedRowTarget = .group(id)
                                },
                                createWorkspace: { id in
                                    if let entry = snapshot.entries.first(where: { $0.group.id == id }) {
                                        makeGroupView(entry).onNewSessionInGroup()
                                    }
                                },
                                rowSpacing: density.sessionStackSpacing,
                                content: { key in
                                    let entry: SidebarGroupEntry?
                                    switch key {
                                    case let .group(id), let .newWorkspace(id): entry = entryByGroupID[id]
                                    case let .workspace(id): entry = workspaceLocation[id].flatMap { entryByGroupID[$0.0] }
                                    }
                                    if let entry {
                                        var view = makeGroupView(entry)
                                        view.nativeRow = key
                                        if case let .workspace(id) = key { view.nativeWorkspaceOffset = workspaceLocation[id]?.1 }
                                        return AnyView(
                                            view
                                                .onMoveCommand { direction in
                                                    switch direction {
                                                    case .up: moveKeyboardFocus(offset: -1, visibleRows: visibleRows)
                                                    case .down: moveKeyboardFocus(offset: 1, visibleRows: visibleRows)
                                                    case .left:
                                                        if case let .group(id) = key { collapsedGroupIDs.insert(id) }
                                                    case .right:
                                                        if case let .group(id) = key { collapsedGroupIDs.remove(id) }
                                                    default: break
                                                    }
                                                }
                                                .onKeyPress(.home) {
                                                    focusKeyboardTarget(
                                                        SidebarVisibleRows.firstTarget(in: visibleRows), viaKeyboardNavigation: true)
                                                    return .handled
                                                }
                                                .onKeyPress(.end) {
                                                    focusKeyboardTarget(
                                                        SidebarVisibleRows.lastTarget(in: visibleRows), viaKeyboardNavigation: true)
                                                    return .handled
                                                }
                                                .onKeyPress(keys: [.return, .space], phases: .down) { press in
                                                    guard press.modifiers.subtracting(.capsLock).isEmpty else { return .ignored }
                                                    return activateNativeKeyboardRow(key)
                                                }
                                        )
                                    }
                                    return AnyView(EmptyView())
                                }
                            )
                        } else {
                            ForEach(snapshot.entries, id: \.group.id) { entry in
                                makeGroupView(entry)
                            .background(
                                GeometryReader { proxy in
                                    Color.clear
                                        .preference(
                                            key: SidebarGroupFramePreferenceKey.self,
                                            value: [
                                                entry.group.id: proxy.frame(in: .named(groupCoordinateSpaceName))
                                            ]
                                        )
                                }
                            )
                            // Group reorder drops are owned solely by the
                            // stack-level SidebarGroupReorderDropDelegate
                            // below. It is framed to the full viewport, so it
                            // already covers every group row during a group
                            // drag (the per-row workspace drop targets are
                            // disabled while dragging a group). A second
                            // per-section delegate here would be a redundant,
                            // separately-computed move owner — exactly the
                            // double-apply risk the review flagged.
                        }
                        }

                        if SidebarSearchModePolicy.showsNoMatches(
                            isFiltering: isFiltering,
                            hasVisibleResults: !snapshot.entries.isEmpty
                                || !snapshot.pinned.isEmpty
                                || !snapshot.attention.isEmpty,
                            displayMode: displayMode
                        ) {
                            EmptySidebarFilterView(
                                searchText: normalizedQuery,
                                onClear: clearFilters
                            )
                        }
                    }
                    .scrollTargetLayout()
                    .coordinateSpace(name: groupCoordinateSpaceName)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 12)
                    .frame(
                        maxWidth: .infinity,
                        minHeight: scrollViewport.size.height,
                        alignment: .topLeading
                    )
                    .contentShape(Rectangle())
                    .animation(structuralAnimation, value: visibleGroupIDs)
                    .onPreferenceChange(SidebarGroupFramePreferenceKey.self) { frames in
                        let visibleFrames = frames.filter { visibleGroupIDSet.contains($0.key) }
                        groupFrameCache.update(visibleFrames)
                        // Keep the reader live so SwiftUI can coalesce preference
                        // emission; only the @State write is drag-gated while idle.
                        guard activeDragID != nil else { return }
                        groupFrames = visibleFrames
                    }
                    .onChange(of: activeDragID) { _, dragID in
                        if dragID != nil {
                            groupFrames = groupFrameCache.frames(
                                stored: groupFrames,
                                isDragActive: true
                            )
                        }
                    }
                    .onChange(of: visibleGroupIDs) { _, groupIDs in
                        let visibleIDs = Set(groupIDs)
                        groupFrames = groupFrames.filter { visibleIDs.contains($0.key) }
                        // Clear the held drop index on ANY change to the group
                        // list, not only when it shrinks past the index. A
                        // same-count reorder leaves an in-range-but-stale index
                        // pointing between different groups; dropUpdated will
                        // recompute it on the next hover.
                        if groupDropIndex != nil {
                            setGroupDropIndex(nil)
                        }
                    }
                    .overlay(alignment: .topLeading) {
                        if activeDragKind == .group,
                            !isFiltering,
                            let groupDropIndex,
                            let y = SidebarInsertionResolver.insertionY(
                                forInsertionIndex: groupDropIndex,
                                orderedIDs: visibleGroupIDs,
                                frames: dragGroupFrames,
                                spacing: density.groupStackSpacing
                            )
                        {
                            let clampedY = groupDropIndex == 0 ? max(0, y) : y
                            SidebarGroupInsertionIndicator(tint: Color.aw.mauve)
                                .offset(y: clampedY - SidebarGroupInsertionIndicator.height / 2)
                                .allowsHitTesting(false)
                        }
                    }
                    .sidebarDrop(
                        enabled: activeDragKind == .group && !isFiltering,
                        delegate: SidebarGroupReorderDropDelegate(
                            groupIDs: visibleGroupIDs,
                            groupFrames: dragGroupFrames,
                            isFiltering: isFiltering,
                            activeDragKind: activeDragKind,
                            activeDragID: activeDragID,
                            activeGroupDragSourceID: activeGroupDragSourceID,
                            setInsertionIndex: setGroupDropIndex,
                            onMoveGroup: moveGroup,
                            onDragRefreshed: refreshSidebarDrag,
                            onDropEnded: clearSidebarDragState,
                            onDropExited: {
                                setGroupDropIndex(nil)
                                scheduleSidebarDragStateClear()
                            }
                        )
                    )
                }
                .scrollPosition(
                    id: Binding(
                        get: { focusedSearchSessionID },
                        set: { _ in }
                    ),
                    anchor: .center
                )
                .scrollClipDisabled(displayMode == .collapsed)
            }
            // Per-keystroke score-driven reorders inside an active filter would
            // otherwise animate matched rows sliding under the user's finger.
            // Suppress animations on snapshot changes only while filtering;
            // group add/remove (the other animation source) is rare and not
            // visually noisy in this scope.
            .transaction { transaction in
                if isFiltering {
                    transaction.disablesAnimations = true
                }
            }
        )

        let activityPanelVisible = (activityPanelOpen || agentPreviewOpen) && !isFiltering && displayMode != .collapsed
        let activityKey = SidebarActivityInvalidationKey(
                    groups: sessionStore.groups,
                    pinnedSessionIDs: sessionStore.pinnedSessionIDs,
                    selectedSessionID: sessionStore.selectedSessionID,
                    displayMode: displayMode,
                    reduceMotion: reduceMotion,
            activityPanelGeneration: activityPanelVisible
                        ? sessionStore.liveTitleGeneration : nil,
            activityPanelDisplayedTitles: activityPanelVisible ? displayedTitles : nil,
            activityPanelScrollTarget: activityPanelVisible ? activityPanelScrollTarget : nil,
            activityPanelUnansweredTurnPaneIDs: activityPanelVisible ? sessionStore.unansweredTurnPaneIDs : nil,
            actionableAgentPaneIDs: sessionStore.actionableAgentPaneIDs,
            activityPanelScrollRequestID: activityPanelVisible ? activityPanelScrollRequestID : nil,
            workspaceSearchActive: isFiltering,
            tintedHighContrast: activityPanelVisible && appSettingsStore.appearance.value.tintedHighContrast,
            collapsedAgentSections: collapsedAgentSections,
            agentPreviewOpen: agentPreviewOpen,
            workspacePreviewOpen: workspacePreviewOpen,
            activityPanelOpen: activityPanelOpen,
            collapsedPreviewAgentSections: collapsedPreviewAgentSections,
            footerAccent: footerAccent.accent,
            footerIncreasedContrast: footerContrast == .increased
        )
        let activitySection = SidebarActivitySection(
            sessionStore: sessionStore,
            invalidationKey: activityKey,
            searchText: $searchText,
            activityPanelOpen: $activityPanelOpen,
            activityPanelScrollTarget: $activityPanelScrollTarget,
            activityPanelScrollRequestID: $activityPanelScrollRequestID,
            collapsedAgentSections: $collapsedAgentSections,
            collapsedPreviewAgentSections: $collapsedPreviewAgentSections,
            agentPreviewOpen: $agentPreviewOpen,
            workspacePreviewOpen: $workspacePreviewOpen,
            onOpenQuickSettings: onOpenQuickSettings,
            onShowWelcomeTour: onShowWelcomeTour,
            onFocusPane: onFocusPane
        )
        .equatable()

        let sidebarContent = AnyView(
            VStack(spacing: 0) {
                searchHeader(
                        topMatchID: snapshot.topMatchID,
                        searchResultIDs: searchResultIDs,
                        displayedTitles: displayedTitles
                    )

                if isWorkspacesMode {
                    workspaceContent

                }

                UpdateAvailableIndicator(displayMode: displayMode)

                activitySection
        }
        )
        return
            sidebarContent
        .background(Color.aw.surface.sidebar)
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
        .onChange(of: sessionStore.liftedSessionIDs) { oldIDs, newIDs in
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
            .environment(ghosttyRuntime)
            .environment(sessionStore)
            .environment(\.sidebarWorkspaceRotorNamespace, workspaceRotorNamespace)
            .environment(\.isCommandKeyHeld, isCommandKeyHeld)
            .environment(\.isSidebarWorkspaceDragActive, activeDragKind == .workspace || nativeDragKind == .workspace)
            .modifier(CollapsedCommandKeyTracking(isCollapsed: displayMode == .collapsed, isHeld: $isCommandKeyHeld))
    }

    private var isWorkspacesMode: Bool {
        !activityPanelOpen || displayMode == .collapsed || !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Selection can land inside a collapsed group via more than notification
    /// clicks (⌘+number, prev/next workspace) — expanding here covers all of them
    /// from one place instead of each caller.
    private func revealInOriginGroup(_ sessionID: TerminalSession.ID?) {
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

    private func handleFocusRequest(_ requestID: UUID?, visibleRows: [SidebarVisibleRow]) {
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

    private func focusNewWorkspaceAfterEmptyTransition(_ wasEmpty: Bool, _ isEmpty: Bool) {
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
    private func searchHeader(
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
                    // Matches the 40pt collapsed workspace tile
                    // (SidebarSessionTile.swift) so the rail reads as one
                    // consistent column width, not a narrower control.
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.aw.text3)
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
                // Matches the search chip above and the workspace tiles below
                // (both AwRadius.panel) so the collapsed rail's three chip
                // types share one corner radius.
                cornerRadius: AwRadius.panel,
                // Matches the search button's resting box above it, rather
                // than blending into the sidebar — the two rail controls
                // should read as the same style.
                restFill: Color.aw.surface.elevated.opacity(0.6),
                otherGroups: sessionStore.groups.map { ($0.id, $0.name) },
                onNewWorkspace: addWorkspaceInCurrentContext,
                onNewWorkspaceInGroup: addWorkspace(inGroupID:),
                onNewWorkspaceGroup: onNewWorkspaceGroup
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
                    .foregroundStyle(Color.aw.text3)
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
                    .foregroundStyle(Color.aw.textFaint)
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
                    // Matches the search field's own fill (line 738) — a
                    // bordered pill, not blended into the sidebar — so the two
                    // chips on this row read as one family.
                    restFill: Color.aw.surface.elevated,
                    otherGroups: sessionStore.groups.map { ($0.id, $0.name) },
                    onNewWorkspace: addWorkspaceInCurrentContext,
                    onNewWorkspaceInGroup: addWorkspace(inGroupID:),
                    onNewWorkspaceGroup: onNewWorkspaceGroup,
                    primaryFocusRequestID: emptyFocusRequestID,
                    primaryFocusIsActive: sessionStore.groups.isEmpty
                )
                .equatable()
            } else {
                NewWorkspaceMenuButton(
                    size: AwSpacing.searchFieldHeight,
                    cornerRadius: 7,
                    restFill: Color.aw.surface.elevated,
                    otherGroups: sessionStore.groups.map { ($0.id, $0.name) },
                    onNewWorkspace: addWorkspaceInCurrentContext,
                    onNewWorkspaceInGroup: addWorkspace(inGroupID:),
                    onNewWorkspaceGroup: onNewWorkspaceGroup,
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

    /// Every sidebar path that creates a workspace goes through here, for the
    /// same reason `selectSession` is shared: so the INT-652 first-responder
    /// handoff can't drift between them (#285). The creating control still holds
    /// AppKit focus at this point, which would make the new surface's own
    /// mount-time reclaim decline.
    private func createSession(_ create: () -> Void) {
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

    private func addWorkspaceInCurrentContext() {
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

    private func addWorkspace(inGroupID groupID: SessionGroup.ID) {
        guard let target = sessionStore.groups.first(where: { $0.id == groupID }) else {
            return
        }
        createSession {
            sessionStore.addSession(groupName: target.name)
        }
    }

    private func moveKeyboardFocus(offset: Int, visibleRows: [SidebarVisibleRow]) {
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

    private var nativeKeyboardFocusedKey: SidebarNativeOutlineView.Key? {
        guard isKeyboardNavigating, let focusedRowTarget else { return nil }
        switch focusedRowTarget {
        case let .group(id): return .group(id)
        case let .session(id): return .workspace(id)
        }
    }

    private func activateNativeKeyboardRow(_ key: SidebarNativeOutlineView.Key) -> KeyPress.Result {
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

    private func focusKeyboardTarget(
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
    private func computedSnapshot(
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

    /// Kept as one recognizable projection call so search-haystack additions
    /// remain localized (including the agent-state token work in PR #116).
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

    /// The synthetic Needs Attention section. Extracted from `body` as a
    /// `@ViewBuilder` func (matching `pinnedSection`) so its callback closures
    /// don't push the already-large body expression past the type-checker's
    /// budget.
    @ViewBuilder
    private func attentionSection(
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
            onRename: {
                onRenameWorkspace($0)
            },
            onSetEmoji: onSetWorkspaceEmoji,
            onRemoveEmoji: onRemoveWorkspaceEmoji,
            markSeenSessionIDs: markSeenSessionIDs,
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
            },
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
    private func pinnedSection(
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
            onRename: {
                onRenameWorkspace($0)
            },
            onSetEmoji: onSetWorkspaceEmoji,
            onRemoveEmoji: onRemoveWorkspaceEmoji,
            markSeenSessionIDs: markSeenSessionIDs,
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
            },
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
    private func selectSession(_ session: TerminalSession) {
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
    private func sidebarTitle(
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

    private func toggleGroup(_ id: SessionGroup.ID) {
        if collapsedGroupIDs.contains(id) {
            collapsedGroupIDs.remove(id)
        } else {
            collapsedGroupIDs.insert(id)
        }
    }

    private func clearFilters() {
        searchText = ""
    }

    /// Workspace move funnel for both drag drops and keyboard a11y actions.
    /// Mutates the store, then announces the landing position for VoiceOver.
    private func moveSession(
        _ sessionID: TerminalSession.ID,
        toGroupID destinationGroupID: SessionGroup.ID,
        atIndex index: Int
    ) {
        var storedIndex = index
        if index != SessionStore.appendIndex {
            // Resolve from the live store: equatable tiles can retain their action closures.
            guard let group = sessionStore.groups.first(where: { $0.id == destinationGroupID }),
                let entry = computedSnapshot(query: "", isFiltering: false, titles: [:]).entries.first(where: {
                    $0.group.id == destinationGroupID
                }),
                let resolvedIndex = SidebarInsertionResolver.storedWorkspaceTargetIndex(
                    sourceID: sessionID, visibleTargetIndex: index,
                    visibleIDs: entry.sessions.map(\.session.id), storedIDs: group.sessions.map(\.id)
                )
            else { return }
            storedIndex = resolvedIndex
        }
        let previousOrder = sessionStore.groups.map { $0.sessions.map(\.id) }
        sessionStore.moveSession(
            id: sessionID,
            toGroupID: destinationGroupID,
            atIndex: storedIndex
        )
        if previousOrder != sessionStore.groups.map({ $0.sessions.map(\.id) }) {
            announceWorkspaceReorder(sessionID)
        }
    }

    /// Index-based group move (keyboard "Move Group Up/Down" a11y actions).
    /// The drag path uses `moveGroup(id:preRemovalIndex:)` instead.
    private func moveGroup(fromIndex: Int, toIndex: Int) {
        // Capture the moving group's id before the mutation so the landing
        // position can be announced afterward.
        let movedGroupID =
            sessionStore.groups.indices.contains(fromIndex)
            ? sessionStore.groups[fromIndex].id
            : nil
        sessionStore.moveGroup(from: fromIndex, to: toIndex)
        if let movedGroupID {
            announceGroupReorder(movedGroupID)
        }
    }

    private func moveGroup(id groupID: SessionGroup.ID, preRemovalIndex: Int) {
        guard let sourceIndex = sessionStore.groups.firstIndex(where: { $0.id == groupID }) else {
            return
        }
        let clampedPreRemovalIndex = max(0, min(preRemovalIndex, sessionStore.groups.count))
        let targetIndex = SidebarInsertionResolver.postRemovalTargetIndex(
            sourceIndex: sourceIndex,
            preRemovalIndex: clampedPreRemovalIndex
        )
        guard targetIndex != sourceIndex else {
            return
        }
        sessionStore.moveGroup(from: sourceIndex, to: targetIndex)
        announceGroupReorder(groupID)
    }

    /// VoiceOver announcement for a workspace landing at its new position.
    /// Reads the post-move position from the store so cross-group moves
    /// name the destination group too.
    private func announceWorkspaceReorder(
        _ sessionID: TerminalSession.ID
    ) {
        guard let announcement = Self.workspaceReorderAnnouncement(sessionID, in: sessionStore) else {
            return
        }
        accessibilityAnnouncer.announce(announcement)
    }

    /// Resolves after the structural mutation because moving a workspace
    /// synchronously refreshes its coarse box from current storage.
    static func workspaceReorderAnnouncement(
        _ sessionID: TerminalSession.ID,
        in sessionStore: SessionStore
    ) -> String? {
        guard
            let groupIndex = sessionStore.groups.firstIndex(where: {
                $0.sessions.contains(where: { $0.id == sessionID })
            }),
            let sessionIndex = sessionStore.groups[groupIndex].sessions
                .firstIndex(where: { $0.id == sessionID })
        else {
            return nil
        }
        let group = sessionStore.groups[groupIndex]
        let session = group.sessions[sessionIndex]
        let title = sessionStore.sidebarResolvedTitle(for: session.id) ?? session.displayTitle()
        return "Moved \(title) to position \(sessionIndex + 1) of \(group.sessions.count) in \(group.name)"
    }

    private func announceGroupReorder(_ groupID: SessionGroup.ID) {
        guard let index = sessionStore.groups.firstIndex(where: { $0.id == groupID }) else {
            return
        }
        let group = sessionStore.groups[index]
        accessibilityAnnouncer.announce(
            "Moved \(group.name) group to position \(index + 1) of \(sessionStore.groups.count)"
        )
    }

    /// Pinned-reorder funnel for both the drag drop and the tile's keyboard
    /// Move Up/Down actions (both route through `onMovePinned`). Mutates the
    /// store, then announces the landing position for VoiceOver — the pinned
    /// twin of `moveSession`, whose pinned path bypassed the announcer.
    private func movePinnedSession(
        fromIndex: Int,
        toIndex: Int,
        displayedTitles: [TerminalSession.ID: String]
    ) {
        let movedID =
            sessionStore.pinnedSessionIDs.indices.contains(fromIndex)
            ? sessionStore.pinnedSessionIDs[fromIndex]
            : nil
        sessionStore.movePinnedSession(fromIndex: fromIndex, toIndex: toIndex)
        guard let movedID,
            let landedIndex = sessionStore.pinnedSessionIDs.firstIndex(of: movedID),
            let session = sessionStore.session(id: movedID)
        else {
            return
        }
        accessibilityAnnouncer.announce(
            "Moved \(sidebarTitle(for: session, displayedTitles: displayedTitles)) to position \(landedIndex + 1) of \(sessionStore.pinnedSessionIDs.count) in Pinned"
        )
    }

    private func setGroupDropIndex(_ index: Int?) {
        if index != nil, activeDragID == nil {
            groupDropIndex = nil
            return
        }

        guard groupDropIndex != index else {
            return
        }

        groupDropIndex = index
    }

    private func beginGroupDrag(_ groupID: SessionGroup.ID) -> UUID {
        beginSidebarDrag(.group, groupID: groupID, workspaceID: nil)
    }

    private func beginWorkspaceDrag(_ workspaceID: TerminalSession.ID) -> UUID {
        let sourceGroupID = sessionStore.groups.first { group in
            group.sessions.contains { $0.id == workspaceID }
        }?.id
        // Freeze the source's pinned-ness now; a mid-drag ⌥⌘P must not change
        // which drop delegates accept this drag.
        activeWorkspaceDragSourceWasPinned = sessionStore.isPinned(workspaceID)
        return beginSidebarDrag(.workspace, groupID: sourceGroupID, workspaceID: workspaceID)
    }

    private func beginSidebarDrag(
        _ kind: SidebarDragKind,
        groupID: SessionGroup.ID?,
        workspaceID: TerminalSession.ID?
    ) -> UUID {
        let dragID = UUID()
        activeDragID = dragID
        activeDragKind = kind
        activeGroupDragSourceID = kind == .group ? groupID : nil
        activeWorkspaceDragSourceID = workspaceID
        activeWorkspaceDragSourceGroupID = kind == .workspace ? groupID : nil
        onSidebarHover(true)
        lastDragWatchdogRefresh = Date()
        scheduleSidebarDragStateClear(delay: SidebarDragStateTiming.activeTimeout)
        return dragID
    }

    private func refreshSidebarDrag(_ kind: SidebarDragKind) {
        guard activeDragID != nil else {
            return
        }
        if activeDragKind != kind {
            activeDragKind = kind
        }
        guard kind != .workspace else { return }
        let now = Date()
        let clearIsSoon =
            sidebarDragClearDeadline.map {
                $0.timeIntervalSince(now) <= SidebarDragStateTiming.watchdogRefreshInterval
            } ?? true
        guard
            clearIsSoon
                || now.timeIntervalSince(lastDragWatchdogRefresh) >= SidebarDragStateTiming.watchdogRefreshInterval
        else {
            return
        }
        lastDragWatchdogRefresh = now
        scheduleSidebarDragStateClear(delay: SidebarDragStateTiming.activeTimeout)
    }

    /// The single source of truth for "what cleared drag state looks like".
    /// Both the immediate clear and the scheduled clear funnel through this
    /// so a future field can't be added to one path and forgotten in the
    /// other (which would leave a half-cleared drag).
    private func resetActiveDragState() {
        let wasDragActive = activeDragID != nil
        activeDragID = nil
        activeDragKind = nil
        activeGroupDragSourceID = nil
        activeWorkspaceDragSourceID = nil
        activeWorkspaceDragSourceGroupID = nil
        activeWorkspaceDragSourceWasPinned = false
        lastDragWatchdogRefresh = .distantPast
        sidebarDragClearDeadline = nil
        groupDropIndex = nil
        guard
            let pointerInside = resampleSidebarPointer(),
            SidebarDragPointerPolicy.clearPublication(
                wasDragActive: wasDragActive,
                resampledPointerInside: pointerInside
            ) != nil
        else { return }
        onSidebarHover(pointerInside)
    }

    private func clearSidebarDragState() {
        dragClearScheduler.cancel()
        resetActiveDragState()
    }

    private func scheduleSidebarDragStateClear() {
        scheduleSidebarDragStateClear(delay: SidebarDragStateTiming.exitTimeout)
    }

    private func scheduleSidebarDragStateClear(delay: TimeInterval) {
        guard let delay = SidebarDragStateTiming.clearDelay(delay, for: activeDragKind) else {
            dragClearScheduler.cancel()
            sidebarDragClearDeadline = nil
            return
        }
        sidebarDragClearDeadline = Date().addingTimeInterval(delay)
        dragClearScheduler.schedule(after: delay) {
            resetActiveDragState()
        }
    }
}

private struct CollapsedEmptySidebarAction: View {
    let onNewWorkspace: () -> Void
    let focusRequestID: Int

    var body: some View {
        Button(action: onNewWorkspace) {
            Image(systemName: "plus")
                .font(.system(size: 12, weight: .bold))
                .frame(width: 40, height: 40)
                .foregroundStyle(Color.aw.textFaint)
                .background(
                    Color.aw.surface.elevated.opacity(0.55),
                    in: RoundedRectangle(cornerRadius: 7)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(
                            Color.aw.border2.opacity(0.75),
                            style: StrokeStyle(lineWidth: 0.75, dash: [3, 3])
                        )
                }
        }
        .buttonStyle(.plain)
        .focusable(false)
        .accessibilityHidden(true)
        .overlay {
            SidebarNewWorkspaceFocusTarget(
                focusRequestID: focusRequestID,
                focusIsActive: true,
                onActivate: onNewWorkspace
            )
            .frame(width: 40, height: 40)
            .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity)
        .help("New Workspace")
    }
}

struct SidebarActivityInvalidationKey: Equatable {
    let groups: [SessionGroup]
    let pinnedSessionIDs: [TerminalSession.ID]
    let selectedSessionID: TerminalSession.ID?
    let displayMode: SidebarWidthMode
    /// Snapshotted into the key because @Environment doesn't pierce the
    /// .equatable() gate (PR #428): the footer/roster thinking spinners read
    /// Reduce Motion via updateNSView, which only runs when this key changes.
    let reduceMotion: Bool
    /// Open-panel inputs join the equatable key only while visible. This keeps
    /// the closed footer title-insensitive while giving the panel the exact
    /// scored-title snapshot rendered by the outer sidebar body.
    let activityPanelGeneration: Int?
    let activityPanelDisplayedTitles: [TerminalSession.ID: String]?
    let activityPanelScrollTarget: AgentDisplayState?
    let activityPanelUnansweredTurnPaneIDs: Set<UUID>?
    let actionableAgentPaneIDs: [UUID]
    let activityPanelScrollRequestID: UUID?
    let workspaceSearchActive: Bool
    let tintedHighContrast: Bool
    let collapsedAgentSections: Set<AgentActivityRoster.Section>
    let activityPanelOpen: Bool
    let agentPreviewOpen: Bool
    let workspacePreviewOpen: Bool
    let collapsedPreviewAgentSections: Set<AgentActivityRoster.Section>
    let footerAccent: AwAccent
    let footerIncreasedContrast: Bool

    init(
        groups: [SessionGroup],
        pinnedSessionIDs: [TerminalSession.ID],
        selectedSessionID: TerminalSession.ID?,
        displayMode: SidebarWidthMode,
        reduceMotion: Bool,
        activityPanelGeneration: Int? = nil,
        activityPanelDisplayedTitles: [TerminalSession.ID: String]? = nil,
        activityPanelScrollTarget: AgentDisplayState? = nil,
        activityPanelUnansweredTurnPaneIDs: Set<UUID>? = nil,
        actionableAgentPaneIDs: [UUID] = [],
        activityPanelScrollRequestID: UUID? = nil,
        workspaceSearchActive: Bool = false,
        tintedHighContrast: Bool = false,
        collapsedAgentSections: Set<AgentActivityRoster.Section> = [],
        agentPreviewOpen: Bool = false,
        workspacePreviewOpen: Bool = false,
        activityPanelOpen: Bool = false,
        collapsedPreviewAgentSections: Set<AgentActivityRoster.Section> = [],
        footerAccent: AwAccent = .peach,
        footerIncreasedContrast: Bool = false
    ) {
        self.groups = groups
        self.pinnedSessionIDs = pinnedSessionIDs
        self.selectedSessionID = selectedSessionID
        self.displayMode = displayMode
        self.reduceMotion = reduceMotion
        self.activityPanelGeneration = activityPanelGeneration
        self.activityPanelDisplayedTitles = activityPanelDisplayedTitles
        self.activityPanelScrollTarget = activityPanelScrollTarget
        self.activityPanelUnansweredTurnPaneIDs = activityPanelUnansweredTurnPaneIDs
        self.actionableAgentPaneIDs = actionableAgentPaneIDs
        self.activityPanelScrollRequestID = activityPanelScrollRequestID
        self.workspaceSearchActive = workspaceSearchActive
        self.tintedHighContrast = tintedHighContrast
        self.collapsedAgentSections = collapsedAgentSections
        self.activityPanelOpen = activityPanelOpen
        self.agentPreviewOpen = agentPreviewOpen
        self.workspacePreviewOpen = workspacePreviewOpen
        self.collapsedPreviewAgentSections = collapsedPreviewAgentSections
        self.footerAccent = footerAccent
        self.footerIncreasedContrast = footerIncreasedContrast
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        let comparePaneTitles = lhs.activityPanelDisplayedTitles != nil || rhs.activityPanelDisplayedTitles != nil
        guard (!comparePaneTitles || lhs.groups.map(\.name) == rhs.groups.map(\.name)),
            (!comparePaneTitles
                || lhs.groups.enumerated().map { $0.element.resolvedColor(at: $0.offset) }
                    == rhs.groups.enumerated().map { $0.element.resolvedColor(at: $0.offset) }),
            lhs.pinnedSessionIDs == rhs.pinnedSessionIDs,
            lhs.selectedSessionID == rhs.selectedSessionID,
            lhs.displayMode == rhs.displayMode,
            lhs.reduceMotion == rhs.reduceMotion,
            lhs.activityPanelGeneration == rhs.activityPanelGeneration,
            lhs.activityPanelDisplayedTitles == rhs.activityPanelDisplayedTitles,
            lhs.activityPanelScrollTarget == rhs.activityPanelScrollTarget,
            lhs.activityPanelUnansweredTurnPaneIDs == rhs.activityPanelUnansweredTurnPaneIDs,
            lhs.actionableAgentPaneIDs == rhs.actionableAgentPaneIDs,
            lhs.activityPanelScrollRequestID == rhs.activityPanelScrollRequestID,
            lhs.workspaceSearchActive == rhs.workspaceSearchActive,
            lhs.tintedHighContrast == rhs.tintedHighContrast,
            lhs.collapsedAgentSections == rhs.collapsedAgentSections,
            lhs.activityPanelOpen == rhs.activityPanelOpen,
            lhs.agentPreviewOpen == rhs.agentPreviewOpen,
            lhs.workspacePreviewOpen == rhs.workspacePreviewOpen,
            lhs.collapsedPreviewAgentSections == rhs.collapsedPreviewAgentSections,
            lhs.footerAccent == rhs.footerAccent,
            lhs.footerIncreasedContrast == rhs.footerIncreasedContrast,
            lhs.groups.count == rhs.groups.count
        else { return false }

        for groupIndex in lhs.groups.indices {
            let lhsSessions = lhs.groups[groupIndex].sessions
            let rhsSessions = rhs.groups[groupIndex].sessions
            guard lhsSessions.count == rhsSessions.count else { return false }

            for sessionIndex in lhsSessions.indices {
                let lhsSession = lhsSessions[sessionIndex]
                let rhsSession = rhsSessions[sessionIndex]
                guard lhsSession.id == rhsSession.id,
                    (!comparePaneTitles || lhsSession.title == rhsSession.title),
                    lhsSession.activePaneID == rhsSession.activePaneID,
                    activityLayoutsEqual(
                        lhsSession.layout,
                        rhsSession.layout,
                        comparePaneTitles: comparePaneTitles
                    )
                else { return false }
            }
        }
        return true
    }

    private static func activityLayoutsEqual(
        _ lhs: TerminalPaneLayout,
        _ rhs: TerminalPaneLayout,
        comparePaneTitles: Bool
    ) -> Bool {
        switch (lhs, rhs) {
        case let (.pane(lhsPane), .pane(rhsPane)):
            lhsPane.id == rhsPane.id
                && (!comparePaneTitles || lhsPane.title == rhsPane.title)
                && lhsPane.agentKind == rhsPane.agentKind
                && lhsPane.effectiveChromeState == rhsPane.effectiveChromeState
                && (!comparePaneTitles
                    || (lhsPane.agentExecutionState == rhsPane.agentExecutionState
                        && lhsPane.attentionReason == rhsPane.attentionReason
                        && lhsPane.unreadNotificationCount == rhsPane.unreadNotificationCount))
                && lhsPane.workingDirectory == rhsPane.workingDirectory
                && lhsPane.remotePresentationHost == rhsPane.remotePresentationHost
        case let (.split(lhsSplit), .split(rhsSplit)):
            activityLayoutsEqual(
                lhsSplit.first,
                rhsSplit.first,
                comparePaneTitles: comparePaneTitles
            )
                && activityLayoutsEqual(
                    lhsSplit.second,
                    rhsSplit.second,
                    comparePaneTitles: comparePaneTitles
                )
        case (.documentGroup, .documentGroup):
            true
        default:
            false
        }
    }
}

/// Owns the filter-independent roster UI behind an explicit session-tree
/// invalidation boundary. Parent search-state changes compare equal here, so
/// typing can rebuild the search/pinned projection without folding every pane.
private struct SidebarActivitySection: View, Equatable {
    let sessionStore: SessionStore
    let invalidationKey: SidebarActivityInvalidationKey
    @Binding var searchText: String
    @Binding var activityPanelOpen: Bool
    @Binding var activityPanelScrollTarget: AgentDisplayState?
    @Binding var activityPanelScrollRequestID: UUID
    @Binding var collapsedAgentSections: Set<AgentActivityRoster.Section>
    @Binding var collapsedPreviewAgentSections: Set<AgentActivityRoster.Section>
    @Binding var agentPreviewOpen: Bool
    @Binding var workspacePreviewOpen: Bool
    @State private var footerFocusRequestID = UUID()
    @State private var footerFocusSwitch = false
    let onOpenQuickSettings: () -> Void
    let onShowWelcomeTour: () -> Void
    let onFocusPane: (TerminalSession.ID, UUID) -> Void

    // The equatable gate freezes the previous view value — closures included —
    // whenever the key compares equal. These callbacks must stay capture-stable
    // (stores and actions only); any reactive input a closure closes over must
    // move into `invalidationKey`, or it will route through a stale capture
    // (same failure class as @Environment not piercing .equatable(), PR #428).
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.invalidationKey == rhs.invalidationKey
    }

    var body: some View {
        let sessions = invalidationKey.groups.flatMap(\.sessions)
        // Pane-grain agent roster replaces the old session-grain state walk: it
        // folds every agent pane once, only when the session-tree key changes.
        let roster = AgentActivityRoster.build(
            sessions: sessions, unansweredTurnPaneIDs: invalidationKey.activityPanelUnansweredTurnPaneIDs ?? [])
        // Chip counts stay in the design-system state space the footer renders.
        var counts: [AwState: Int] = [:]
        for (state, count) in roster.counts {
            counts[state == .error ? .needs : state.awState, default: 0] += count
        }
        return VStack(spacing: 0) {
            if activityPanelOpen, !invalidationKey.workspaceSearchActive, invalidationKey.displayMode != .collapsed {
                agentPanel(sessions: sessions, roster: roster, collapsedSections: $collapsedAgentSections)
            }

            if !invalidationKey.workspaceSearchActive, invalidationKey.displayMode != .collapsed,
                activityPanelOpen ? workspacePreviewOpen : agentPreviewOpen
            {
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        Text(
                            activityPanelOpen
                                ? String(localized: "Workspace preview", comment: "Reciprocal sidebar preview")
                                : String(localized: "Agent preview", comment: "Reciprocal sidebar preview")
                        )
                        .fontWeight(.semibold)
                        Spacer(minLength: 0)
                        Button(String(localized: "Expand", comment: "Open the preview collection as the full sidebar")) {
                            expandPreview()
                        }
                        .focusable()
                        .onKeyPress(keys: [.space, .return], phases: .down) { press in
                            guard press.modifiers.subtracting(.capsLock).isEmpty else { return .ignored }
                            expandPreview()
                            return .handled
                        }
                        .accessibilityLabel(
                            activityPanelOpen
                                ? String(localized: "Expand workspace preview", comment: "Open the workspace preview as the full sidebar")
                                : String(localized: "Expand agent preview", comment: "Open the agent preview as the full sidebar"))
                        Button(String(localized: "Hide", comment: "Hide the sidebar preview")) {
                            hidePreview()
                        }
                        .focusable()
                        .onKeyPress(keys: [.space, .return], phases: .down) { press in
                            guard press.modifiers.subtracting(.capsLock).isEmpty else { return .ignored }
                            hidePreview()
                            return .handled
                        }
                    }
                    .buttonStyle(.plain)
                    .awFont(AwFont.Mono.meta)
                    .foregroundStyle(Color.aw.railText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    if activityPanelOpen {
                        SidebarWorkspacePreview(
                            groups: invalidationKey.groups,
                            selectedSessionID: invalidationKey.selectedSessionID,
                            onSelectPane: onFocusPane)
                    } else {
                        agentPanel(sessions: sessions, roster: roster, collapsedSections: $collapsedPreviewAgentSections)
                    }
                }
                .frame(height: 240)
                .overlay(alignment: .top) { Divider() }
            }

            SidebarStatusFooter(
                counts: counts,
                total: roster.total,
                displayMode: invalidationKey.displayMode,
                onOpenQuickSettings: onOpenQuickSettings,
                onShowWelcomeTour: onShowWelcomeTour,
                onSelectNextMatchingState: { focusNextAgentPane(matching: $0, in: roster) },
                onToggleActivityPanel: { state in
                    // Chips open/retarget; the separate swap control switches modes.
                    // Keep the chips' "Show…" tooltips truthful.
                    if activityPanelOpen, state == nil {
                        setActivityPanel(open: false)
                    } else {
                        setActivityPanel(open: true, scrollTarget: state)
                    }
                },
                activityPanelOpen: activityPanelOpen,
                previewOpen: activityPanelOpen ? workspacePreviewOpen : agentPreviewOpen,
                previewAvailable: !invalidationKey.workspaceSearchActive,
                onTogglePreview: togglePreview,
                focusRequestID: footerFocusRequestID,
                focusSwitch: footerFocusSwitch,
                accent: invalidationKey.footerAccent,
                increasedContrast: invalidationKey.footerIncreasedContrast
            )
        }
        .onChange(of: invalidationKey.displayMode) { _, mode in
            WindowOrderDiagnostics.logRoster(
                event: "sidebar-display-mode-changed",
                open: activityPanelOpen,
                displayMode: mode
            )
            // The panel is expanded-mode only; collapsing while it's open would
            // strand the open state + its announcement. Close it so both stay
            // coherent with what's on screen.
            if mode == .collapsed, activityPanelOpen {
                setActivityPanel(open: false)
            }
        }
        .onAppear {
            WindowOrderDiagnostics.logRoster(
                event: "roster-appeared",
                open: activityPanelOpen,
                displayMode: invalidationKey.displayMode
            )
        }
    }

    private func expandPreview() {
        setActivityPanel(open: !activityPanelOpen)
        focusFooter(sidebar: true)
    }

    private func hidePreview() {
        togglePreview()
        focusFooter(sidebar: false)
    }

    private func togglePreview() {
        if activityPanelOpen { workspacePreviewOpen.toggle() } else { agentPreviewOpen.toggle() }
    }

    private func focusFooter(sidebar: Bool) {
        // The removed preview must relinquish its responder before the footer takes it.
        DispatchQueue.main.async {
            footerFocusSwitch = sidebar
            footerFocusRequestID = UUID()
        }
    }

    private func agentPanel(
        sessions: [TerminalSession], roster: AgentActivityRoster,
        collapsedSections: Binding<Set<AgentActivityRoster.Section>>
    ) -> some View {
        SidebarActivityPanelTitleScope(
            sessionStore: sessionStore,
            sessions: sessions,
            roster: roster,
            groupNamesBySessionID: Dictionary(
                invalidationKey.groups.flatMap { group in group.sessions.map { ($0.id, group.name) } },
                uniquingKeysWith: { first, _ in first }),
            groupAccentsBySessionID: Dictionary(
                invalidationKey.groups.enumerated().flatMap { index, group in
                    group.sessions.map { ($0.id, ProjectTint(group: group, index: index).accent) }
                }, uniquingKeysWith: { first, _ in first }),
            orderedPaneIDs: invalidationKey.actionableAgentPaneIDs,
            selectedPaneID: sessions.first(where: { $0.id == invalidationKey.selectedSessionID })?.activePaneID,
            resolvedTitles: invalidationKey.activityPanelDisplayedTitles ?? [:],
            scrollTarget: activityPanelScrollTarget,
            scrollRequestID: activityPanelScrollRequestID,
            tintedHighContrast: invalidationKey.tintedHighContrast,
            collapsedSections: collapsedSections,
            compact: !activityPanelOpen,
            onSelect: selectActivityRow
        )
    }

    private func selectActivityRow(_ row: AgentActivityRoster.Row) {
        onFocusPane(row.sessionID, row.paneID)
    }

    /// Collapsed-rail chip jump: cycle pane-grain through the matching rows,
    /// landing on the pane after the currently-active one.
    private func focusNextAgentPane(matching state: AwState, in roster: AgentActivityRoster) {
        let rows = roster.orderedRows(orderedPaneIDs: sessionStore.actionableAgentPaneIDs).filter {
            state == .needs ? $0.section == .needsYou : $0.state.awState == state
        }
        guard !rows.isEmpty else {
            return
        }
        let activePaneID = invalidationKey.selectedSessionID.flatMap { selectedID in
            invalidationKey.groups
                .lazy
                .flatMap(\.sessions)
                .first { $0.id == selectedID }?
                .activePaneID
        }
        let startIndex =
            activePaneID.flatMap { id in
                rows.firstIndex { $0.paneID == id }
            } ?? -1
        let next = rows[(startIndex + 1) % rows.count]
        onFocusPane(next.sessionID, next.paneID)
    }

    /// Single writer for the roster panel's open state so the a11y announcement
    /// can't be missed by one path.
    private func setActivityPanel(open: Bool, scrollTarget: AgentDisplayState? = nil) {
        activityPanelScrollTarget = scrollTarget
        if open {
            searchText = ""
            if let scrollTarget {
                let roster = AgentActivityRoster.build(sessions: sessionStore.groups.flatMap(\.sessions))
                if let target = roster.orderedRows(orderedPaneIDs: sessionStore.actionableAgentPaneIDs).first(where: {
                    scrollTarget == .needsAttention ? $0.section == .needsYou : $0.state == scrollTarget
                }) {
                    collapsedAgentSections.remove(target.section)
                }
            }
            activityPanelScrollRequestID = UUID()
        }
        guard open != activityPanelOpen else {
            return
        }
        activityPanelOpen = open
        WindowOrderDiagnostics.logRoster(
            event: "roster-open-state-changed",
            open: open,
            displayMode: invalidationKey.displayMode
        )
        TerminalAccessibilityAnnouncer.announce(
            open
                ? String(
                    localized: "Agents sidebar opened",
                    comment: "VoiceOver announcement when the sidebar agent activity panel expands.")
                : String(
                    localized: "Workspaces sidebar opened",
                    comment: "VoiceOver announcement when the sidebar agent activity panel collapses.")
        )
    }

}

/// Reads live titles outside `SidebarActivitySection`'s `.equatable()` body.
/// The scope exists only while the panel is open, so title ticks update visible
/// rows without reopening the closed footer's roster boundary.
private struct SidebarActivityPanelTitleScope: View {
    let sessionStore: SessionStore
    let sessions: [TerminalSession]
    let roster: AgentActivityRoster
    let groupNamesBySessionID: [TerminalSession.ID: String]
    let groupAccentsBySessionID: [TerminalSession.ID: AwTintAccent]
    let orderedPaneIDs: [UUID]
    let selectedPaneID: UUID?
    let resolvedTitles: [TerminalSession.ID: String]
    let scrollTarget: AgentDisplayState?
    let scrollRequestID: UUID
    let tintedHighContrast: Bool
    @Binding var collapsedSections: Set<AgentActivityRoster.Section>
    let compact: Bool
    let onSelect: (AgentActivityRoster.Row) -> Void

    var body: some View {
        let sessionsByID = Dictionary(
            sessions.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        AgentActivityPanel(
            items: roster.orderedRows(orderedPaneIDs: orderedPaneIDs).map {
                panelItem(
                    for: $0, sessionsByID: sessionsByID, resolvedTitles: resolvedTitles, groupName: groupNamesBySessionID[$0.sessionID])
            },
            scrollTarget: scrollTarget,
            scrollRequestID: scrollRequestID,
            livePaneIDs: Set(sessions.flatMap { $0.layout.paneIDs }),
            selectedPaneID: selectedPaneID,
            collapsedSections: $collapsedSections,
            tintedHighContrast: tintedHighContrast,
            tintAccentsByPaneID: Dictionary(
                sessions.flatMap { session in
                    session.layout.paneIDs.map { ($0, groupAccentsBySessionID[session.id] ?? .mauve) }
                }, uniquingKeysWith: { first, _ in first }),
            onSelect: onSelect,
            onMarkSeen: { sessionStore.markPaneSeen(sessionID: $0.sessionID, paneID: $0.paneID) },
            onDismissReminder: { sessionStore.dismissAgentAttentionReminder(paneID: $0.paneID) },
            compact: compact
        )
    }

    private func panelItem(
        for row: AgentActivityRoster.Row,
        sessionsByID: [TerminalSession.ID: TerminalSession],
        resolvedTitles: [TerminalSession.ID: String],
        groupName: String?
    ) -> AgentActivityPanelItem {
        let session = sessionsByID[row.sessionID]
        // Resolve the row's pane, not the active-pane location projection.
        let pane = session?.layout.pane(id: row.paneID)
        let location: SidebarSessionLocation? = pane.map { pane in
            if let host = pane.remotePresentationHost {
                return .remote(host: host)
            }
            return .local(pane.workingDirectory)
        }
        let title: String
        if let pane, session?.layout.hasMultiplePanes == true {
            let coarseTitle =
                sessionStore.liveTitleBox(for: row.sessionID)
                .coarsePaneTitles[row.paneID] ?? pane.title
            title = PaneTitleBarView.displayTitle(
                title: coarseTitle,
                workingDirectory: pane.workingDirectory
            )
        } else {
            title = resolvedTitles[row.sessionID] ?? session?.title ?? ""
        }
        let workspaceTitle = resolvedTitles[row.sessionID] ?? session?.title
        return AgentActivityPanelItem(
            row: row,
            title: title,
            locationText: location?.displayText ?? "",
            groupText: groupName ?? "",
            workspaceText: workspaceTitle == title || workspaceTitle == groupName ? "" : workspaceTitle ?? "",
            remoteHost: pane?.remotePresentationHost
        )
    }
}

enum SidebarDragStateTiming {
    // SwiftUI exposes no reliable drag-cancel callback for legacy .onDrag.
    // The active timeout exists ONLY to recover state if a drag is lost
    // (cancelled with no exit callback). It is refreshed on `dropUpdated`,
    // which fires on cursor motion — so a legitimate drag held stationary
    // over a target does NOT refresh it. Keep the window long enough that a
    // motionless-but-live drag can't outlast it; a stationary cursor is not
    // evidence of a lost drag, so erring large here is harmless.
    static let activeTimeout: TimeInterval = 120
    static let exitTimeout: TimeInterval = 0.18

    static func clearDelay(_ requestedDelay: TimeInterval, for kind: SidebarDragKind?) -> TimeInterval? {
        // Only the native end callback can distinguish a live workspace drag from a cancelled one.
        kind == .workspace ? nil : requestedDelay
    }

    static let watchdogRefreshInterval: TimeInterval = 0.75
}

@MainActor
private final class SidebarDragClearScheduler {
    private var pendingTask: Task<Void, Never>?

    /// Schedules `action` to run on the main actor after `delay`, cancelling
    /// any prior pending clear. A `Task { @MainActor }` carries the isolation
    /// by construction — the action mutates SwiftUI `@State`, so proving it
    /// runs on the main actor (rather than relying on `DispatchQueue.main`
    /// being the same actor by convention) matters under Swift 6 strict
    /// concurrency. `Task.isCancelled` replaces the hand-rolled UUID nonce.
    func schedule(after delay: TimeInterval, action: @MainActor @escaping () -> Void) {
        pendingTask?.cancel()
        pendingTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else {
                return
            }
            action()
        }
    }

    func cancel() {
        pendingTask?.cancel()
        pendingTask = nil
    }
}

/// Posts sidebar VoiceOver feedback for user-initiated navigation and reorder
/// actions. Debouncing a burst announces only the latest result. A no-op when
/// VoiceOver isn't running (no assistive client receives
/// `.announcementRequested`).
@MainActor
private final class SidebarAccessibilityAnnouncer {
    private var pendingTask: Task<Void, Never>?

    func announce(_ message: String) {
        pendingTask?.cancel()
        pendingTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else {
                return
            }
            NSAccessibility.post(
                element: NSApplication.shared,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: message,
                    .priority: NSAccessibilityPriorityLevel.high.rawValue,
                ]
            )
        }
    }
}
