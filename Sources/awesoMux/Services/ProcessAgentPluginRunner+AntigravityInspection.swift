import AwesoMuxConfig
import Foundation

extension ProcessAgentPluginRunner {
    // MARK: Confirmation copy

    func antigravityConfirmationTitle(_ action: AgentPluginAction) -> String {
        switch action {
        case .enableOrInstall:
            String(
                localized: "Install the Antigravity status plugin",
                comment: "Confirmation dialog title for the Antigravity status plugin action")
        case .update:
            String(localized: "Update the Antigravity status plugin", comment: "Confirm updating this status plugin")
        case .repair:
            String(
                localized: "Repair the Antigravity status plugin",
                comment: "Confirmation dialog title for the Antigravity status plugin action")
        case .disable:
            String(
                localized: "Disable the Antigravity status plugin",
                comment: "Confirmation dialog title for the Antigravity status plugin action")
        case .uninstall:
            String(
                localized: "Remove the Antigravity status plugin",
                comment: "Confirmation dialog title for the Antigravity status plugin action")
        }
    }

    func antigravityCommandLines(
        _ action: AgentPluginAction,
        ref: AgentPluginMarketplaceRef
    ) -> [String] {
        switch action {
        case .enableOrInstall, .repair, .update:
            [
                "agy plugin validate [generated awesoMux plugin path]",
                "agy plugin install [generated awesoMux plugin path]",
                "agy plugin enable \(ref.pluginName)",
            ]
        case .disable:
            ["agy plugin disable \(ref.pluginName)"]
        case .uninstall:
            ["agy plugin uninstall \(ref.pluginName)"]
        }
    }

}

// MARK: - Antigravity plugin list parsing

struct AntigravityPluginListEntry: Decodable, Equatable, Sendable {
    var name: String
    var enabled: Bool?
    var version: String?
    var source: String?
    var path: String?
    var hooks: [String]?

    func matches(_ ref: AgentPluginMarketplaceRef) -> Bool {
        name == ref.pluginName || name == ref.pluginRef
    }
}

enum AntigravityPluginList {
    static func parse(_ stdout: String) throws -> [AntigravityPluginListEntry] {
        try JSONDecoder().decode([AntigravityPluginListEntry].self, from: Data(stdout.utf8))
    }
}

/// Inspects an installed Antigravity status plugin's `hooks.json` so structural
/// corruption or missing lifecycle hooks surface as Needs Repair rather than
/// silently reading Enabled.
enum AntigravityInstalledHooksInspector {
    /// Events the bundled plugin must register for the sidebar lifecycle.
    /// Keep in sync with `Resources/AgentIntegrations/antigravity/.../hooks.json`.
    static let requiredEventNames: Set<String> = [
        "SessionStart",
        "PreInvocation",
        "PostToolUse",
        "Stop",
    ]

    /// Max size for a status-time hooks.json read (DoS / special-file guard).
    static let maximumHooksJSONByteCount = 256 * 1024

    static func repairGuidanceIfStale(
        pluginDirectoryPath: String?,
        allowedHome: URL? = nil,
        fileManager: FileManager = .default
    ) -> String? {
        let trimmed = pluginDirectoryPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else {
            return nil
        }

        guard trimmed.hasPrefix("/") else {
            return
                String(
                    localized: "The Antigravity status plugin path is not absolute; Repair to reinstall under the configured home",
                    comment: "Antigravity integration status or repair guidance")
        }

        let pluginDirectory = URL(fileURLWithPath: trimmed, isDirectory: true)
            .standardizedFileURL
        if let allowedHome {
            let homePath = allowedHome.standardizedFileURL.path
            let pluginPath = pluginDirectory.path
            let underHome =
                pluginPath == homePath
                || pluginPath.hasPrefix(homePath.hasSuffix("/") ? homePath : homePath + "/")
            guard underHome else {
                return
                    String(
                        localized:
                            "The Antigravity status plugin path is outside the configured home; Repair to reinstall under the configured home",
                        comment: "Antigravity integration status or repair guidance")
            }
        }

        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: pluginDirectory.path, isDirectory: &isDirectory),
            isDirectory.boolValue
        else {
            return
                String(
                    localized: "The Antigravity status plugin directory is missing; Repair to reinstall the current plugin",
                    comment: "Antigravity integration status or repair guidance")
        }

        return inspectHooks(in: pluginDirectory, fileManager: fileManager)
    }
    private static func inspectHooks(in pluginDirectory: URL, fileManager: FileManager) -> String? {
        let hooksURL = pluginDirectory.appending(path: "hooks.json", directoryHint: .notDirectory)

        guard fileManager.fileExists(atPath: hooksURL.path) else {
            return
                String(
                    localized: "The Antigravity status plugin is missing hooks.json; Repair to reinstall the current plugin",
                    comment: "Antigravity integration status or repair guidance")
        }

        let attrs = try? fileManager.attributesOfItem(atPath: hooksURL.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? -1
        guard size >= 0, size <= maximumHooksJSONByteCount else {
            return
                String(
                    localized: "The Antigravity status plugin hooks file is unreadable; Repair to reinstall the current plugin",
                    comment: "Antigravity integration status or repair guidance")
        }

        guard let data = try? Data(contentsOf: hooksURL),
            data.count <= maximumHooksJSONByteCount,
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return
                String(
                    localized: "The Antigravity status plugin hooks file is unreadable; Repair to reinstall the current plugin",
                    comment: "Antigravity integration status or repair guidance")
        }

        var eventNames: Set<String> = []
        for value in root.values {
            if let group = value as? [String: Any] {
                eventNames.formUnion(group.keys)
            }
        }

        guard !requiredEventNames.isSubset(of: eventNames) else {
            return nil
        }

        return
            String(
                localized:
                    "The installed Antigravity status plugin is missing required lifecycle hooks; Repair to reinstall the current plugin",
                comment: "Antigravity integration status or repair guidance")
    }
}
