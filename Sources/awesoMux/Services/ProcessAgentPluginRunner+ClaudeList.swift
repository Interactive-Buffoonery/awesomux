import AwesoMuxConfig
import Foundation
import SecureFileIO

// MARK: - Claude plugin list parsing

struct ClaudePluginSettings: Decodable {
    let enabledPlugins: [String: Bool]?
}

/// One entry from `claude plugin list --json`. The shape carries at least a
/// name/ref, an enabled flag, and an `errors` array. We tolerate
/// either a flat `name@marketplace` field or split name/marketplace fields.
struct ClaudePluginListEntry: Decodable, Equatable, Sendable {
    var name: String?
    var marketplace: String?
    var enabled: Bool
    var errors: [String]
    /// Where the CLI deployed the plugin copy this entry executes (Claude
    /// snapshots the marketplace content into its own version-keyed cache).
    /// Optional: older CLI versions omit it, and absence simply disables
    /// deployed-copy verification rather than inventing a failure.
    var installPath: String?
    var readFromFolder: String?
    var scope: String?
    var projectEnabled = false

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case marketplace
        case enabled
        case errors
        case installPath
        case readFromFolder
        case projectEnabled
        case scope
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Claude Code 2.1.217+ emits a flat `id: "name@marketplace"` field
        // instead of separate name/marketplace keys (verified live against
        // `claude plugin list --json`); split it so `matches(_:)` keeps
        // working unmodified. Older CLI versions may still emit the split
        // fields, so prefer them when present and fall back to splitting id.
        if let rawName = try container.decodeIfPresent(String.self, forKey: .name) {
            name = rawName
            marketplace = try container.decodeIfPresent(String.self, forKey: .marketplace)
        } else if let id = try container.decodeIfPresent(String.self, forKey: .id) {
            // Require exactly two non-empty parts — omittingEmptySubsequences:
            // false so a boundary "@" (leading/trailing/doubled) produces an
            // empty part that fails the count/isEmpty checks instead of
            // silently misassigning name/marketplace.
            let parts = id.split(separator: "@", omittingEmptySubsequences: false)
            if parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty {
                name = String(parts[0])
                marketplace = String(parts[1])
            } else {
                name = nil
                marketplace = nil
            }
        } else {
            name = nil
            marketplace = nil
        }
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        errors = try container.decodeIfPresent([String].self, forKey: .errors) ?? []
        installPath = try container.decodeIfPresent(String.self, forKey: .installPath)
        readFromFolder = try container.decodeIfPresent(String.self, forKey: .readFromFolder)
        scope = try container.decodeIfPresent(String.self, forKey: .scope)
        projectEnabled = try container.decodeIfPresent(Bool.self, forKey: .projectEnabled) ?? false
    }

    init(
        name: String?,
        marketplace: String?,
        enabled: Bool,
        errors: [String],
        installPath: String? = nil
    ) {
        self.name = name
        self.marketplace = marketplace
        self.enabled = enabled
        self.errors = errors
        self.installPath = installPath
    }

    /// Matches our plugin either by the `name@marketplace` ref or by the bare
    /// plugin name when the CLI reports name and marketplace separately.
    func matches(_ ref: AgentPluginMarketplaceRef) -> Bool {
        if let name {
            if name == ref.pluginRef { return true }
            if name == ref.pluginName {
                return marketplace == nil || marketplace == ref.marketplaceName
            }
        }
        return false
    }
}

enum ClaudePluginList {
    /// `claude plugin list --json` may emit either a top-level array of entries or
    /// an object whose `plugins` key holds them. Parse both; anything else throws.
    static func parse(_ stdout: String) throws -> [ClaudePluginListEntry] {
        let data = Data(stdout.utf8)
        let decoder = JSONDecoder()
        if let array = try? decoder.decode([ClaudePluginListEntry].self, from: data) {
            return array
        }
        let wrapped = try decoder.decode(Wrapper.self, from: data)
        return wrapped.plugins
    }

    private struct Wrapper: Decodable {
        let plugins: [ClaudePluginListEntry]
    }
}
