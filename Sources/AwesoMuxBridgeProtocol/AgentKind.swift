import Foundation

public enum AgentKind: String, CaseIterable, Codable, Hashable, Sendable {
    case claudeCode = "Claude Code"
    case codex = "Codex"
    case openCode = "OpenCode"
    case piAgent = "Pi"
    case grok = "Grok"
    case antigravity = "Antigravity"
    case hermes = "Hermes"
    case shell = "Shell"
    case generic = "Generic"

    /// Whether this kind reports its own lifecycle through the runtime-event
    /// hook side channel. When true, the hook stream is the authoritative state
    /// source and the visible-text scraper must not override it with a scraped
    /// terminal state (a subagent's transcript line reading "task complete"
    /// would otherwise flip the still-working parent to `.done`).
    public var usesReliableHooks: Bool {
        switch self {
        case .claudeCode, .codex, .openCode, .piAgent, .grok, .antigravity:
            true
        case .hermes, .shell, .generic:
            false
        }
    }

    /// Whether this kind's installed integration reports blocking attention
    /// through the runtime-event side channel. Pi currently reports lifecycle
    /// events only, so visible-text attention remains its fallback. Grok Build
    /// 0.2.x never invokes plugin Permission/Notification hooks either, so it
    /// stays on the scrape path with Pi until that runtime gap closes.
    public var usesReliableAttentionHooks: Bool {
        switch self {
        case .claudeCode, .codex, .openCode:
            true
        case .piAgent, .grok, .antigravity, .hermes, .shell, .generic:
            false
        }
    }

    /// Whether hook authority applies only after this pane has received a
    /// provider hook. The helper drops Codex hooks running inside a shared
    /// `codex app-server`, so those panes rely on visible text alone.
    public var requiresDeliveredHooksForAuthority: Bool {
        self == .codex
    }

    /// Identity-only viewport `.waiting` may clear sticky `.thinking`.
    ///
    /// Do not generalize this to `!usesReliableHooks`: Grok reports reliable
    /// hooks but 0.2.x never fires Stop, and Hermes has no hooks at all.
    public var usesIdentityWaitingToClearThinking: Bool {
        switch self {
        case .grok, .hermes:
            true
        case .claudeCode, .codex, .openCode, .piAgent, .antigravity, .shell, .generic:
            false
        }
    }
}
