import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import Foundation

/// Where a provider CLI keeps its per-user state — `CLAUDE_CONFIG_DIR` /
/// `CODEX_HOME`, or the integration's `config_home` override.
///
/// Installers and transcript lookup must agree on the configured home:
/// a hook installed in a non-default directory writes its transcript there.
enum AgentConfigHome {
    /// - Returns: `nil` for a kind with no known config home. An unmapped kind
    ///   must not silently resolve to another provider's directory.
    static func url(
        for kind: AgentKind,
        setup: AgentIntegrationSetup,
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL? {
        guard let defaultDirectoryName = defaultDirectoryName(for: kind) else { return nil }
        return url(
            setup: setup,
            defaultDirectoryName: defaultDirectoryName,
            homeDirectoryURL: homeDirectoryURL
        )
    }

    static func url(
        setup: AgentIntegrationSetup,
        defaultDirectoryName: String,
        homeDirectoryURL: URL
    ) -> URL {
        if let configHome = setup.configHome?.trimmingCharacters(in: .whitespacesAndNewlines),
            !configHome.isEmpty
        {
            return URL(fileURLWithPath: (configHome as NSString).expandingTildeInPath)
        }
        return homeDirectoryURL.appending(path: defaultDirectoryName, directoryHint: .isDirectory)
    }

    private static func defaultDirectoryName(for kind: AgentKind) -> String? {
        switch kind {
        case .claudeCode: ".claude"
        case .codex: ".codex"
        case .openCode: ".config/opencode"
        case .piAgent: ".pi/agent"
        case .antigravity: ".gemini"
        case .grok, .hermes, .shell, .generic: nil
        }
    }

    static func setup(
        for kind: AgentKind,
        in integrations: AgentIntegrationsConfig
    ) -> AgentIntegrationSetup {
        switch kind {
        case .claudeCode: integrations.claudeCode
        case .codex: integrations.codex
        case .openCode: integrations.openCode
        case .piAgent: integrations.piAgent
        case .grok: integrations.grok
        case .antigravity: integrations.antigravity
        case .shell, .hermes, .generic: .defaultValue
        }
    }
}
