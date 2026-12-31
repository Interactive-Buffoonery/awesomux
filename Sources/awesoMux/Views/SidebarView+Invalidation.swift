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
