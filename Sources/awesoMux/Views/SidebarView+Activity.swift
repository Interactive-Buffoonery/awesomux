import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import DesignSystem
import Foundation
import SwiftUI
import UniformTypeIdentifiers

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
        guard !comparePaneTitles || lhs.groups.map(\.name) == rhs.groups.map(\.name),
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
                    !comparePaneTitles || lhsSession.title == rhsSession.title,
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
            activityPanesEqual(lhsPane, rhsPane, comparePaneTitles: comparePaneTitles)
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
        case let (.documentGroup(left), .documentGroup(right)):
            left.selectedTabID == right.selectedTabID
                && left.companion?.tabID == right.companion?.tabID
                && left.companion?.anchorPaneID == right.companion?.anchorPaneID
                && left.entries.elementsEqual(right.entries) { first, second in
                    switch (first, second) {
                    case let (.document(first), .document(second)):
                        first.id == second.id && first.pullRequestIdentity == second.pullRequestIdentity
                            && first.associatedTerminalPaneID == second.associatedTerminalPaneID
                    case let (.terminal(first), .terminal(second)):
                        activityPanesEqual(first, second, comparePaneTitles: comparePaneTitles)
                    case (.document, .terminal), (.terminal, .document):
                        false
                    }
                }
        case (.pane, .split), (.pane, .documentGroup),
            (.split, .pane), (.split, .documentGroup),
            (.documentGroup, .pane), (.documentGroup, .split):
            false
        }
    }

    private static func activityPanesEqual(
        _ lhsPane: TerminalPane,
        _ rhsPane: TerminalPane,
        comparePaneTitles: Bool
    ) -> Bool {
        lhsPane.id == rhsPane.id
            && lhsPane.terminalSessionID == rhsPane.terminalSessionID
            && (!comparePaneTitles || lhsPane.title == rhsPane.title)
            && lhsPane.agentKind == rhsPane.agentKind
            && lhsPane.effectiveChromeState == rhsPane.effectiveChromeState
            && (!comparePaneTitles
                || (lhsPane.agentExecutionState == rhsPane.agentExecutionState
                    && lhsPane.attentionReason == rhsPane.attentionReason
                    && lhsPane.unreadNotificationCount == rhsPane.unreadNotificationCount))
            && lhsPane.workingDirectory == rhsPane.workingDirectory
            && lhsPane.remotePresentationHost == rhsPane.remotePresentationHost
    }
}

/// Owns the filter-independent roster UI behind an explicit session-tree
/// invalidation boundary. Parent search-state changes compare equal here, so
/// typing can rebuild the search/pinned projection without folding every pane.
struct SidebarActivitySection: View, Equatable {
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
    let onOpenAgentSettings: () -> Void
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

            UpdateAvailableIndicator(displayMode: invalidationKey.displayMode, onOpenAgentSettings: onOpenAgentSettings)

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
            onSelect: onSelect,
            onMarkSeen: { sessionStore.markPaneSeen(sessionID: $0.sessionID, paneID: $0.paneID) },
            onDismissReminder: { sessionStore.dismissAgentAttentionReminder(paneID: $0.paneID) },
            pullRequestControls: { row in
                guard let session = sessionsByID[row.sessionID], let pane = session.layout.pane(id: row.paneID) else { return nil }
                return AgentPullRequestControls(session: session, pane: pane, store: sessionStore)
            },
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
        if let pane, let session, session.layout.paneCount > 1 {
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
            groupAccent: groupAccentsBySessionID[row.sessionID],
            workspaceText: workspaceTitle == title || workspaceTitle == groupName ? "" : workspaceTitle ?? "",
            remoteHost: pane?.remotePresentationHost
        )
    }
}
