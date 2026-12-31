import AwesoMuxConfig
import Foundation

// MARK: - Grok plugin list parsing

struct GrokPluginListEntry: Decodable, Equatable, Sendable {
    var status: String?
    var name: String
    var repoKey: String?
    var version: String?
    var path: String?
    var source: String?
    var marketplace: String?

    enum CodingKeys: String, CodingKey {
        case status
        case name
        case repoKey = "repo_key"
        case version
        case path
        case source
        case marketplace
    }

    func matches(_ ref: AgentPluginMarketplaceRef) -> Bool {
        name == ref.pluginName || name == ref.pluginRef
    }
}

enum GrokPluginList {
    static func parse(_ stdout: String) throws -> [GrokPluginListEntry] {
        try JSONDecoder().decode([GrokPluginListEntry].self, from: Data(stdout.utf8))
    }
}

/// Detects installed Grok status plugins whose `hooks/hooks.json` still uses
/// legacy snake_case event keys. Grok's runtime only dispatches CamelCase
/// Claude-style names (`UserPromptSubmit`, …); snake_case installs stay quiet
/// and leave the sidebar stuck on idle even though the plugin is "enabled".
enum GrokInstalledHooksInspector {
    /// Events the bundled plugin must register for the sidebar lifecycle.
    /// Keep in sync with `Resources/AgentIntegrations/grok/.../hooks/hooks.json`.
    static let requiredEventNames: Set<String> = [
        "SessionStart",
        "UserPromptSubmit",
        "PreToolUse",
        "PostToolUse",
        "SubagentStart",
        "SubagentStop",
        "PermissionDenied",
        "Notification",
        "Stop",
        "SessionEnd",
        "StopFailure",
    ]

    /// Max size for a status-time hooks.json read (DoS / special-file guard).
    static let maximumHooksJSONByteCount = 256 * 1024

    /// Returns repair guidance when the on-disk plugin hooks are known-stale.
    /// Returns `nil` when the install looks current, or when the CLI gave no
    /// path (cannot verify). A non-empty absolute path that cannot yield a
    /// readable hooks tree is Needs Repair — silent "enabled" with a broken
    /// install is worse than a transient FS blip.
    static func repairGuidanceIfStale(
        pluginDirectoryPath: String?,
        allowedHome: URL? = nil,
        fileManager: FileManager = .default
    ) -> String? {
        let trimmed = pluginDirectoryPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else {
            return nil
        }

        // Relative paths resolve against process CWD — refuse rather than open
        // arbitrary locations named by untrusted CLI JSON.
        guard trimmed.hasPrefix("/") else {
            return "The Grok status plugin path is not absolute; Repair to reinstall under GROK_HOME"
        }

        let pluginDirectory = URL(fileURLWithPath: trimmed, isDirectory: true)
            .standardizedFileURL
        if let allowedHome {
            let homePath = allowedHome.standardizedFileURL.path
            let pluginPath = pluginDirectory.path
            let underHome =
                pluginPath == homePath
                || pluginPath.hasPrefix(homePath.hasSuffix("/") ? homePath : homePath + "/")
            // Also allow the common install root ~/.grok/installed-plugins when
            // GROK_HOME is the parent of that tree (default layout).
            guard underHome else {
                return "The Grok status plugin path is outside GROK_HOME; Repair to reinstall under the configured home"
            }
        }

        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: pluginDirectory.path, isDirectory: &isDirectory),
            isDirectory.boolValue
        else {
            return "The Grok status plugin directory is missing; Repair to reinstall the current plugin"
        }

        return inspectHooks(in: pluginDirectory, fileManager: fileManager)
    }

    private static func inspectHooks(in pluginDirectory: URL, fileManager: FileManager) -> String? {
        let hooksURL =
            pluginDirectory
            .appending(path: "hooks", directoryHint: .isDirectory)
            .appending(path: "hooks.json", directoryHint: .notDirectory)

        guard fileManager.fileExists(atPath: hooksURL.path) else {
            return "The Grok status plugin is missing hooks/hooks.json; Repair to reinstall the current plugin"
        }

        let attrs = try? fileManager.attributesOfItem(atPath: hooksURL.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? -1
        guard size >= 0, size <= maximumHooksJSONByteCount else {
            return "The Grok status plugin hooks file is unreadable; Repair to reinstall the current plugin"
        }

        guard let data = try? Data(contentsOf: hooksURL),
            data.count <= maximumHooksJSONByteCount,
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let hooks = root["hooks"] as? [String: Any]
        else {
            return "The Grok status plugin hooks file is unreadable; Repair to reinstall the current plugin"
        }

        let eventNames = Set(hooks.keys)
        guard !requiredEventNames.isSubset(of: eventNames) else {
            return nil
        }

        let hasLegacySnakeCase = eventNames.contains { $0.contains("_") }
        if hasLegacySnakeCase {
            return
                "The installed Grok status plugin still uses legacy snake_case hook names; Repair to reinstall the current CamelCase hooks so the sidebar reflects agent activity"
        }
        return "The installed Grok status plugin is missing required lifecycle hooks; Repair to reinstall the current plugin"
    }
}
