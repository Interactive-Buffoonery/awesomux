import AwesoMuxBridgeProtocol
import Foundation

extension TerminalSession {
    struct LegacyState {
        let agentKind: AgentKind?
        let agentState: AgentState?
        let agentExecutionState: AgentExecutionState?
        let attentionReason: AttentionReason?
        let lastAgentStateChangeAt: Date?
        let needsTerminalQuitConfirmation: Bool
        let shellActivity: ShellActivity
        let unreadNotificationCount: Int

        var hasSessionLevelAgentParams: Bool {
            agentKind != nil
                || agentState != nil
                || agentExecutionState != nil
                || attentionReason != nil
                || needsTerminalQuitConfirmation
                || shellActivity != .idle
                || unreadNotificationCount != 0
        }

        func applying(to pane: TerminalPane) -> TerminalPane {
            var folded = pane
            if let agentKind {
                folded.agentKind = agentKind
                // Legacy session-level kinds are persisted state, never a
                // live viewport guess, so they keep the strict cross-kind
                // guard (nested child processes must not take the pane
                // over). Only `applyDetectedAgentState`'s text claims are
                // reclaimable.
                folded.agentKindIsRuntimeEstablished = true
            }
            if let agentExecutionState {
                folded.agentExecutionState = agentExecutionState
            } else if let executionState = agentState?.executionState {
                folded.agentExecutionState = executionState
            }
            // Only explicit attention survives migration. Deriving it from
            // the old display state could resurrect a stale prompt.
            if let attentionReason {
                folded.attentionReason = attentionReason
            }
            if let lastAgentStateChangeAt {
                folded.lastAgentStateChangeAt = lastAgentStateChangeAt
            }
            // Only overwrite the runtime/badge fields when the caller set a
            // non-default value. The Codable decode path always leaves these
            // at their defaults, so an unconditional write would zero the
            // active pane's OWN decoded unread/activity whenever a stray
            // legacy session key triggered the fold (M3).
            if shellActivity != .idle {
                folded.shellActivity = shellActivity
            }
            if needsTerminalQuitConfirmation {
                folded.needsTerminalQuitConfirmation = needsTerminalQuitConfirmation
            }
            if unreadNotificationCount != 0 {
                folded.unreadNotificationCount = unreadNotificationCount
            }
            return folded
        }

        func initialLayout(
            title: String, workingDirectory: String, executionPlan: PaneExecutionPlan
        ) -> TerminalPaneLayout {
            .pane(
                TerminalPane(
                    title: title,
                    workingDirectory: workingDirectory,
                    agentKind: agentKind ?? .shell,
                    // Session-level kinds are persisted state (see the legacy fold
                    // below), so they keep the strict cross-kind guard.
                    agentKindIsRuntimeEstablished: agentKind != nil,
                    agentState: agentState,
                    agentExecutionState: agentExecutionState,
                    attentionReason: attentionReason,
                    lastAgentStateChangeAt: lastAgentStateChangeAt ?? Date(),
                    shellActivity: shellActivity,
                    needsTerminalQuitConfirmation: needsTerminalQuitConfirmation,
                    unreadNotificationCount: unreadNotificationCount,
                    executionPlan: executionPlan
                ))
        }
    }
}
