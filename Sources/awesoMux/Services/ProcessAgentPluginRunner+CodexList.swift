import AwesoMuxConfig
import Foundation

// MARK: - Codex plugin list parsing

enum CodexPluginList {
    static func arguments(for ref: AgentPluginMarketplaceRef) -> [String] {
        // An unfiltered list also waits for unrelated remote marketplaces.
        ["plugin", "list", "--json", "--marketplace", ref.marketplaceName]
    }

    static func parse(_ stdout: String) throws -> [Entry] {
        try JSONDecoder().decode(Response.self, from: Data(stdout.utf8)).installed
    }

    struct Response: Decodable {
        var installed: [Entry]
    }

    struct Entry: Decodable {
        var pluginId: String?
        var name: String?
        var marketplaceName: String?
        /// The local directory Codex registered the plugin from
        /// (`source.path`). Our installs register awesoMux's rendered tree, so
        /// this names where the deployed hook config lives.
        var sourcePath: String?

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            pluginId = try container.decodeIfPresent(String.self, forKey: .pluginId)
            name = try container.decodeIfPresent(String.self, forKey: .name)
            marketplaceName = try container.decodeIfPresent(String.self, forKey: .marketplaceName)
            // CLI builds vary in whether `source` is an object ({path}) or a
            // plain string path. A shape mismatch must not throw the whole
            // list parse away — the presence probe and dead-helper check both
            // degrade silently if installed entries vanish from our view.
            let objectShape = (try? container.decodeIfPresent(Source.self, forKey: .source)).flatMap { $0 }
            let stringShape = (try? container.decodeIfPresent(String.self, forKey: .source)).flatMap { $0 }
            sourcePath = objectShape?.path ?? stringShape
        }

        func matches(_ ref: AgentPluginMarketplaceRef) -> Bool {
            pluginId == ref.pluginRef
                || (name == ref.pluginName && marketplaceName == ref.marketplaceName)
        }
    }
}

extension CodexPluginList.Entry {
    private enum CodingKeys: String, CodingKey {
        case pluginId
        case name
        case marketplaceName
        case source
    }

    private struct Source: Decodable {
        var path: String?
    }

}
