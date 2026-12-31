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
    let onOpenAgentSettings: () -> Void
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

    @State var searchText = ""
    @State var collapsedGroupIDs = Set<SessionGroup.ID>()
    @State var activeDragKind: SidebarDragKind?
    @State private var nativeDragKind: SidebarDragKind?
    @State var activeDragID: UUID?
    @State var activeGroupDragSourceID: SessionGroup.ID?
    @State var activeWorkspaceDragSourceID: TerminalSession.ID?
    @State var activeWorkspaceDragSourceGroupID: SessionGroup.ID?
    /// Whether the active workspace drag started from a pinned tile. Frozen at
    /// drag start (not read live from the store) so a mid-drag ⌥⌘P pin/unpin
    /// can't flip which delegate family accepts the drop. Group drop targets
    /// reject when true and the pinned-section delegate accepts only when
    /// true — cross-boundary pin/unpin drags are out of scope for v1.
    @State var activeWorkspaceDragSourceWasPinned = false
    @State var dragClearScheduler = SidebarDragClearScheduler()
    @State var accessibilityAnnouncer = SidebarAccessibilityAnnouncer()
    @State var activityPanelOpen = false
    @State private var hasAppliedDefaultSidebar = false
    @State var collapsedAgentSections = Set<AgentActivityRoster.Section>()
    @State var collapsedPreviewAgentSections = Set<AgentActivityRoster.Section>()
    @Environment(\.awAccent) var footerAccent
    @Environment(\.colorSchemeContrast) private var footerContrast
    @State var agentPreviewOpen = false
    @State var workspacePreviewOpen = false
    @State private var sessionPendingRevealInWorkspaces: TerminalSession.ID?
    @State var activityPanelScrollRequestID = UUID()
    @State var activityPanelScrollTarget: AgentDisplayState?
    @State var lastDragWatchdogRefresh = Date.distantPast
    @State var sidebarDragClearDeadline: Date?
    @State private var groupFrames: [SessionGroup.ID: CGRect] = [:]
    @State private var groupFrameCache = SidebarDragFrameCache<SessionGroup.ID>()
    @State var groupDropIndex: Int?
    @State var isSearchFocused = false
    @State var focusedSearchSessionID: TerminalSession.ID?
    @Namespace private var workspaceRotorNamespace
    @FocusState var focusedRowTarget: SidebarVisibleRowTarget?
    @State var emptyFocusRequestID = 0
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.undoManager) private var undoManager
    @Environment(AppSettingsStore.self) var appSettingsStore
    @State private var isCommandKeyHeld = false
    // Focus-visible: the accent `awFocusRing` should only show while the user is
    // actually navigating by keyboard, not on the mouse-selected row. (The blue
    // macOS *system* ring is suppressed entirely via `.focusEffectDisabled()`.)
    // Set true only on explicit keyboard navigation — `focusKeyboardTarget(
    // viaKeyboardNavigation: true)` — never on programmatic default/auto-focus,
    // and cleared on any pointer interaction (tap/hover). Mouse users still see
    // the selected row via its tinted border.
    @State var isKeyboardNavigating = false
    private let groupCoordinateSpaceName = "sidebar-groups"

    /// Rendered layout mode. Derived from the live width so it switches as a drag
    /// crosses width bands. Computed (not a stored param) so every use reads the
    /// live width reactively and re-renders only this pane (INT-535).
    var displayMode: SidebarWidthMode {
        SidebarWidthPolicy.mode(for: sidebarLiveWidth.value)
    }

}

extension SidebarView {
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
        // Share the trimmed query so whitespace alone cannot expand
        // collapsed groups while the snapshot still shows unfiltered rows.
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
        // shares with its still-in-group twin.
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
                            let originY = SidebarInsertionResolver.insertionY(
                                forInsertionIndex: groupDropIndex,
                                orderedIDs: visibleGroupIDs,
                                frames: dragGroupFrames,
                                spacing: density.groupStackSpacing
                            )
                        {
                            let clampedY = groupDropIndex == 0 ? max(0, originY) : originY
                            SidebarGroupInsertionIndicator(tint: Color.aw.mauve)
                                .offset(y: clampedY - SidebarGroupInsertionIndicator.height / 2)
                                .allowsHitTesting(false)
                        }
                    }
                    .sidebarDrop(
                        // The stack owns group reordering across the viewport.
                        // A second delegate on each section could apply the move twice.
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
            onOpenAgentSettings: onOpenAgentSettings,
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

    var isWorkspacesMode: Bool {
        !activityPanelOpen || displayMode == .collapsed || !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
