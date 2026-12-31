import AwesoMuxBridgeProtocol
import Foundation

public extension TerminalSession {
    var activePane: TerminalPane? {
        layout.pane(id: activePaneID) ?? layout.firstPane
    }

    /// Every pane in tree order. Source of all session-level rollups; collected
    /// in a single O(panes) tree walk.
    var panes: [TerminalPane] {
        var panes: [TerminalPane] = []
        layout.appendPanes(into: &panes)
        return panes
    }

    /// Visits each pane in tree order without allocating the `panes` array —
    /// for hot read-only loops (shell-activity refresh, notification eval).
    func forEachPane(_ body: (TerminalPane) -> Void) {
        layout.forEachPane(body)
    }

    /// The sidebar glyph follows the pane with the highest-priority
    /// state, which can differ from the active pane.
    func agentRollup() -> SessionAgentRollup {
        var snapshots: [PaneAgentSnapshot] = []
        forEachPane { snapshots.append($0.agentSnapshot()) }
        return SessionAgentRollup.from(snapshots)
            ?? SessionAgentRollup(
                state: .idle,
                winningPaneID: activePaneID,
                winningAgentKind: .shell,
                unreadTotal: 0
            )
    }

    /// Highest-priority raw agent state. A shell command can report
    /// `.running` here while `effectiveChromeState` reports idle.
    var agentState: AgentState {
        panes.map(\.agentState).min { $0.priority < $1.priority } ?? .idle
    }

    /// Loudest pane's chrome-collapsed display state — what the sidebar badge
    /// shows (shell panes read idle/running keyed on debounced activity).
    var effectiveChromeState: AgentState {
        agentRollup().state
    }

    /// The active pane's kind — for the few genuinely active-pane reads (path
    /// bar, shell-feature gating). Attention/state display follows the rollup's
    /// `winningAgentKind`, NOT this.
    var activeAgentKind: AgentKind {
        activePane?.agentKind ?? .shell
    }

    var needsAcknowledgement: Bool {
        // Mirrors `needsUserInput`: walks the layout so no pane array is
        // allocated. Read per store commit and per body eval, but still not a
        // measurable win — consistency with its sibling is the point.
        layout.contains { $0.attentionReason != nil }
    }

    /// Blocking reasons that require a human answer, unlike generic attention
    /// from a bell, desktop notification, or background output. Sidebar promotion
    /// also includes those generic cues; input safety and passive acknowledgement
    /// still use this narrower gate. These are the same two reasons
    /// `SessionRestoreReducer` keeps across a relaunch.
    ///
    /// Session-wide by design: a split workspace stays lifted while ANY pane is
    /// still waiting, even though the selection dwell acknowledges only the
    /// active pane.
    var needsUserInput: Bool {
        // Walks the layout instead of `panes` — reconcile reads this for every
        // session on every commit, and `panes` materializes an array per call.
        layout.contains { $0.attentionReason?.awaitsExplicitAnswer == true }
    }

    /// Whether any pane's finished turn has been reported unanswered — the
    /// second Needs Input membership source, held in `SessionStore` rather than
    /// on the pane because it is runtime-only state, not part of the workspace.
    ///
    /// Session-wide for the same reason as `needsUserInput`: a split workspace
    /// stays lifted while ANY pane is still waiting on the user.
    func hasUnansweredTurn(in paneIDs: Set<TerminalPane.ID>) -> Bool {
        guard !paneIDs.isEmpty else { return false }
        return layout.contains { paneIDs.contains($0.id) }
    }

    /// Summed across panes for badge display. Flipped from a stored var to a
    /// computed rollup — every former write moved to the owning pane.
    var unreadNotificationCount: Int {
        panes.reduce(0) { $0 + $1.unreadNotificationCount }
    }

    /// Whether any pane would lose work if the app quit right now.
    func isQuitRisk(at now: Date = Date()) -> Bool {
        panes.contains { $0.isQuitRisk(at: now) }
    }

    /// Whether any pane would lose work if this session were CLOSED (destroyed,
    /// daemon session included) — see `TerminalPane.isCloseRisk`.
    func isCloseRisk(at now: Date = Date()) -> Bool {
        panes.contains { $0.isCloseRisk(at: now) }
    }
}
