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
    @State var nativeDragKind: SidebarDragKind?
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
    @State var hasAppliedDefaultSidebar = false
    @State var collapsedAgentSections = Set<AgentActivityRoster.Section>()
    @State var collapsedPreviewAgentSections = Set<AgentActivityRoster.Section>()
    @Environment(\.awAccent) var footerAccent
    @Environment(\.colorSchemeContrast) private var footerContrast
    @State var agentPreviewOpen = false
    @State var workspacePreviewOpen = false
    @State var sessionPendingRevealInWorkspaces: TerminalSession.ID?
    @State var activityPanelScrollRequestID = UUID()
    @State var activityPanelScrollTarget: AgentDisplayState?
    @State var lastDragWatchdogRefresh = Date.distantPast
    @State var sidebarDragClearDeadline: Date?
    @State var groupFrames: [SessionGroup.ID: CGRect] = [:]
    @State var groupFrameCache = SidebarDragFrameCache<SessionGroup.ID>()
    @State var groupDropIndex: Int?
    @State var isSearchFocused = false
    @State var focusedSearchSessionID: TerminalSession.ID?
    @Namespace var workspaceRotorNamespace
    @FocusState var focusedRowTarget: SidebarVisibleRowTarget?
    @State var emptyFocusRequestID = 0
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.undoManager) var undoManager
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
    let groupCoordinateSpaceName = "sidebar-groups"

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
        let workspaceContent = WorkspaceList(
            sidebar: self, snapshot: snapshot, normalizedQuery: normalizedQuery, isFiltering: isFiltering,
            density: density, visibleRows: visibleRows, displayedTitles: displayedTitles,
            jumpIndexBySessionID: jumpIndexBySessionID, markSeenSessionIDs: markSeenSessionIDs,
            duplicateDisambiguationBySessionID: duplicateDisambiguationBySessionID
        ).content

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
        let navigable = keyboardNavigation(sidebarContent, rotorEntries: rotorEntries, visibleRows: visibleRows)
        let searchable = observeSearch(navigable, isFiltering: isFiltering, searchResultIDs: searchResultIDs)
        let configured = observePreferences(searchable)
        return observeSelection(configured, displayedTitles: displayedTitles, visibleRows: visibleRows)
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
