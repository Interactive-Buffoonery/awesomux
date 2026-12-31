import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Foundation

public enum AgentHookEventMapper {
    /// File-mutating Claude Code and Antigravity tools whose PostToolUse path
    /// is worth surfacing. Read/Grep/Glob/Bash/read_file/run_command are
    /// deliberately excluded so merely *viewing* a file never records it as
    /// agent-touched (issue #175). NotebookEdit is absent on purpose: it
    /// reports `notebook_path`, not `file_path`, and `.ipynb` is never Markdown,
    /// so it can never produce a valid touched path.
    private static let claudeMarkdownMutatingTools: Set<String> = ["Write", "Edit", "MultiEdit"]
    private static let antigravityMarkdownMutatingTools: Set<String> = ["write_file", "edit_file"]

    public static func event(
        provider: AgentHookProvider,
        hookEventName: String,
        notificationType: String? = nil,
        providerSessionID: String? = nil,
        reason: String? = nil,
        toolName: String? = nil,
        toolFilePath: String? = nil,
        eventID: String = UUID().uuidString,
        timestamp: Date = Date()
    ) -> AgentRuntimeEvent? {
        guard
            let mapping = mapping(
                provider: provider,
                hookEventName: hookEventName,
                notificationType: notificationType,
                reason: reason
            )
        else {
            return nil
        }

        return AgentRuntimeEvent(
            source: provider.source,
            kind: provider.kind,
            executionState: mapping.executionState,
            attentionReason: mapping.attentionReason,
            phase: mapping.phase,
            eventID: eventID,
            providerSessionID: providerSessionID,
            touchedPath: touchedPath(
                provider: provider,
                phase: mapping.phase,
                toolName: toolName,
                toolFilePath: toolFilePath
            ),
            timestamp: timestamp
        )
    }

    /// A touched path rides along only on a Claude Code PostToolUse (`.toolEnd`)
    /// for a file-mutating tool, and only when the path is an absolute Markdown
    /// file free of unsafe scalars. Codex/Grok are excluded until their tool
    /// payload shapes are verified. `parse` re-enforces the source/phase gate
    /// at the trust boundary, so this helper is the scope's producer, not its
    /// only guard.
    private static func touchedPath(
        provider: AgentHookProvider,
        phase: AgentRuntimePhase,
        toolName: String?,
        toolFilePath: String?
    ) -> String? {
        let mutatingTools: Set<String>
        switch provider {
        case .claudeCode:
            mutatingTools = claudeMarkdownMutatingTools
        case .antigravity:
            mutatingTools = antigravityMarkdownMutatingTools
        case .codex, .openCode, .piAgent, .grok:
            return nil
        }
        guard phase == .toolEnd,
            let toolName, mutatingTools.contains(toolName),
            let toolFilePath
        else {
            return nil
        }
        return AgentRuntimeEvent.validatedTouchedPath(toolFilePath)
    }

    private static func mapping(
        provider: AgentHookProvider,
        hookEventName: String,
        notificationType: String?,
        reason: String?
    ) -> EventMapping? {
        switch provider {
        case .claudeCode:
            claudeCodeMapping(hookEventName: hookEventName, notificationType: notificationType)
        case .codex, .piAgent:
            // Codex shares the local-agent map so its SessionEnd resets the tile
            // (agent gone, not a turn-end .waiting) the same way OpenCode/Pi do.
            // Without this a quit Codex session left a stuck glyph/state — the
            // passive idle-shell detector was its only, lossy, reset path.
            localAgentMapping[hookEventName]
        case .openCode:
            openCodeMapping(hookEventName: hookEventName)
        case .grok:
            grokMapping(hookEventName: hookEventName, reason: reason)
        case .antigravity:
            antigravityMapping(hookEventName: hookEventName, reason: reason)
        }
    }

    private static func claudeCodeMapping(
        hookEventName: String,
        notificationType: String?
    ) -> EventMapping? {
        switch hookEventName {
        case "Notification":
            claudeCodeNotificationMapping(notificationType: notificationType)
        case "StopFailure":
            EventMapping(executionState: .error, phase: .stop)
        case "SessionEnd":
            EventMapping(executionState: .idle, phase: .sessionEnd)
        default:
            baseMapping[hookEventName]
        }
    }

    private static func claudeCodeNotificationMapping(notificationType: String?) -> EventMapping {
        // Best-effort only: Claude Code does not always set `notification_type` on
        // permission notifications, so the `PermissionRequest` hook is the load-bearing signal.
        switch notificationType {
        case "permission_prompt":
            EventMapping(attentionReason: .permissionPrompt, phase: .notification)
        case "idle_prompt":
            // Deliberately carries no attention reason: a reason projects to the
            // peach `.needsAttention` everywhere, including for users who never
            // opted into the sidebar's Needs Input section, and it would also
            // open the macOS notification channel. Core instead recognises this
            // exact shape — `.waiting` asserted on a `.notification` phase, which
            // no other provider mapping produces — as the unanswered-turn
            // escalation that lifts the row. See ADR-0007's 2026-08-17 amendment.
            EventMapping(executionState: .waiting, phase: .notification)
        default:
            EventMapping(attentionReason: .userInputRequired, phase: .notification)
        }
    }

    private static func grokMapping(hookEventName: String, reason: String?) -> EventMapping? {
        switch hookEventName {
        case "SessionStart", "session_start":
            baseMapping["SessionStart"]
        case "UserPromptSubmit", "user_prompt_submit":
            baseMapping["UserPromptSubmit"]
        case "PreToolUse", "pre_tool_use":
            baseMapping["PreToolUse"]
        case "PostToolUse", "post_tool_use":
            baseMapping["PostToolUse"]
        case "SubagentStart", "subagent_start":
            baseMapping["SubagentStart"]
        case "SubagentStop", "subagent_stop":
            baseMapping["SubagentStop"]
        case "PermissionDenied", "permission_denied":
            EventMapping(executionState: .error, phase: .notification)
        case "Notification", "notification":
            EventMapping(attentionReason: .userInputRequired, phase: .notification)
        default:
            grokEndMapping(hookEventName: hookEventName, reason: reason)
        }
    }

    private static func grokEndMapping(hookEventName: String, reason: String?) -> EventMapping? {
        switch hookEventName {
        case "Stop":
            baseMapping["Stop"]
        case "stop":
            grokLegacyStopMapping(reason: reason)
        case "SessionEnd", "session_end":
            localAgentMapping["SessionEnd"]
        case "stop_failure", "StopFailure":
            localAgentMapping["StopFailure"]
        default:
            nil
        }
    }

    private static func grokLegacyStopMapping(reason: String?) -> EventMapping {
        switch reason?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "end_turn":
            EventMapping(executionState: .waiting, phase: .stop)
        case nil, "", "shutdown",
            "cancel", "cancelled", "canceled", "abort", "aborted",
            "error", "failed", "failure":
            EventMapping(executionState: .error, phase: .stop)
        default:
            EventMapping(executionState: .error, phase: .stop)
        }
    }

    private static func antigravityMapping(hookEventName: String, reason: String?) -> EventMapping? {
        switch hookEventName {
        case "SessionStart", "session_start":
            baseMapping["SessionStart"]
        case "PreInvocation", "pre_invocation", "UserPromptSubmit", "user_prompt_submit":
            baseMapping["UserPromptSubmit"]
        case "PreToolUse", "pre_tool_use":
            baseMapping["PreToolUse"]
        case "PostToolUse", "post_tool_use", "PostInvocation", "post_invocation":
            baseMapping["PostToolUse"]
        case "Stop", "stop":
            antigravityStopMapping(reason: reason)
        case "SessionEnd", "session_end":
            localAgentMapping["SessionEnd"]
        case "StopFailure", "stop_failure":
            localAgentMapping["StopFailure"]
        default:
            nil
        }
    }

    private static func antigravityStopMapping(reason: String?) -> EventMapping {
        switch reason?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case nil, "", "end_turn", "no_tool_call",
            "user_canceled", "user_cancelled",
            "terminal_step_type", "injected_response":
            EventMapping(executionState: .waiting, phase: .stop)
        case "error", "max_invocations", "max_forced_invocations",
            "max_token_budget_exceeded", "terminal_custom_hook":
            EventMapping(executionState: .error, phase: .stop)
        default:
            EventMapping(executionState: .error, phase: .stop)
        }
    }

    // The execution rows every provider shares. Single source of truth; per-provider
    // deltas (StopFailure, Notification) are layered on top so these rows cannot drift.
    private static let baseMapping: [String: EventMapping] = [
        "SessionStart": EventMapping(executionState: .idle, phase: .sessionStart),
        "UserPromptSubmit": EventMapping(executionState: .thinking, phase: .promptSubmit),
        "PreToolUse": EventMapping(executionState: .thinking, phase: .toolStart),
        "PostToolUse": EventMapping(executionState: .thinking, phase: .toolEnd),
        "SubagentStart": EventMapping(executionState: .thinking, phase: .toolStart),
        "SubagentStop": EventMapping(executionState: .thinking, phase: .toolEnd),
        "PermissionRequest": EventMapping(
            attentionReason: .permissionPrompt,
            phase: .notification
        ),
        // Turn-end rests directly on the quiet waiting state: the blue pause is
        // the primary "waiting on your next turn" semantic. Unfocused Stop
        // events still get unread/notification handling in Core, but they do not
        // project to the peach attention badge unless a provider reports a real
        // blocking prompt such as PermissionRequest.
        "Stop": EventMapping(
            executionState: .waiting,
            phase: .stop
        ),
    ]

    // OpenCode/Pi add StopFailure and a flat-userInputRequired Notification: unlike Claude
    // Code these providers do not forward notification subtypes, so the event carries no
    // subtype to switch on. The additive keys never overlap base, so the combine never fires.
    private static let localAgentMapping: [String: EventMapping] = baseMapping.merging([
        "Notification": EventMapping(
            attentionReason: .userInputRequired,
            phase: .notification
        ),
        // Session exit is distinct from turn-end: the agent is gone, not waiting
        // for input. Unlike Stop this carries no attentionReason, and its
        // .sessionEnd phase tells the reducer to fully reset the tile (clear
        // attention/unread, drop the agent kind back to shell) so a quit agent
        // does not leave a stuck peach badge or a lingering agent glyph.
        "SessionEnd": EventMapping(executionState: .idle, phase: .sessionEnd),
        "StopFailure": EventMapping(executionState: .error, phase: .stop),
    ]) { _, new in new }

    private static func openCodeMapping(hookEventName: String) -> EventMapping? {
        switch hookEventName {
        case "PermissionReplied":
            // OpenCode's permission and form replies authoritatively retract
            // the resolved prompt. Content-free on purpose.
            EventMapping(phase: .permissionReplied)
        default:
            localAgentMapping[hookEventName]
        }
    }

    private struct EventMapping {
        var executionState: AgentExecutionState?
        var attentionReason: AttentionReason?
        var phase: AgentRuntimePhase
    }
}
